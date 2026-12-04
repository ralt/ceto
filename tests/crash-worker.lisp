;;; SPDX-License-Identifier: GPL-3.0-only
(load "tests/load.lisp")
(in-package #:ceto)

(defun stop-at-boundary ()
  (write-line "READY") (finish-output)
  ;; The Python parent sends SIGKILL; no unwinding or close handlers run.
  (loop (sleep 1)))

(destructuring-bind (mode path point) (uiop:command-line-arguments)
  (let* ((dir (pathname path)) (volume (make-array 16 :element-type '(unsigned-byte 8)
                                                  :initial-element 1)))
    (cond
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
