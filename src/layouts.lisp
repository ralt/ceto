;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defvar *layout-input* nil)
(defvar *layout-input-size* 0)

(defun checked-field-length (count maximum)
  ;; Evaluated by DEFBINARY before allocating variable-length arrays.
  (unless (and (<= 0 count maximum)
               (or (null *layout-input*)
                   (<= count (- *layout-input-size* (file-position *layout-input*)))))
    (fail 'corrupt-state "Binary field exceeds its allocation or input bound"))
  count)

(lisp-binary:defbinary envelope-header (:byte-order :little-endian)
  (signature #x4f544543 :type (lisp-binary:magic :actual-type (unsigned-byte 32) :value #x4f544543))
  (version 1 :type (lisp-binary:magic :actual-type (unsigned-byte 32) :value 1))
  (kind 0 :type (unsigned-byte 32))
  (payload-size 0 :type (unsigned-byte 32)))

(lisp-binary:defbinary checksum-layout (:byte-order :little-endian)
  (value 0 :type (unsigned-byte 32)))

(lisp-binary:defbinary cache-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (size 0 :type (unsigned-byte 64))
  (sector 0 :type (unsigned-byte 32)))

(lisp-binary:defbinary head-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (size 0 :type (unsigned-byte 64))
  (dirty 0 :type (unsigned-byte 8))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (owner (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (sector 0 :type (unsigned-byte 32)))

(lisp-binary:defbinary journal-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (generation (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (size 0 :type (unsigned-byte 64))
  (sector 0 :type (unsigned-byte 32)))

(lisp-binary:defbinary write-layout (:byte-order :little-endian)
  (sequence 0 :type (unsigned-byte 64))
  (offset 0 :type (unsigned-byte 64))
  (length 0 :type (unsigned-byte 32))
  (data (make-array 0 :element-type '(unsigned-byte 8)) :type (simple-array (unsigned-byte 8) ((checked-field-length length 1048576)))))

(lisp-binary:defbinary frontier-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (generation (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (sequence 0 :type (unsigned-byte 64))
  (end 0 :type (unsigned-byte 64)))

(lisp-binary:defbinary owner-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (generation (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (owner (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (node (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (length 0 :type (unsigned-byte 32))
  (path (make-array 0 :element-type '(unsigned-byte 8)) :type (simple-array (unsigned-byte 8) ((checked-field-length length 2048)))))

(defun encode-layout (record)
  (let* ((*layout-input* nil)
         (data (flexi-streams:with-output-to-sequence (s)
                 (lisp-binary:write-binary record s))))
    (make-array (length data) :element-type '(unsigned-byte 8) :initial-contents data)))

(defun decode-layout (type data)
  (handler-case
      (flexi-streams:with-input-from-sequence (s data)
        (let* ((*layout-input* s) (*layout-input-size* (length data))
               (record (lisp-binary:read-binary type s)))
          (unless (= (file-position s) (length data))
            (fail 'corrupt-state "Trailing bytes in binary layout ~S" type))
          record))
    (error () (fail 'corrupt-state "Invalid or truncated binary layout ~S" type))))

(defun encode-record (kind record)
  (envelope kind (encode-layout record)))

(defun decode-record (data kind type &optional (maximum 4096))
  (decode-layout type (decode-envelope data kind maximum)))
