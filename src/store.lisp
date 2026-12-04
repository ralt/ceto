;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defgeneric object-read (store key)
  (:documentation "Return octets and opaque version, or NIL NIL if absent. Errors propagate."))
(defgeneric object-replace (store key expected-version bytes)
  (:documentation "Atomic conditional PUT; NIL means create-if-absent. Return new version or signal ownership-conflict. Timeouts are ambiguous; never blindly retry."))

(defstruct (memory-store (:constructor make-memory-store ()))
  (objects (make-hash-table :test 'equal)) (next-version 0)
  (mutex (sb-thread:make-mutex :name "test object store")))

(defmethod object-read ((store memory-store) key)
  (sb-thread:with-mutex ((memory-store-mutex store))
    (let ((entry (gethash key (memory-store-objects store))))
      (values (when entry (copy-seq (car entry))) (cdr entry)))))

(defmethod object-replace ((store memory-store) key expected-version data)
  (sb-thread:with-mutex ((memory-store-mutex store))
    (unless (eql expected-version (cdr (gethash key (memory-store-objects store))))
      (fail 'ownership-conflict "Conditional publication lost for ~A" key))
    (let ((version (incf (memory-store-next-version store))))
      (setf (gethash key (memory-store-objects store)) (cons (copy-seq data) version))
      version)))

(defun volume-key (volume)
  (format nil "volumes/~{~2,'0x~}/head" (coerce volume 'list)))

(defun volume-head (volume size sector-size &optional cache owner)
  ;; volume:16, size:u64, dirty:u8, cache:16, owner:16, sector-size:u32.
  (let ((p (bytes 61)))
    (replace p volume) (put-number p 16 8 size)
    (put-number p 57 4 sector-size)
    (when cache
      (setf (aref p 24) 1)
      (replace p cache :start1 25) (replace p owner :start1 41))
    (envelope 2 p)))

(defun create-volume (store volume size &key (sector-size 4096))
  (validate-geometry size sector-size)
  (unless (and (= (length volume) 16) (typep size '(integer 1 18446744073709551615)))
    (error "Invalid volume identity/size"))
  (object-replace store (volume-key volume) nil (volume-head volume size sector-size)))

(defun mark-dirty (store cache)
  "Claim a CLEAN volume before any local-only durable writes. No lease/takeover.
All dirty reattachment is currently rejected, including a matching cache.
This foundation does not yet authorize serving I/O or implement dirty recovery."
  (require-open-cache cache)
  (multiple-value-bind (data version) (object-read store (volume-key (cache-volume cache)))
    (unless data (fail 'corrupt-state "Remote volume is missing"))
    (let ((p (decode-envelope data 2)))
      (unless (and (= (length p) 61)
                   (equalp (subseq p 0 16) (cache-volume cache))
                   (= (get-number p 16 8) (cache-size cache))
                   (= (get-number p 57 4) (cache-sector-size cache)))
        (fail 'corrupt-state "Remote volume identity mismatch"))
      (unless (and (zerop (aref p 24)) (every #'zerop (subseq p 25 57)))
        (fail 'ownership-conflict "Volume requires dirty recovery; takeover is disabled"))
      (let ((owner (new-id)))
        (object-replace store (volume-key (cache-volume cache)) version
                        (volume-head (cache-volume cache) (cache-size cache)
                                     (cache-sector-size cache) (cache-id cache) owner))
        owner))))
