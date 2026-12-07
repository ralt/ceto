;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(deftype octets () '(simple-array (unsigned-byte 8) (*)))

(defun bytes (length)
  (make-array length :element-type '(unsigned-byte 8) :initial-element 0))

(defun new-id ()
  "128 random bits; identifiers are opaque, not credentials."
  (ic:random-data 16 (ic:make-prng :os)))

(defun crc32 (buffer &optional (start 0) (end (length buffer)))
  "IEEE CRC-32: accidental corruption detection, not authentication."
  ;; Ironclad returns big-endian bytes; the disk field stores the number LE.
  (ic:ub32ref/be (ic:digest-sequence :crc32 buffer :start start :end end) 0))

(defun envelope (kind payload)
  ;; One bounded frame allocation; fixed fields still use declarative codecs.
  (let* ((end (+ 16 (length payload))) (data (bytes (+ end 4))))
    (replace data (encode-layout (make-envelope-header :kind kind :payload-size (length payload))))
    (replace data payload :start1 16)
    (replace data (encode-layout (make-checksum-layout :value (crc32 data 0 end))) :start1 end)
    data))

(defun checked-envelope-end (data kind maximum)
  (unless (<= 20 (length data) maximum)
    (fail 'corrupt-state "Binary envelope exceeds its size bound"))
  (let ((header (decode-layout 'envelope-header (subseq data 0 16)))
        (checksum (decode-layout 'checksum-layout (subseq data (- (length data) 4)))))
    (unless (and (= (envelope-header-kind header) kind)
                 (= (envelope-header-payload-size header) (- (length data) 20))
                 (= (checksum-layout-value checksum) (crc32 data 0 (- (length data) 4))))
      (fail 'corrupt-state "Invalid or unsupported Ceto record (kind ~D)" kind))
    (- (length data) 4)))

(defun decode-envelope (data kind &optional (maximum 4096))
  (subseq data 16 (checked-envelope-end data kind maximum)))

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
  ;; A unique temporary file avoids truncating the previous metadata file.
  (let ((temporary (make-pathname :name (format nil "tmp-~{~2,'0X~}"
                                               (coerce (new-id) 'list))
                                 :type nil :defaults path)))
    (write-durable-file temporary data)
    (boundary :metadata-synced)
    (sb-posix:rename (namestring temporary) (namestring path))
    (boundary :metadata-renamed)
    (sync-directory (make-pathname :name nil :type nil :defaults path))
    (boundary :directory-synced)))

(defun read-exact (stream count)
  (let ((data (bytes count)))
    (unless (= count (read-sequence data stream)) (fail 'corrupt-state "Short local storage read"))
    data))
