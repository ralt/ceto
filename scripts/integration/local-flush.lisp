;;; SPDX-License-Identifier: GPL-3.0-only
;;; File-backed component diagnostic only; the full SQL lab uses real block devices.
(load "tests/load.lisp")
(load "tests/device-fixture.lisp")
(let* ((root (pathname (uiop:getenv "CETO_FLUSH_DIAGNOSTIC"))) (count 200) (data (ceto::bytes 4096))
       (cache-ms nil) (direct-ms nil) (flushes nil))
  (assert (and root (probe-file "/etc/ceto-e2e-guest")))
  (ensure-directories-exist root)
  (with-open-file (stream (merge-pathnames "direct" root) :direction :output :if-exists :error :element-type '(unsigned-byte 8))
    (write-sequence data stream) (finish-output stream) (sb-posix:fsync stream) (ceto::sync-directory root)
    (let ((start (get-internal-real-time)))
      (dotimes (i count)
        (setf (aref data 0) (mod i 256))
        (file-position stream 0) (write-sequence data stream) (finish-output stream) (sb-posix:fsync stream))
      (setf direct-ms (* 1000d0 (/ (- (get-internal-real-time) start) internal-time-units-per-second)))))
  (let* ((directory (merge-pathnames "cache/" root)) (volume (ceto:new-id))
         (store (ceto:make-memory-store)) (cache nil) (session nil))
    (ensure-directories-exist directory) (sb-posix:chmod (namestring directory) #o700) (ceto::sync-directory root)
    (setf cache (ceto/test-device:create-cache directory volume 1048576))
    (ceto:create-volume store volume 1048576)
    (unwind-protect
         (progn
           (setf session (ceto:open-volume-session store cache))
           (ceto:session-write session 0 data) (ceto:session-flush session)
           (let ((start (get-internal-real-time)) (before (getf (ceto:session-state session) :flushes)))
             (dotimes (i count)
               (setf (aref data 0) (mod i 256)) (ceto:session-write session 0 data) (ceto:session-flush session))
             (setf cache-ms (* 1000d0 (/ (- (get-internal-real-time) start) internal-time-units-per-second))
                   flushes (- (getf (ceto:session-state session) :flushes) before))))
      (when session (ceto:close-volume-session session)) (ceto:close-cache cache)))
  (assert (= count flushes))
  (let ((report (make-hash-table :test 'equal)))
    (setf (gethash "iterations" report) count (gethash "bytes-per-write" report) 4096
          (gethash "direct-ms-total" report) direct-ms (gethash "cache-ms-total" report) cache-ms
          (gethash "direct-ms-per-write-flush" report) (/ direct-ms count)
          (gethash "cache-ms-per-write-flush" report) (/ cache-ms count)
          (gethash "cache-device-flushes" report) flushes
          (gethash "scope" report) "Regular-file test devices on one guest filesystem; no block frontend/Ceph/uploader")
    (with-open-file (stream (merge-pathnames "timing.json" root) :direction :output :if-exists :error) (yason:encode report stream))))
