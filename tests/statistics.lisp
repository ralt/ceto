;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto/tests)
(in-suite persistence)

(defun statistic-operation (snapshot operation)
  (cdr (assoc operation (getf snapshot :operations))))

(test statistics-concurrency-and-failure
  (let* ((stats (ceto::make-statistics))
         (threads (loop repeat 8 collect
                        (sb-thread:make-thread
                         (lambda ()
                           (dotimes (i 100)
                             (ceto::call-with-statistics stats :get (lambda () (bytes 8)))))))))
    (mapc #'sb-thread:join-thread threads)
    (dolist (kind '(capacity-exhausted ownership-conflict ceto:ambiguous-object-write))
      (signals storage-error
        (ceto::call-with-statistics stats :get (lambda () (ceto::fail kind "injected")))))
    (is (eq :escaped (catch 'escape
                       (ceto::call-with-statistics stats :get (lambda () (throw 'escape :escaped))))))
    (multiple-value-bind (first second)
        (ceto::call-with-statistics stats :put (lambda () (values :version :metadata)) 12)
      (is (eq first :version)) (is (eq second :metadata)))
    (let* ((snapshot (ceto:statistics-snapshot stats)) (row (statistic-operation snapshot :get)))
      (is (= 804 (getf row :calls)))
      (is (= 800 (getf row :succeeded)))
      (is (= 4 (getf row :failed)))
      (is (= 1 (getf row :rejected))) (is (= 1 (getf row :conflicts)))
      (is (= 1 (getf row :ambiguous)))
      (is (= 6400 (getf row :output-bytes)))
      (is (zerop (getf row :active)))
      (is (<= 1 (getf row :peak) 8))
      (is (<= 0 (getf row :maximum-seconds) (getf row :total-seconds)))
      (is (= 12 (getf (statistic-operation snapshot :put) :input-bytes)))
      ;; Caller mutations do not corrupt the live counters or operation names.
      (setf (getf row :calls) -1 (caar (getf snapshot :operations)) :made-up)
      (is (= 804 (getf (statistic-operation (ceto:statistics-snapshot stats) :get) :calls)))
      (is (= 6 (length (getf (ceto:statistics-snapshot stats) :operations)))))))

(test statistics-preserve-live-error-context
  (let ((stats (ceto::make-statistics)) (unwound nil) (observed-before-unwind nil))
    (handler-case
        (handler-bind ((error (lambda (condition)
                               (declare (ignore condition))
                               (setf observed-before-unwind (not unwound)))))
          (ceto::call-with-statistics stats :read
            (lambda () (unwind-protect (error "injected live fault") (setf unwound t)))))
      (error () nil))
    (is (eq t observed-before-unwind))
    (is (eq t unwound))
    (is (= 1 (getf (statistic-operation (ceto:statistics-snapshot stats) :read) :failed)))))

(test cost-estimate-explicit-unknowns-and-units
  (let* ((store (cloud:make-s3-store :bucket "ceto-cost-test" :credential-source (lambda () nil)))
         (stats (cloud::statistics store)))
    ;; Known SDK attempts, including failed attempts, are distinct from admission.
    (dotimes (i 10) (ceto::note-dispatch stats :get))
    (dotimes (i 5) (ceto::note-dispatch stats :range))
    (dotimes (i 2) (ceto::note-dispatch stats :put))
    (let ((unknown (cloud:estimate-cost store)))
      (is (null (getf unknown :total))) (is (null (getf unknown :complete-p)))
      (is (zerop (getf unknown :known-subtotal)))
      (is (= 15 (getf unknown :get-attempts))))
    (let ((cost (cloud:estimate-cost store :get-per-1000 1 :put-per-1000 5
                    :storage-per-gb-month 2 :storage-byte-hours (* 1000000000 730)
                    :egress-per-gb 3 :egress-bytes 2000000000)))
      (is (getf cost :complete-p))
      (is (= 3/200 (getf cost :get-cost)))
      (is (= 1/100 (getf cost :put-cost)))
      (is (= 2 (getf cost :storage-cost)))
      (is (= 6 (getf cost :egress-cost)))
      (is (= 321/40 (getf cost :total))))
    (signals storage-error (cloud:estimate-cost store :get-per-1000 -1))
    (signals storage-error (cloud:estimate-cost store :gb-bytes 0))
    (let ((zero (cloud:estimate-cost store :get-per-1000 0 :put-per-1000 0
                                   :storage-per-gb-month 0 :storage-byte-hours 0
                                   :egress-per-gb 0 :egress-bytes 0)))
      (is (getf zero :complete-p)) (is (zerop (getf zero :total))))))

(test (session-operational-snapshot :fixture retained-fixtures)
  (let* ((volume (new-id)) (store (make-memory-store))
         (cache (create-cache (fixture "statistics") volume 8192))
         (journal (open-journal cache :create t :budget 5000)) (session nil))
    (unwind-protect
         (progn
           (create-volume store volume 8192)
           (setf session (ceto:open-volume-session store journal))
           (ceto:session-write session 0 (bytes 4096))
           (signals capacity-exhausted (ceto:session-write session 4096 (bytes 4096)))
           (ceto:session-read session 0 4096)
           (let ((state (ceto:session-state session)))
             (is (= 4136 (getf state :unflushed-bytes)))
             (is (= 1 (getf state :index-entries)))
             (is (= 1 (getf (statistic-operation (getf state :statistics) :write) :rejected)))
             (is (= 4096 (getf (statistic-operation (getf state :statistics) :read) :output-bytes))))
           (ceto:session-flush session)
           (let ((state (ceto:session-state session)))
             (is (zerop (getf state :unflushed-bytes)))
             (is (= 1 (getf state :durable-sequence)))
             (is (= 4096 (getf (statistic-operation (getf state :statistics) :write) :input-bytes)))))
      (when session (ceto:close-volume-session session))
      (close-journal journal) (close-cache cache))))
