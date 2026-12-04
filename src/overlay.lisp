;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defgeneric backing-read (backing offset length)
  (:documentation "Read an immutable backing generation. Return OCTETS :DATA of
exactly LENGTH bytes, or NIL :HOLE only for a range known to be unallocated.
Missing data, corruption and transport errors must signal, never become holes.
This interface is internal until remote generation binding is implemented."))

(defstruct empty-backing)
(defmethod backing-read ((backing empty-backing) offset length)
  (declare (ignore backing offset length))
  (values nil :hole))

(defstruct (overlay (:constructor make-overlay (sector-size)))
  sector-size (sectors (make-hash-table :test 'eql)) (sequence 0)
  ;; Current head format has no published data: its entire base is unallocated.
  (backing (make-empty-backing)))

(defun prepare-overlay-write (overlay offset data)
  (let ((sector (overlay-sector-size overlay)))
    (unless (and (zerop (mod offset sector)) (zerop (mod (length data) sector)))
      (fail 'corrupt-state "Unaligned record in a volume journal"))
    (loop for start from 0 below (length data) by sector
          collect (cons (/ (+ offset start) sector) (subseq data start (+ start sector))))))

(defun apply-overlay-write (overlay pieces sequence)
  (unless (= sequence (1+ (overlay-sequence overlay)))
    (fail 'corrupt-state "Overlay sequence disagrees with journal"))
  (dolist (piece pieces)
    (setf (gethash (car piece) (overlay-sectors overlay)) (cdr piece)))
  (setf (overlay-sequence overlay) sequence))

(defun recover-overlay (journal)
  "Called with the journal lock held, before admitting any session writes."
  (let ((overlay (make-overlay (cache-sector-size (journal-cache journal)))))
    (handler-case
        (progn
          ;; Validate the whole committed prefix before exposing any recovered view.
          (dolist (op (scan-journal journal))
            (apply-overlay-write overlay (prepare-overlay-write overlay (car op) (cdr op))
                                 (1+ (overlay-sequence overlay))))
          (unless (= (overlay-sequence overlay) (journal-sequence journal))
            (fail 'corrupt-state "Recovered overlay frontier disagrees with journal"))
          overlay)
      (error (e) (setf (journal-failed journal) t) (error e)))))

(defun snapshot-overlay-read (overlay offset length)
  "Return a private output buffer and contiguous holes, relative to OFFSET.
Caller serializes with overlay updates; no I/O happens while taking the view."
  (let ((output (bytes length)) (sector (overlay-sector-size overlay))
        (gap nil) (holes nil))
    (loop for start from 0 below length by sector do
      (multiple-value-bind (data present) (gethash (/ (+ offset start) sector) (overlay-sectors overlay))
        (cond
          (present
           (unless (and (typep data 'octets) (= (length data) sector))
             (fail 'corrupt-state "Invalid cached sector payload"))
           (when gap (push (cons gap (- start gap)) holes) (setf gap nil))
           (replace output data :start1 start))
          ((null gap) (setf gap start)))))
    (when gap (push (cons gap (- length gap)) holes))
    (values output (nreverse holes))))

(defun complete-overlay-read (backing offset output holes)
  "Fill only gaps in an already captured view; caller holds no session lock."
  (dolist (hole holes)
    (let ((start (car hole)) (length (cdr hole)))
      (multiple-value-bind (data status) (backing-read backing (+ offset start) length)
        (case status
          (:hole
           (when data (fail 'corrupt-state "Backing hole unexpectedly carries data")))
          (:data
           (unless (and (typep data 'octets) (= (length data) length))
             (fail 'corrupt-state "Missing or short backing read"))
           (replace output data :start1 start))
          (otherwise (fail 'corrupt-state "Backing read did not return data or an explicit hole"))))))
  output)
