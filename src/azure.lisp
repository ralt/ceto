;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto/cloud)

(defclass azure-store (http-store)
  ((account :initarg :account :reader account)
   (authentication :initarg :authentication :reader authentication)))

(defun http-date ()
  (multiple-value-bind (second minute hour day month year weekday)
      (decode-universal-time (get-universal-time) 0)
    (format nil "~A, ~2,'0D ~A ~4,'0D ~2,'0D:~2,'0D:~2,'0D GMT"
            (nth weekday '("Mon" "Tue" "Wed" "Thu" "Fri" "Sat" "Sun")) day
            (nth (1- month) '("Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec"))
            year hour minute second)))

(defun azure-authorization (store method path data headers extra credentials)
  ;; Ceto sends no query parameters, MD5, content encodings or date conditions.
  ;; The account prefix is deliberately repeated in Azurite's path-style URI.
  (unless (and (<= (length credentials) 256)
               (every (lambda (c) (find c "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")) credentials))
    (core::fail 'core:object-store-error "Invalid Azure shared key"))
  (let* ((key (b64:base64-string-to-usb8-array credentials))
         (canonical (with-output-to-string (stream)
                      (dolist (entry (sort (copy-list extra) #'string< :key #'car))
                        (format stream "~A:~A~%" (car entry) (cdr entry)))))
         (fields (list (symbol-name method) "" ""
                       (if (and data (plusp (length data))) (princ-to-string (length data)) "")
                       "" (if data "application/octet-stream" "") "" ""
                       (or (cdr (assoc "If-Match" headers :test #'equalp)) "")
                       (or (cdr (assoc "If-None-Match" headers :test #'equalp)) "") ""
                       (or (cdr (assoc "Range" headers :test #'equalp)) "")
                       (format nil "~A/~A~A" canonical (account store) path)))
         (message (format nil "~{~A~^~%~}" fields))
         (hmac (ic:make-hmac key :sha256)))
    (unless (<= 16 (length key) 128) (core::fail 'core:object-store-error "Invalid Azure shared key size"))
    (ic:update-hmac hmac (sb-ext:string-to-octets message :external-format :utf-8))
    (format nil "SharedKey ~A:~A" (account store) (b64:usb8-array-to-base64-string (ic:hmac-digest hmac)))))

(defmethod authorization-headers ((store azure-store) method path data headers credentials)
  (let* ((extra (append (when (eq method :put) '(("x-ms-blob-type" . "BlockBlob")))
                        `(("x-ms-date" . ,(http-date)) ("x-ms-version" . "2023-11-03"))))
         (authorization (ecase (authentication store)
                          (:bearer (concatenate 'string "Bearer " credentials))
                          (:shared-key (azure-authorization store method path data headers extra credentials)))))
    (append extra `(("Authorization" . ,authorization)))))

(defmethod condition-headers ((store azure-store) version)
  (if version `(("If-Match" . ,(require-version version))) '(("If-None-Match" . "*"))))
(defmethod response-version ((store azure-store) headers mutation &optional data key)
  (declare (ignore data key))
  (let ((value (cdr (assoc :etag headers))))
    (unless (valid-version-p value)
      (core::fail (if mutation 'core:ambiguous-object-write 'core:corrupt-state)
                  "Azure response lacks a strong ETag"))
    (copy-seq value)))
(defmethod missing-object-p ((store azure-store) status headers data)
  (declare (ignore data))
  (and (= status 404) (equal (cdr (assoc :x-ms-error-code headers)) "BlobNotFound")))
(defmethod create-conflict-p ((store azure-store) status headers data)
  (declare (ignore data))
  (and (= status 409) (equal (cdr (assoc :x-ms-error-code headers)) "BlobAlreadyExists")))

(in-package #:ceto/azure)
(defun make-azure-store (&key account container credential-source endpoint emulator
                             (authentication :bearer) ca-file (request-timeout 20)
                             (body-limit (* 4 1024 1024)) (concurrency 4) allow-insecure-http)
  "Existing container. Callback returns an Entra bearer token or a base64 shared key.
EMULATOR adds ACCOUNT to the endpoint path; HTTP still requires explicit opt-in."
  (unless (and (cloud::ascii-token-p account 24 3)
               (every (lambda (c) (find c "abcdefghijklmnopqrstuvwxyz0123456789")) account)
               (cloud::ascii-token-p container 63 3)
               (every (lambda (c) (find c "abcdefghijklmnopqrstuvwxyz0123456789-")) container)
               (not (find (char container 0) "-"))
               (not (find (char container (1- (length container))) "-"))
               (not (search "--" container)) (member authentication '(:bearer :shared-key)))
    (core::fail 'core:storage-error "Invalid Azure account, container or authentication mode"))
  (cloud::make-http-store 'cloud::azure-store :azure container
    (or endpoint (format nil "https://~A.blob.core.windows.net" account)) credential-source
    (if emulator (format nil "/~A" account) "")
    (list :ca-file ca-file :request-timeout request-timeout :body-limit body-limit
          :concurrency concurrency :allow-insecure-http allow-insecure-http)
    :account (copy-seq account) :authentication authentication))
