;;; SPDX-License-Identifier: GPL-3.0-only
;;; Component diagnostic only: same guest filesystem, one writer, no uploader.
(load "tests/load.lisp")
(let* ((root (pathname (uiop:getenv "CETO_FLUSH_DIAGNOSTIC")))
       (count 200) (data (ceto::bytes 4096)) (journal-ms nil) (direct-ms nil))
  (assert (and root (probe-file "/etc/ceto-e2e-guest")))
  (ensure-directories-exist root)
  (with-open-file (stream (merge-pathnames "direct" root) :direction :output :if-exists :error :element-type '(unsigned-byte 8))
    (write-sequence data stream) (finish-output stream) (sb-posix:fsync stream)
    (ceto::sync-directory root) ; make the initial filename durable outside timing
    (let ((start (get-internal-real-time)))
      (dotimes (i count)
        (setf (aref data 0) (mod i 256))
        (file-position stream 0) (write-sequence data stream) (finish-output stream) (sb-posix:fsync stream))
      (setf direct-ms (* 1000d0 (/ (- (get-internal-real-time) start) internal-time-units-per-second)))))
  (let ((directory (merge-pathnames "journal/" root)))
    (ensure-directories-exist directory) (sb-posix:chmod (namestring directory) #o700)
    (ceto::sync-directory root))
  (let* ((cache (ceto:create-cache (merge-pathnames "journal/" root) (ceto:new-id) 1048576))
         (journal (ceto:open-journal cache :create t :budget 2097152)))
    (unwind-protect
         (let ((start (get-internal-real-time)))
           (dotimes (i count)
             (setf (aref data 0) (mod i 256))
             (ceto:append-write journal 0 data) (ceto:flush-journal journal))
           (setf journal-ms (* 1000d0 (/ (- (get-internal-real-time) start) internal-time-units-per-second))))
      (ceto:close-journal journal) (ceto:close-cache cache)))
  (let ((report (make-hash-table :test 'equal)))
    (setf (gethash "iterations" report) count
          (gethash "bytes-per-write" report) 4096
          (gethash "direct-ms-total" report) direct-ms
          (gethash "journal-ms-total" report) journal-ms
          (gethash "direct-ms-per-write-flush" report) (/ direct-ms count)
          (gethash "journal-ms-per-write-flush" report) (/ journal-ms count)
          (gethash "scope" report) "Local component latency; no NBD/Ceph, no uploader; same guest filesystem")
    (with-open-file (out (merge-pathnames "timing.json" root) :direction :output :if-exists :error)
      (yason:encode report out))))
