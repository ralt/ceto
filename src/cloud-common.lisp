;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto/cloud)

(defgeneric store-state (store))
(defgeneric set-credential-source (store source))
(defgeneric store-statistics (store))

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
  (let* ((snapshot (core:statistics-snapshot (store-statistics store)))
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
