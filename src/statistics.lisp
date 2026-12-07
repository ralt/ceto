;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

;; Fixed cardinality: no keys, payloads, per-request records or volume-size indexes.
(defparameter +statistic-operations+ '(:read :write :flush :get :range :put))
(defstruct operation-statistic
  (calls 0) (succeeded 0) (failed 0) (rejected 0) (conflicts 0) (ambiguous 0)
  (dispatched 0) (input-bytes 0) (output-bytes 0) (active 0) (peak 0)
  (ticks 0) (maximum-ticks 0))
(defstruct (statistics (:constructor make-statistics ()))
  (started (get-internal-real-time))
  (operations (mapcar (lambda (name) (cons name (make-operation-statistic))) +statistic-operations+))
  (mutex (sb-thread:make-mutex :name "statistics")))

(defun statistic-row (statistics operation)
  (or (cdr (assoc operation (statistics-operations statistics)))
      (error "Unknown statistics operation")))

(defun note-dispatch (statistics operation)
  "One SDK invocation after credentials and admission; not proof of billability."
  (sb-thread:with-mutex ((statistics-mutex statistics))
    (incf (operation-statistic-dispatched (statistic-row statistics operation)))))

(defun call-with-statistics (statistics operation function &optional (input-bytes 0))
  (let ((started (get-internal-real-time)) (outcome :aborted) (output-bytes 0))
    (sb-thread:with-mutex ((statistics-mutex statistics))
      (let ((row (statistic-row statistics operation)))
        (incf (operation-statistic-calls row))
        (incf (operation-statistic-active row))
        (setf (operation-statistic-peak row)
              (max (operation-statistic-peak row) (operation-statistic-active row)))))
    (unwind-protect
         ;; Observe errors without unwinding their frames before the debugger or
         ;; an outer handler sees them. A resumed operation can still succeed.
         (handler-bind
             ((error (lambda (condition)
                       (setf outcome (typecase condition
                                       (capacity-exhausted :rejected) (ownership-conflict :conflict)
                                       (ambiguous-object-write :ambiguous) (t :error))))))
           (multiple-value-prog1
               (multiple-value-call
                   (lambda (&rest values)
                     (when (typep (first values) 'octets)
                       (setf output-bytes (length (first values))))
                     (values-list values))
                 (funcall function))
             (setf outcome :success)))
      (let ((ticks (- (get-internal-real-time) started)))
        (sb-thread:with-mutex ((statistics-mutex statistics))
          (let ((row (statistic-row statistics operation)))
            (decf (operation-statistic-active row))
            (incf (operation-statistic-ticks row) ticks)
            (setf (operation-statistic-maximum-ticks row)
                  (max ticks (operation-statistic-maximum-ticks row)))
            (if (eq outcome :success)
                (progn (incf (operation-statistic-succeeded row))
                       (incf (operation-statistic-input-bytes row) input-bytes)
                       (incf (operation-statistic-output-bytes row) output-bytes))
                (progn
                  (incf (operation-statistic-failed row))
                  (case outcome
                    (:rejected (incf (operation-statistic-rejected row)))
                    (:conflict (incf (operation-statistic-conflicts row)))
                    (:ambiguous (incf (operation-statistic-ambiguous row))))))))))))

(defun statistics-snapshot (statistics)
  "Fresh counters since this object was created. Latencies include local waiting.
Bytes count successful API payloads, excluding failed/partial bodies and headers."
  (sb-thread:with-mutex ((statistics-mutex statistics))
    (list :elapsed-seconds (/ (- (get-internal-real-time) (statistics-started statistics))
                             internal-time-units-per-second)
          :operations
          (loop for (name . row) in (statistics-operations statistics)
                collect
                (cons name
                      (list :calls (operation-statistic-calls row)
                            :succeeded (operation-statistic-succeeded row)
                            :failed (operation-statistic-failed row)
                            :rejected (operation-statistic-rejected row)
                            :conflicts (operation-statistic-conflicts row)
                            :ambiguous (operation-statistic-ambiguous row)
                            :dispatched (operation-statistic-dispatched row)
                            :input-bytes (operation-statistic-input-bytes row)
                            :output-bytes (operation-statistic-output-bytes row)
                            :active (operation-statistic-active row) :peak (operation-statistic-peak row)
                            :total-seconds (/ (operation-statistic-ticks row) internal-time-units-per-second)
                            :maximum-seconds (/ (operation-statistic-maximum-ticks row) internal-time-units-per-second)))))))
