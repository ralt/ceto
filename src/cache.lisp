;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

;; Linux flock locks the open file description, unlike process-wide fcntl locks.
(sb-alien:define-alien-routine ("flock" %flock) sb-alien:int
  (fd sb-alien:int) (operation sb-alien:int))

(defstruct (cache (:constructor %make-cache)) directory volume id size sector-size lock storage)

(defun validate-geometry (size sector-size)
  (unless (and (typep size '(integer 1 18446744073709551615))
               (typep sector-size '(integer 512 65536))
               (= (logcount sector-size) 1) (zerop (mod size sector-size)))
    (error "Invalid volume size or logical sector size")))

(defun acquire-cache-lock (directory)
  (let ((s (open (merge-pathnames "lock" directory) :direction :io
                 :if-exists :overwrite :if-does-not-exist :create
                 :element-type '(unsigned-byte 8))))
    (unless (zerop (%flock (sb-sys:fd-stream-fd s) 6)) ; LOCK_EX | LOCK_NB
      (close s)
      (fail 'ownership-conflict "Cache is locked or cannot be locked: ~A" directory))
    s))

(defun require-open-cache (cache)
  (unless (and (cache-lock cache) (open-stream-p (cache-lock cache)))
    (fail 'ownership-conflict "Cache lock is closed")))

(defun cache-identity (volume id size sector-size)
  (unless (and (= (length volume) 16) (= (length id) 16) (plusp size))
    (error "Invalid cache identity"))
  (validate-geometry size sector-size)
  (encode-record 1 (make-cache-layout :volume volume :cache id :size size :sector sector-size)))

(defun create-cache (directory volume size &key device (sector-size 4096) (slot-limit 1024))
  "DIRECTORY must already exist and be durably created by its owner."
  (validate-geometry size sector-size)
  (unless device (error "An explicit cache block device or regular test device is required"))
  (let* ((directory (truename directory)) (lock (acquire-cache-lock directory)))
    (handler-case
        (let ((id (new-id)))
          (write-durable-file (merge-pathnames "identity" directory)
                              (cache-identity volume id size sector-size))
          (sync-directory directory)
          (let ((cache (%make-cache :directory directory :volume (copy-seq volume)
                                    :id id :size size :sector-size sector-size :lock lock)))
            (setf (cache-storage cache) (open-local-storage cache device :create t :slot-limit slot-limit))
            cache))
      (error (e) (close lock) (error e)))))

(defun open-cache (directory volume size &key device (sector-size 4096) (slot-limit 1024))
  (validate-geometry size sector-size)
  (unless device (error "An explicit cache device is required"))
  (let* ((directory (truename directory)) (lock (acquire-cache-lock directory)))
    (handler-case
        (let ((p (decode-record (read-small-file (merge-pathnames "identity" directory)) 1 'cache-layout)))
          (unless (and (equalp volume (cache-layout-volume p))
                       (= size (cache-layout-size p)) (= sector-size (cache-layout-sector p)))
            (fail 'corrupt-state "Cache volume/size mismatch"))
          (let ((cache (%make-cache :directory directory :volume (copy-seq volume)
                                    :id (cache-layout-cache p) :size size :sector-size sector-size :lock lock)))
            (setf (cache-storage cache) (open-local-storage cache device :slot-limit slot-limit))
            cache))
      (error (e) (close lock) (error e)))))

(defun close-cache (cache)
  (let ((storage (cache-storage cache)))
    (when storage
      (when (local-storage-session storage) (fail 'ownership-conflict "Close the volume session before releasing its cache"))
      (when (local-storage-stream storage)
        (close (local-storage-stream storage) :abort t)
        (setf (local-storage-stream storage) nil))))
  (when (cache-lock cache) (close (cache-lock cache)) (setf (cache-lock cache) nil)))
