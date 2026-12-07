;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto/s3)

(defclass credentials ()
  ((access :initarg :access :reader access) (secret :initarg :secret :reader secret)
   (token :initarg :token :reader token)))
(defmethod s3:access-key ((credentials credentials)) (access credentials))
(defmethod s3:secret-key ((credentials credentials)) (secret credentials))
(defmethod s3::security-token ((credentials credentials)) (token credentials))

(defclass s3-store ()
  ((statistics :initform (core::make-statistics) :reader statistics)
   (bucket :initarg :bucket :reader bucket) (endpoint :initarg :endpoint :reader endpoint)
   (region :initarg :region :reader region) (ssl :initarg :ssl :reader ssl)
   (ca-file :initarg :ca-file :reader ca-file) (timeout :initarg :timeout :reader timeout)
   (body-limit :initarg :body-limit :reader body-limit)
   (slots :initarg :slots :reader slots) (concurrency :initarg :concurrency :reader concurrency)
   (credential-source :initarg :credential-source :accessor credential-source)
   (active :initform 0 :accessor active) (peak :initform 0 :accessor peak)
   (mutex :initform (sb-thread:make-mutex :name "S3 store") :reader mutex)))

(defun ascii-token-p (value maximum &optional (minimum 1))
  (and (stringp value) (<= minimum (length value) maximum)
       (every (lambda (c) (<= 33 (char-code c) 126)) value)))

(defun safe-key (key)
  ;; Ceto owns this opaque namespace. Reject URI normalization and header syntax
  ;; before the SDK constructs/signs a request; arbitrary user filenames are not keys.
  (unless (and (ascii-token-p key 1024)
               (every (lambda (c) (or (find c "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._/") nil)) key)
               (every (lambda (part) (and (plusp (length part)) (not (member part '("." "..") :test #'equal))))
                      (uiop:split-string key :separator "/")))
    (core::fail 'core:storage-error "Invalid Ceto object key"))
  key)

(defun valid-version-p (version)
  (and (ascii-token-p version 512 3) (char= (char version 0) #\")
       (char= (char version (1- (length version))) #\")
       (not (find #\" version :start 1 :end (1- (length version))))))

(defun require-version (version)
  (unless (valid-version-p version)
    (core::fail 'core:storage-error "Expected a strong opaque S3 ETag"))
  version)

(defun make-s3-store (&key bucket credential-source (region "us-east-1") endpoint ca-file
                          (request-timeout 20) (body-limit (* 4 1024 1024)) (concurrency 4)
                          allow-insecure-http)
  "Existing bucket, explicit credential callback, bounded transfers. No retries.
CREDENTIAL-SOURCE returns one immutable ZS3 credential snapshot per request.
HTTP requires explicit opt-in for local emulators. No credential chain is implied."
  (unless (and (ascii-token-p bucket 63 3)
               (every (lambda (c) (find c "abcdefghijklmnopqrstuvwxyz0123456789-.")) bucket)
               (ascii-token-p region 64)
               (every (lambda (c) (find c "abcdefghijklmnopqrstuvwxyz0123456789-")) region)
               (functionp credential-source) (typep concurrency '(integer 1 64))
               (typep body-limit '(integer 4096 16777216))
               (typep request-timeout '(real (0) 300)))
    (core::fail 'core:storage-error "Invalid S3 configuration or independent request budgets"))
  (let* ((parsed (handler-case (uri:parse-uri (or endpoint (format nil "https://s3.~A.amazonaws.com" region)))
                   (error () (core::fail 'core:storage-error "Invalid S3 endpoint"))))
         (scheme (uri:uri-scheme parsed)) (host (uri:uri-host parsed)) (port (uri:uri-port parsed)))
    (unless (and (member scheme '(:https :http)) (ascii-token-p host 253)
                 (every (lambda (c) (find c "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.")) host)
                 (not (find #\@ (uri:uri-authority parsed))) (not (uri:uri-query parsed)) (not (uri:uri-fragment parsed))
                 (member (uri:uri-path parsed) '(nil "" "/") :test #'equal)
                 (or (null port) (typep port '(integer 1 65535)))
                 (or (eq scheme :https) allow-insecure-http))
      (core::fail 'core:storage-error "Use an HTTPS S3 endpoint root without credentials, query or fragment"))
    (make-instance 's3-store :bucket (copy-seq bucket) :region (copy-seq region)
                   :endpoint (format nil "~A~@[:~D~]" host port) :ssl (eq scheme :https)
                   :ca-file (when ca-file (namestring ca-file)) :timeout request-timeout
                   :credential-source credential-source :concurrency concurrency
                   :slots (sb-thread:make-semaphore :count concurrency) :body-limit body-limit)))

(defun set-credential-source (store source)
  "Swap the callback under lock. In-flight requests retain their own snapshot."
  (unless (functionp source) (core::fail 'core:storage-error "Credential source must be a function"))
  (sb-thread:with-mutex ((mutex store)) (setf (credential-source store) source))
  store)

(defun snapshot-credentials (store)
  (handler-case
      (let* ((source (sb-thread:with-mutex ((mutex store)) (credential-source store)))
         (material (funcall source))
         (access (s3:access-key material)) (secret (s3:secret-key material))
         (token (s3::security-token material)))
    (unless (and (ascii-token-p access 256) (ascii-token-p secret 4096)
                 (or (null token) (ascii-token-p token 16384)))
      (core::fail 'core:object-store-error "Invalid S3 credential snapshot"))
    (make-instance 'credentials :access (copy-seq access) :secret (copy-seq secret)
                   :token (when token (copy-seq token))))
    (error () (core::fail 'core:object-store-error "S3 credential provider failed"))))

(defun call-s3 (store mutation function)
  ;; Fail before allocating/copying payloads or invoking a credential provider.
  (unless (sb-thread:try-semaphore (slots store))
    (core::fail 'core:capacity-exhausted "S3 transfer-buffer budget exhausted"))
  (sb-thread:with-mutex ((mutex store)) (incf (active store)) (setf (peak store) (max (peak store) (active store))))
  (unwind-protect
       (handler-case
           (sb-sys:with-deadline (:seconds (timeout store))
             (let ((s3:*credentials* (snapshot-credentials store)) (s3:*s3-endpoint* (endpoint store))
                   (s3:*s3-region* (region store)) (s3:*use-ssl* (ssl store))
                   (s3:*ssl-verify* :required) (s3:*ssl-ca-file* (ca-file store))
                   (s3:*connection-timeout* (timeout store)) (s3:*maximum-response-size* (body-limit store))
                   (s3:*path-style* t) (s3:*follow-redirects* nil) (s3:*signed-payload* t)
                   (s3:*use-keep-alive* nil) (s3:*keep-alive-stream* nil)
                   (s3::*permanent-redirects* (make-hash-table :test 'equal)) (s3:*backoff* '(0 . 0))
                   (http:*default-http-proxy* nil) (http:*no-proxy-domains* nil) (http:*header-stream* nil))
               (funcall function)))
         (s3:precondition-failed (condition)
           (if (= 412 (s3:http-code (s3:request-error-response condition)))
               (core::fail 'core:ownership-conflict "S3 conditional operation lost")
               (core::fail (if mutation 'core:ambiguous-object-write 'core:object-store-error)
                           "S3 error code disagrees with HTTP status; reconcile mutations")))
         (core:storage-error (condition) (error condition))
         (sb-sys:deadline-timeout ()
           (core::fail (if mutation 'core:ambiguous-object-write 'core:object-store-error)
                       "S3 ~A deadline expired~A" (if mutation "mutation" "read")
                       (if mutation "; reconcile before retrying" "")))
         (error (condition)
           ;; Provider errors can contain credentials or object bytes. Keep reports
           ;; deliberately bounded and sanitized; mutation errors may follow commit.
           (core::fail (if mutation 'core:ambiguous-object-write 'core:object-store-error)
                       "S3 ~A failed (~A)~A" (if mutation "mutation" "read") (type-of condition)
                       (if mutation "; reconcile before retrying" ""))))
    (sb-thread:with-mutex ((mutex store)) (decf (active store)))
    (sb-thread:signal-semaphore (slots store))))

(defun response-version (headers &optional mutation)
  (let ((value (cdr (assoc :etag headers))))
    (unless (valid-version-p value)
      (core::fail (if mutation 'core:ambiguous-object-write 'core:corrupt-state)
                  "S3 response has no valid strong version"))
    (copy-seq value)))

(defun response-bytes (data)
  (unless (typep data '(vector (unsigned-byte 8)))
    (core::fail 'core:corrupt-state "S3 returned no binary data"))
  (if (typep data 'core::octets) data
      (make-array (length data) :element-type '(unsigned-byte 8) :initial-contents data)))

(defmethod core:object-read ((store s3-store) key)
  (safe-key key)
  (call-s3 store nil
    (lambda ()
      (core::note-dispatch (statistics store) :get)
      (handler-case
          (multiple-value-bind (data headers) (s3:get-object (bucket store) key :output :vector :signal-precondition-failed t)
            (values (response-bytes data) (response-version headers)))
        (s3:no-such-key (condition)
          (unless (= 404 (s3:http-code (s3:request-error-response condition))) (error condition))
          (values nil nil))))))

(defmethod core:object-replace ((store s3-store) key expected-version data)
  (safe-key key)
  (when expected-version (require-version expected-version))
  (unless (and (typep data 'core::octets) (<= (length data) (body-limit store)))
    (core::fail 'core:storage-error "S3 write exceeds the independent object buffer limit or is not octets"))
  (call-s3 store t
    (lambda ()
      (let* ((payload (copy-seq data))
             (response (progn
                         (core::note-dispatch (statistics store) :put)
                         (s3:put-object payload (bucket store) key :content-type "application/octet-stream"
                                        :when-etag-matches expected-version
                                        :unless-etag-matches (unless expected-version "*")))))
        (unless (= (s3:http-code response) 200)
          (core::fail 'core:ambiguous-object-write "Unexpected S3 mutation status; reconcile before retrying"))
        (response-version (s3:http-headers response) t)))))

(defmethod core:object-read-range ((store s3-store) key expected-version offset length)
  (safe-key key) (require-version expected-version) (core::validate-object-range offset length)
  (call-s3 store nil
    (lambda ()
      (core::note-dispatch (statistics store) :range)
      (multiple-value-bind (data headers)
          (s3:get-object (bucket store) key :output :vector :start offset :end (+ offset length)
                         :when-etag-matches expected-version :signal-precondition-failed t)
        (unless data (core::fail 'core:corrupt-state "S3 returned no range data"))
        (let ((version (response-version headers))
              (range (cdr (assoc :content-range headers)))
              (prefix (format nil "bytes ~D-~D/" offset (+ offset length -1))))
          (unless (and (equal expected-version version) (= (length data) length)
                       (stringp range) (uiop:string-prefix-p prefix range)
                       (let ((total (ignore-errors (parse-integer range :start (length prefix)))))
                         (and total (<= (+ offset length) total))))
            (core::fail 'core:corrupt-state "S3 range, length or version disagrees with the request"))
          (response-bytes data))))))

(defun s3-store-state (store)
  "Bounded operational snapshot without credentials, headers or payloads."
  (sb-thread:with-mutex ((mutex store))
    (list :bucket (copy-seq (bucket store)) :endpoint (copy-seq (endpoint store)) :tls (ssl store)
          :body-limit (body-limit store) :concurrency (concurrency store)
          :active (active store) :peak (peak store)
          :statistics (core:statistics-snapshot (statistics store)))))

(defmethod core:object-read :around ((store s3-store) key)
  (core::call-with-statistics (statistics store) :get (lambda () (call-next-method))))

(defmethod core:object-read-range :around ((store s3-store) key version offset length)
  (core::call-with-statistics (statistics store) :range (lambda () (call-next-method))))

(defmethod core:object-replace :around ((store s3-store) key version data)
  (core::call-with-statistics (statistics store) :put (lambda () (call-next-method))
                              (if (typep data 'core::octets) (length data) 0)))

(defun estimate-cost (store &key get-per-1000 put-per-1000 storage-per-gb-month
                                storage-byte-hours egress-per-gb egress-bytes
                                (gb-bytes 1000000000) (month-hours 730) (currency "USD"))
  "Estimate usage since STORE creation using explicit rates and inventory input.
SDK invocations may never reach the provider; this is not a billing record.
Storage byte-hours and billable egress must come from an external measurement."
  (unless (and (every (lambda (n) (or (null n) (typep n '(real 0 *))))
                      (list get-per-1000 put-per-1000 storage-per-gb-month
                            storage-byte-hours egress-per-gb egress-bytes))
               (typep gb-bytes '(integer 1 *)) (typep month-hours '(real (0) *))
               (stringp currency) (<= 1 (length currency) 16))
    (core::fail 'core:storage-error "Invalid cost rates, units or measured usage"))
  (let* ((snapshot (core:statistics-snapshot (statistics store)))
         (rows (getf snapshot :operations))
         (gets (+ (getf (cdr (assoc :get rows)) :dispatched)
                  (getf (cdr (assoc :range rows)) :dispatched)))
         (puts (getf (cdr (assoc :put rows)) :dispatched))
         (read-cost (when get-per-1000 (* get-per-1000 (/ gets 1000))))
         (write-cost (when put-per-1000 (* put-per-1000 (/ puts 1000))))
         (storage-cost (when (and storage-byte-hours storage-per-gb-month)
                         (* storage-per-gb-month (/ storage-byte-hours gb-bytes month-hours))))
         (egress-cost (when (and egress-bytes egress-per-gb)
                        (* egress-per-gb (/ egress-bytes gb-bytes))))
         (parts (list read-cost write-cost storage-cost egress-cost))
         (complete (every #'numberp parts)))
    (list :currency (copy-seq currency) :elapsed-seconds (getf snapshot :elapsed-seconds)
          :get-attempts gets :put-attempts puts :get-cost read-cost :put-cost write-cost
          :storage-cost storage-cost :egress-cost egress-cost :complete-p complete
          :known-subtotal (reduce #'+ parts :key (lambda (n) (or n 0)))
          :total (when complete (reduce #'+ parts)))))
