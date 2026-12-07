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

(defun read-bounded-octets (stream count maximum)
  "lisp-binary CUSTOM field: validate before one bulk read, returning byte count."
  (let* ((size (checked-field-length count maximum))
         (data (make-array size :element-type '(unsigned-byte 8))))
    (unless (= size (read-sequence data stream)) (fail 'corrupt-state "Short binary payload"))
    (values data size)))

(defun write-bounded-octets (data stream count maximum)
  "Keep fixed fields declarative; avoid per-byte integer codecs for payloads."
  (checked-field-length count maximum)
  (unless (and (typep data '(simple-array (unsigned-byte 8) (*))) (= (length data) count))
    (fail 'corrupt-state "Binary payload length disagrees with its header"))
  (write-sequence data stream)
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
  (data (make-array 0 :element-type '(unsigned-byte 8))
        :type (bin:custom :reader (lambda (stream) (read-bounded-octets stream length 1048576))
                          :writer (lambda (data stream) (write-bounded-octets data stream length 1048576))
                          :lisp-type (simple-array (unsigned-byte 8) (*)))))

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

;; Kinds 7/8/9 belonged to the removed journal-segment uploader. Do not reuse.
;; Kind 10 reuses FRONTIER-LAYOUT for the safely reclaimed journal prefix.
(bin:defbinary chunk-catalog-layout (:byte-order :little-endian)
  (volume (bytes 16) :type (simple-array (unsigned-byte 8) (16)))
  (cache (bytes 16) :type (simple-array (unsigned-byte 8) (16)))
  (generation (bytes 16) :type (simple-array (unsigned-byte 8) (16)))
  (owner (bytes 16) :type (simple-array (unsigned-byte 8) (16)))
  (chunk-size 0 :type (unsigned-byte 32))
  (count 0 :type (unsigned-byte 64))
  (covered 0 :type (unsigned-byte 64)))

(bin:defbinary chunk-entry-layout (:byte-order :little-endian)
  (offset 0 :type (unsigned-byte 64))
  (sequence 0 :type (unsigned-byte 64))
  (digest (bytes 32) :type (simple-array (unsigned-byte 8) (32)))
  (token-kind 0 :type (unsigned-byte 8))
  (token-length 0 :type (unsigned-byte 32))
  (token (bytes 0) :type (simple-array (unsigned-byte 8) ((checked-field-length token-length 512)))))

(bin:defbinary chunk-data-layout (:byte-order :little-endian)
  (volume (bytes 16) :type (simple-array (unsigned-byte 8) (16)))
  (owner (bytes 16) :type (simple-array (unsigned-byte 8) (16)))
  (offset 0 :type (unsigned-byte 64))
  (sequence 0 :type (unsigned-byte 64))
  (length 0 :type (unsigned-byte 32))
  (data (bytes 0)
        :type (bin:custom :reader (lambda (stream) (read-bounded-octets stream length 1048576))
                          :writer (lambda (data stream) (write-bounded-octets data stream length 1048576))
                          :lisp-type (simple-array (unsigned-byte 8) (*)))))

;; Kind 16: optional clean cache configuration; kind 15 uses CHUNK-ENTRY-LAYOUT
;; with no provider token, followed by its exact kind-14 payload object.
(bin:defbinary clean-config-layout (:byte-order :little-endian)
  (volume (bytes 16) :type (simple-array (unsigned-byte 8) (16)))
  (cache (bytes 16) :type (simple-array (unsigned-byte 8) (16)))
  (generation (bytes 16) :type (simple-array (unsigned-byte 8) (16)))
  (owner (bytes 16) :type (simple-array (unsigned-byte 8) (16)))
  (byte-budget 0 :type (unsigned-byte 64))
  (entry-limit 0 :type (unsigned-byte 32))
  (aging-interval 0 :type (unsigned-byte 32))
  (chunk-size 0 :type (unsigned-byte 32)))
