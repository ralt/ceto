;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

;; Linux flock locks the open file description, unlike process-wide fcntl locks.
(sb-alien:define-alien-routine ("flock" %flock) sb-alien:int
  (fd sb-alien:int) (operation sb-alien:int))

(defstruct (cache (:constructor %make-cache)) directory volume id size sector-size lock journal)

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
  (let ((p (bytes 44)))
    (replace p volume) (replace p id :start1 16) (put-number p 32 8 size)
    (put-number p 40 4 sector-size)
    (envelope 1 p)))

(defun create-cache (directory volume size &key (sector-size 4096))
  "DIRECTORY must already exist and be durably created by its owner."
  (validate-geometry size sector-size)
  (let* ((directory (truename directory)) (lock (acquire-cache-lock directory)))
    (handler-case
        (let ((id (new-id)))
          (write-durable-file (merge-pathnames "identity" directory)
                              (cache-identity volume id size sector-size))
          (sync-directory directory)
          (%make-cache :directory directory :volume (copy-seq volume)
                       :id id :size size :sector-size sector-size :lock lock))
      (error (e) (close lock) (error e)))))

(defun open-cache (directory volume size &key (sector-size 4096))
  (validate-geometry size sector-size)
  (let* ((directory (truename directory)) (lock (acquire-cache-lock directory)))
    (handler-case
        (let ((p (decode-envelope (read-small-file (merge-pathnames "identity" directory)) 1)))
          (unless (and (= (length p) 44) (equalp volume (subseq p 0 16))
                       (= size (get-number p 32 8)) (= sector-size (get-number p 40 4)))
            (fail 'corrupt-state "Cache volume/size mismatch"))
          (%make-cache :directory directory :volume (copy-seq volume)
                       :id (subseq p 16 32) :size size :sector-size sector-size :lock lock))
      (error (e) (close lock) (error e)))))

(defun close-cache (cache)
  (when (cache-journal cache)
    (fail 'ownership-conflict "Close the journal before releasing the cache lock"))
  (when (cache-lock cache) (close (cache-lock cache)) (setf (cache-lock cache) nil)))
