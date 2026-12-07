;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defgeneric object-read (store key)
  (:documentation "Return octets and opaque version, or NIL NIL if absent. Errors propagate."))
(defgeneric object-replace (store key expected-version bytes)
  (:documentation "Atomic conditional PUT; NIL means create-if-absent. Return new version or signal ownership-conflict. Timeouts are ambiguous; never blindly retry."))

(defgeneric object-read-range (store key expected-version offset length)
  (:documentation "Return exactly LENGTH bytes from EXPECTED-VERSION. Missing data,
version mismatch, short ranges and provider failures are errors, never holes."))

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

(defun validate-object-range (offset length)
  (unless (and (typep offset '(unsigned-byte 64)) (typep length '(integer 1 1048576))
               (<= (+ offset length) 18446744073709551616))
    (fail 'storage-error "Invalid bounded object range")))

(defmethod object-read-range ((store memory-store) key expected-version offset length)
  (validate-object-range offset length)
  (sb-thread:with-mutex ((memory-store-mutex store))
    (let ((entry (gethash key (memory-store-objects store))))
      (unless entry (fail 'corrupt-state "Required object is missing"))
      (unless (and expected-version (eql expected-version (cdr entry)))
        (fail 'ownership-conflict "Object version changed"))
      (unless (<= (+ offset length) (length (car entry)))
        (fail 'corrupt-state "Object range exceeds stored bytes"))
      (subseq (car entry) offset (+ offset length)))))

(defun volume-key (volume)
  (format nil "volumes/~{~2,'0x~}/head" (coerce volume 'list)))

(defun volume-head (volume size sector-size &optional cache owner)
  ;; volume:16, size:u64, dirty:u8, cache:16, owner:16, sector-size:u32.
  (encode-record 2 (make-head-layout :volume volume :size size :sector sector-size
                                    :dirty (if cache 1 0) :cache (or cache (bytes 16))
                                    :owner (or owner (bytes 16)))))

(defun read-volume-head (store cache)
  (multiple-value-bind (data version) (object-read store (volume-key (cache-volume cache)))
    (unless (and data version) (fail 'corrupt-state "Remote volume head is missing"))
    (let ((p (decode-record data 2 'head-layout)))
      (unless (and (equalp (head-layout-volume p) (cache-volume cache))
                   (= (head-layout-size p) (cache-size cache))
                   (= (head-layout-sector p) (cache-sector-size cache))
                   (member (head-layout-dirty p) '(0 1))
                   (or (= (head-layout-dirty p) 1)
                       (and (every #'zerop (head-layout-cache p)) (every #'zerop (head-layout-owner p)))))
        (fail 'corrupt-state "Invalid remote volume head or geometry"))
      (values p version))))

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
  (multiple-value-bind (p version) (read-volume-head store cache)
      (unless (zerop (head-layout-dirty p))
        (fail 'ownership-conflict "Volume requires dirty recovery; takeover is disabled"))
      (let ((owner (new-id)))
        (object-replace store (volume-key (cache-volume cache)) version
                        (volume-head (cache-volume cache) (cache-size cache)
                                     (cache-sector-size cache) (cache-id cache) owner))
        owner)))
