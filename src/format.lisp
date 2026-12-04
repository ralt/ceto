;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(deftype octets () '(simple-array (unsigned-byte 8) (*)))

(defun bytes (length)
  (make-array length :element-type '(unsigned-byte 8) :initial-element 0))

(defun new-id ()
  "128 random bits; identifiers are opaque, not credentials."
  (ironclad:random-data 16 (ironclad:make-prng :os)))

(defun put-number (buffer offset width value)
  (unless (typep value `(integer 0 ,(1- (ash 1 (* 8 width)))))
    (error "Integer does not fit disk field: ~S" value))
  (ecase width
    (4 (setf (ironclad:ub32ref/le buffer offset) value))
    (8 (setf (ironclad:ub64ref/le buffer offset) value))))

(defun get-number (buffer offset width)
  (ecase width
    (4 (ironclad:ub32ref/le buffer offset))
    (8 (ironclad:ub64ref/le buffer offset))))

(defun crc32 (buffer &optional (start 0) (end (length buffer)))
  "IEEE CRC-32: accidental corruption detection, not authentication."
  ;; Ironclad returns the digest in big-endian order; the Ceto disk field stores
  ;; that numeric checksum little-endian. Keep the existing format unchanged.
  (ironclad:ub32ref/be (ironclad:digest-sequence :crc32 buffer :start start :end end) 0))

(defun envelope (kind payload)
  ;; CETO, version:u32, kind:u32, payload-length:u32, payload, CRC32:u32.
  (let ((out (bytes (+ 20 (length payload)))))
    (replace out #(67 69 84 79))
    (put-number out 4 4 1)
    (put-number out 8 4 kind)
    (put-number out 12 4 (length payload))
    (replace out payload :start1 16)
    (put-number out (- (length out) 4) 4 (crc32 out 0 (- (length out) 4)))
    out))

(defun decode-envelope (data kind &optional (maximum 4096))
  (unless (and (<= 20 (length data) maximum)
               (equalp (subseq data 0 4) #(67 69 84 79))
               (= (get-number data 4 4) 1)
               (= (get-number data 8 4) kind)
               (= (get-number data 12 4) (- (length data) 20))
               (= (get-number data (- (length data) 4) 4)
                  (crc32 data 0 (- (length data) 4))))
    (fail 'corrupt-state "Invalid or unsupported Ceto record (kind ~D)" kind))
  (subseq data 16 (- (length data) 4)))

(defun read-small-file (path)
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let ((n (file-length s)))
      (unless (<= 20 n 4096) (fail 'corrupt-state "Invalid metadata size: ~A" path))
      (let ((data (bytes n)))
        (unless (= (read-sequence data s) n) (fail 'corrupt-state "Short metadata: ~A" path))
        data))))

(defvar *persistence-hook* nil "Test fault hook, called after persistence boundaries.")
(defun boundary (name) (when *persistence-hook* (funcall *persistence-hook* name)))

(defun sync-directory (directory)
  (let ((fd (sb-posix:open (namestring directory) sb-posix:o-rdonly)))
    (unwind-protect (sb-posix:fsync fd) (sb-posix:close fd))))

(defun write-durable-file (path data)
  (with-open-file (s path :direction :output :if-exists :error
                         :element-type '(unsigned-byte 8))
    (write-sequence data s)
    (finish-output s)
    (sb-posix:fsync s)))

(defun replace-durable-file (path data)
  ;; A unique temporary file avoids truncating the previous recovery frontier.
  (let ((temporary (make-pathname :name (format nil "tmp-~{~2,'0X~}"
                                               (coerce (new-id) 'list))
                                 :type nil :defaults path)))
    (write-durable-file temporary data)
    (boundary :metadata-synced)
    (sb-posix:rename (namestring temporary) (namestring path))
    (boundary :metadata-renamed)
    (sync-directory (make-pathname :name nil :type nil :defaults path))
    (boundary :directory-synced)))
