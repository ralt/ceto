;;; SPDX-License-Identifier: GPL-3.0-only
(load "tests/load.lisp")
(assert (find-package :swank))
(assert (find-package :swank-repl))
(assert (not (find-package :fiveam)))
(assert (not (getf (ceto:swank-server-state) :listening)))
;; Exercise the library's asynchronous registration race before publishing ready.
(dotimes (i 20)
  (ceto:start-swank-server :port 0)
  (ceto:stop-swank-server))
(defun ready (&optional (port 0))
  (let ((actual (ceto:start-swank-server :port port)))
    (handler-case (progn (ceto:start-swank-server :port 0) (error "Duplicate listener escaped"))
      (ceto:ownership-conflict () nil))
    ;; Verify the actual socket binding, not merely Ceto's configuration report.
    (let ((socket (swank::with-lock swank::*connection-lock*
                    (first (find actual swank::*servers* :key #'second)))))
      (assert (equalp #(127 0 0 1) (sb-bsd-sockets:socket-name socket))))
    (format t "~&READY ~D~%" actual) (finish-output)))
(unwind-protect
     (progn
       (ready)
       (loop for line = (read-line *standard-input* nil) while line do
         (cond ((string= line "STOP")
                (ceto:stop-swank-server)
                (assert (not (getf (ceto:swank-server-state) :listening)))
                (format t "STOPPED~%") (finish-output))
               ((uiop:string-prefix-p "START " line) (ready (parse-integer line :start 6)))
               ((string= line "QUIT") (return))
               (t (error "Unknown harness command")))))
  (ceto:stop-swank-server))
