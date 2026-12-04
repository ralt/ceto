;;; SPDX-License-Identifier: GPL-3.0-only
(load "tests/load.lisp")
(in-package #:ceto)

(defun stop-at-boundary ()
  (write-line "READY") (finish-output)
  ;; The Python parent sends SIGKILL; no unwinding or close handlers run.
  (loop (sleep 1)))

(defun run-session-worker (mode dir point)
  ;; The frozen head is a test oracle for an already-published remote owner.
  ;; It does not emulate network failures or provider persistence guarantees.
  (let* ((volume (make-array 16 :element-type '(unsigned-byte 8) :initial-element 1))
         (store (make-memory-store)) (prepare (string= mode "session-prepare"))
         (c (if prepare (create-cache dir volume 8192) (open-cache dir volume 8192)))
         (j (open-journal c :create prepare)) (session nil)
         (head-path (merge-pathnames "remote-head-oracle" dir)))
    (if prepare
        (create-volume store volume 8192)
        (object-replace store (volume-key volume) nil (read-small-file head-path)))
    (setf session (open-volume-session store j))
    (cond
      (prepare
       (write-durable-file head-path (object-read store (volume-key volume)))
       (sync-directory dir)
       (session-write session 0 (make-array 4096 :element-type '(unsigned-byte 8) :initial-element 7))
       (session-flush session))
      ((string= mode "session-interrupt")
       (let ((*persistence-hook* (lambda (p) (when (string-equal point (symbol-name p))
                                             (stop-at-boundary)))))
         (session-write session 4096 (make-array 4096 :element-type '(unsigned-byte 8)
                                                      :initial-element 9))
         (assert (every (lambda (b) (= b 9)) (session-read session 4096 4096)))
         (when (string= point "accepted") (stop-at-boundary))
         (session-flush session))
       (if (string= point "acknowledged") (stop-at-boundary) (error "Boundary not reached")))
      ((string= mode "session-verify")
       (let ((image (session-read session 0 8192)))
         (assert (every (lambda (b) (= b 7)) (subseq image 0 4096)))
         (assert (every (lambda (b) (= b (if (string= point "acknowledged") 9 0)))
                        (subseq image 4096)))
         (write-line "VERIFIED"))))
    (close-volume-session session) (close-cache c)))

(destructuring-bind (mode path point) (uiop:command-line-arguments)
  (let* ((dir (pathname path)) (volume (make-array 16 :element-type '(unsigned-byte 8)
                                                  :initial-element 1)))
    (cond
      ((member mode '("session-prepare" "session-interrupt" "session-verify") :test #'equal)
       (run-session-worker mode dir point))
      ((string= mode "prepare")
       (let* ((c (create-cache dir volume 4096)) (j (open-journal c :create t)))
         (append-write j 0 (make-array 16 :element-type '(unsigned-byte 8) :initial-element 7))
         (flush-journal j) (close-journal j) (close-cache c)))
      ((string= mode "probe-lock")
       (handler-case
           (progn (open-cache dir volume 4096) (error "Competing cache open succeeded"))
         (ownership-conflict () (write-line "LOCKED"))))
      (t
       (let ((c (open-cache dir volume 4096)))
         (when (string= mode "hold-lock") (stop-at-boundary))
         (let ((j (open-journal c)))
           (cond
             ((string= mode "interrupt")
              (if (string= point "partial-tail")
                  (progn
                    (write-sequence #(67 69 84 79 1) (journal-stream j))
                    (finish-output (journal-stream j))
                    (stop-at-boundary))
                  (progn
                    (append-write j 16 (make-array 16 :element-type '(unsigned-byte 8)
                                                    :initial-element 9))
                    (let ((*persistence-hook*
                            (lambda (p) (when (string-equal point (symbol-name p))
                                          (stop-at-boundary)))))
                      (flush-journal j))
                    (if (string= point "acknowledged") (stop-at-boundary)
                        (error "Boundary was not reached: ~A" point)))))
             ((string= mode "verify")
              (let ((image (bytes 4096)))
                (replay-journal j (lambda (offset data) (replace image data :start1 offset)))
                (assert (every (lambda (b) (= b 7)) (subseq image 0 16)))
                (let ((expected (if (member point '("metadata-renamed" "directory-synced"
                                                   "acknowledged") :test #'equal) 9 0)))
                  (assert (every (lambda (b) (= b expected)) (subseq image 16 32))))
                (assert (every #'zerop (subseq image 32)))
                (write-line "VERIFIED")))
             (t (error "Unknown worker mode: ~A" mode)))
           (close-journal j))
         (close-cache c))))))
