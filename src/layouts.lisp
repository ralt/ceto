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

(bin:defbinary envelope-header (:byte-order :little-endian)
  (signature #x4f544543 :type (bin:magic :actual-type (unsigned-byte 32) :value #x4f544543))
  (version 1 :type (bin:magic :actual-type (unsigned-byte 32) :value 1))
  (kind 0 :type (unsigned-byte 32))
  (payload-size 0 :type (unsigned-byte 32)))

(bin:defbinary checksum-layout (:byte-order :little-endian)
  (value 0 :type (unsigned-byte 32)))

(bin:defbinary cache-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (size 0 :type (unsigned-byte 64))
  (sector 0 :type (unsigned-byte 32)))

(bin:defbinary head-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (size 0 :type (unsigned-byte 64))
  (dirty 0 :type (unsigned-byte 8))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (owner (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (sector 0 :type (unsigned-byte 32)))

(bin:defbinary journal-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (generation (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (size 0 :type (unsigned-byte 64))
  (sector 0 :type (unsigned-byte 32)))

(bin:defbinary write-layout (:byte-order :little-endian)
  (sequence 0 :type (unsigned-byte 64))
  (offset 0 :type (unsigned-byte 64))
  (length 0 :type (unsigned-byte 32))
  (data (make-array 0 :element-type '(unsigned-byte 8)) :type (simple-array (unsigned-byte 8) ((checked-field-length length 1048576)))))

(bin:defbinary frontier-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (generation (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (sequence 0 :type (unsigned-byte 64))
  (end 0 :type (unsigned-byte 64)))

(bin:defbinary owner-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (generation (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (owner (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (node (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (length 0 :type (unsigned-byte 32))
  (path (make-array 0 :element-type '(unsigned-byte 8)) :type (simple-array (unsigned-byte 8) ((checked-field-length length 2048)))))

(defun encode-layout (record)
  (let* ((*layout-input* nil)
         (data (fs:with-output-to-sequence (s)
                 (bin:write-binary record s))))
    (make-array (length data) :element-type '(unsigned-byte 8) :initial-contents data)))

(defun decode-layout (type data)
  (handler-case
      (fs:with-input-from-sequence (s data)
        (let* ((*layout-input* s) (*layout-input-size* (length data))
               (record (bin:read-binary type s)))
          (unless (= (file-position s) (length data))
            (fail 'corrupt-state "Trailing bytes in binary layout ~S" type))
          record))
    (error () (fail 'corrupt-state "Invalid or truncated binary layout ~S" type))))

(defun encode-record (kind record)
  (envelope kind (encode-layout record)))

(defun decode-record (data kind type &optional (maximum 4096))
  (decode-layout type (decode-envelope data kind maximum)))

;; Upload metadata is separate from the local journal and volume ownership head.
;; Kinds 7/9 share this descriptor; kind 9 has no provider version yet.
(bin:defbinary upload-layout (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (generation (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (owner (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (first 0 :type (unsigned-byte 64)) (last 0 :type (unsigned-byte 64))
  (start 0 :type (unsigned-byte 64)) (end 0 :type (unsigned-byte 64))
  (previous (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (32)))
  (digest (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (32)))
  (size 0 :type (unsigned-byte 32)) (token-kind 0 :type (unsigned-byte 8))
  (token-length 0 :type (unsigned-byte 32))
  (token (make-array 0 :element-type '(unsigned-byte 8)) :type (simple-array (unsigned-byte 8) ((checked-field-length token-length 512)))))

;; Kind 8 payload: this 132-byte header followed by raw journal write frames.
(bin:defbinary upload-segment-header (:byte-order :little-endian)
  (volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (cache (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (generation (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (owner (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (16)))
  (first 0 :type (unsigned-byte 64)) (last 0 :type (unsigned-byte 64))
  (start 0 :type (unsigned-byte 64)) (end 0 :type (unsigned-byte 64))
  (previous (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0) :type (simple-array (unsigned-byte 8) (32)))
  (length 0 :type (unsigned-byte 32)))
