;;; SPDX-License-Identifier: GPL-3.0-only
(load "tests/load.lisp")
(asdf:load-system :ceto/cloud-tests)
(in-package #:ceto/tests)

(destructuring-bind (mode path point) (uiop:command-line-arguments)
  (let* ((directory (pathname path)) (store (test-cloud-store))
         (prepare (string= mode "prepare"))
         (volume (if prepare (new-id)
                     (ceto::cache-layout-volume (ceto::decode-record
                       (read-small-file (merge-pathnames "identity" directory)) 1 'ceto::cache-layout))))
         (cache (if prepare (create-cache directory volume 8192) (open-cache directory volume 8192)))
         (journal (open-journal cache :create prepare)) (session nil) (uploader nil))
    (unwind-protect
         (progn
           (when prepare (create-volume store volume 8192))
           (setf session (ceto:open-volume-session store journal))
           (cond
             (prepare
              (ceto:session-write session 0 (filled 4096 7))
              (ceto:session-write session 4096 (filled 4096 9))
              (ceto:session-flush session))
             ((string= mode "interrupt")
              (setf uploader (ceto:start-uploader session :background nil :chunk-size 8192))
              (ceto:configure-clean-cache session :byte-budget 32768 :entry-limit 2)
              (let ((*persistence-hook*
                      (lambda (boundary)
                        (when (string-equal point (symbol-name boundary))
                          (write-line "READY") (finish-output)
                          ;; Parent SIGKILLs this process; no unwinding runs.
                          (loop (sleep 1))))))
                (ceto:upload-next-chunk uploader))
              (error "Boundary not reached"))
             ((string= mode "verify")
              (setf uploader (ceto:start-uploader session :background nil :chunk-size 8192))
              (ceto:configure-clean-cache session :byte-budget 32768 :entry-limit 2)
              (loop while (ceto:upload-next-chunk uploader))
              (assert (= 80 (getf (ceto:session-state session) :journal-used)))
              (assert (= 0 (getf (ceto:session-state session) :index-entries)))
              (assert (equalp (ceto:session-read session 0 8192)
                              (concatenate 'octets (filled 4096 7) (filled 4096 9))))
              (assert (= 8352 (journal-used journal))) ; sparse logical end, not occupied bytes
              (assert (= 1 (ceto::head-layout-dirty (ceto::decode-record
                             (object-read store (ceto::volume-key volume)) 2 'ceto::head-layout))))
              (write-line "VERIFIED"))))
      (when uploader (ceto:stop-uploader uploader))
      (when session (ceto:close-volume-session session))
      (close-journal journal) (close-cache cache))))
