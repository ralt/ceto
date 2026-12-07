;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto/cloud)

(defclass gcs-store (http-store) ())

(defun generation-p (value)
  (and (ascii-token-p value 20) (not (char= (char value 0) #\0))
       (every (lambda (c) (find c "0123456789")) value)
       (<= (parse-integer value) 18446744073709551615)))

(defun bounded-json (data)
  "YASON owns JSON syntax. Bound parser input/nesting; preserve duplicate keys."
  (unless (<= (length data) 4096) (error "JSON metadata exceeds budget"))
  (let ((text (sb-ext:octets-to-string data :external-format :utf-8))
        (quoted nil) (escaped nil) (depth 0))
    (loop for char across text do
      (cond (escaped (setf escaped nil))
            ((and quoted (char= char #\\)) (setf escaped t))
            ((char= char #\") (setf quoted (not quoted)))
            ((and (not quoted) (find char "[{"))
             (when (> (incf depth) 32) (error "JSON nesting exceeds budget")))
            ((and (not quoted) (find char "]}")) (decf depth))))
    (with-input-from-string (stream text)
      (let ((result (json:parse stream :object-as :alist)))
        (loop for char = (read-char stream nil) while char do
          (unless (find char '(#\Space #\Tab #\Return #\Newline)) (error "Trailing JSON data")))
        result))))

(defun json-field (object name)
  (unless (and (listp object) (every #'consp object)
               (= 1 (count name object :key #'car :test #'equal)))
    (error "Missing or duplicate JSON field"))
  (cdr (assoc name object :test #'equal)))

(defmethod request-target ((store gcs-store) operation key headers)
  (let* ((version (cdr (assoc "x-goog-if-generation-match" headers :test #'equal)))
         (rest (remove "x-goog-if-generation-match" headers :key #'car :test #'equal)))
    (case operation
      (:put
       (values :post (format nil "/upload/storage/v1/b/~A/o?uploadType=media&name=~A&ifGenerationMatch=~A&fields=bucket,name,generation"
                             (namespace store) (http:url-encode key :utf-8) version) rest))
      (:bucket (values :get (format nil "/storage/v1/b/~A?fields=name" (namespace store)) rest))
      (otherwise
       (values :get (format nil "/storage/v1/b/~A/o/~A?alt=media~@[&ifGenerationMatch=~A~]"
                            (namespace store) (http:url-encode key :utf-8) version) rest)))))

(defmethod authorization-headers ((store gcs-store) method path data headers credentials)
  (declare (ignore method path data headers))
  `(("Authorization" . ,(concatenate 'string "Bearer " credentials))))
(defmethod condition-headers ((store gcs-store) version)
  (unless (or (null version) (generation-p version))
    (core::fail 'core:storage-error "Expected a positive GCS generation token"))
  `(("x-goog-if-generation-match" . ,(or version "0"))))
(defmethod response-version ((store gcs-store) headers mutation &optional data key)
  (handler-case
      (let* ((object (when mutation (bounded-json data)))
             (value (if mutation (json-field object "generation") (cdr (assoc :x-goog-generation headers)))))
        (unless (and (generation-p value)
                     (or (not mutation)
                         (and (equal (namespace store) (json-field object "bucket"))
                              (equal key (json-field object "name")))))
          (error "Invalid GCS generation or object identity"))
        (copy-seq value))
    (error () (core::fail (if mutation 'core:ambiguous-object-write 'core:corrupt-state)
                         "GCS response lacks valid generation metadata or object identity"))))

(defmethod missing-object-p ((store gcs-store) status headers data)
  (declare (ignore headers data))
  ;; JSON/media 404 does not reliably distinguish missing object from bucket.
  ;; Confirm the namespace separately; a missing/forbidden bucket fails closed.
  (when (= status 404)
    (multiple-value-bind (body bucket-status) (perform-request store :bucket nil nil)
      (require-status bucket-status 200 nil)
      (unless (handler-case (equal (namespace store) (json-field (bounded-json body) "name"))
                (error () nil))
        (core::fail 'core:object-store-error "GCS bucket identity could not be verified"))
      t)))

(in-package #:ceto/gcs)
(defun make-gcs-store (&key bucket credential-source (endpoint "https://storage.googleapis.com")
                           ca-file (request-timeout 20) (body-limit (* 4 1024 1024))
                           (concurrency 4) allow-insecure-http)
  "Existing bucket via JSON API. Callback returns a refreshed OAuth bearer token.
Missing-object checks also require bucket metadata access. No credential discovery."
  (cloud::make-http-store 'cloud::gcs-store :gcs bucket endpoint credential-source ""
    (list :ca-file ca-file :request-timeout request-timeout :body-limit body-limit
          :concurrency concurrency :allow-insecure-http allow-insecure-http)))
