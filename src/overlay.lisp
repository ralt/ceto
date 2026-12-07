;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defgeneric backing-read (backing offset length)
  (:documentation "Read an immutable backing generation. Return exact OCTETS :DATA
or NIL :HOLE only for a range known to be unallocated. Missing/corrupt data and
transport failures must signal. Internal until remote generation binding exists."))

(defstruct empty-backing)
(defmethod backing-read ((backing empty-backing) offset length)
  (declare (ignore backing offset length)) (values nil :hole))

(defstruct overlay-reference record displacement durable published)

(defun durable-overlay-reference (reference)
  "Latest locally durable, unpublished version; payload remains in the journal."
  (unless (and (overlay-reference-p reference) (journal-record-p (overlay-reference-record reference)))
    (fail 'corrupt-state "Invalid upload reference"))
  (unless (overlay-reference-published reference)
    (let ((durable (overlay-reference-durable reference)))
      (cond ((eq durable :current) reference)
            ((null durable) nil)
            ((and (overlay-reference-p durable) (journal-record-p (overlay-reference-record durable)))
             (unless (overlay-reference-published durable) durable))
            (t (fail 'corrupt-state "Invalid durable upload reference"))))))

(defun mark-overlay-durable (overlay sequence)
  (maphash (lambda (sector reference)
             (declare (ignore sector))
             (unless (overlay-reference-p reference) (fail 'corrupt-state "Invalid durable overlay entry"))
             (when (> (journal-record-sequence (overlay-reference-record reference)) (overlay-durable-sequence overlay))
               (setf (overlay-reference-durable reference) :current)))
           (overlay-sectors overlay))
  (setf (overlay-durable-sequence overlay) sequence))
(defstruct (overlay (:constructor make-overlay (sector-size entry-limit)))
  sector-size entry-limit (sectors (make-hash-table :test 'eql)) (sequence 0) (durable-sequence 0)
  (backing (make-empty-backing)))

(defun prepare-overlay-write (overlay offset length &optional record)
  (let* ((sector (overlay-sector-size overlay)) (table (overlay-sectors overlay))
         (needed 0))
    (unless (and (zerop (mod offset sector)) (zerop (mod length sector)))
      (fail 'corrupt-state "Unaligned record in a volume journal"))
    (loop for start from 0 below length by sector do
      (unless (nth-value 1 (gethash (/ (+ offset start) sector) table)) (incf needed)))
    (when (> (+ (hash-table-count table) needed) (overlay-entry-limit overlay))
      (fail 'capacity-exhausted "Overlay index budget exhausted"))
    (loop for start from 0 below length by sector
          collect (cons (/ (+ offset start) sector)
                        (make-overlay-reference :record record :displacement start
                                                :durable (let ((old (gethash (/ (+ offset start) sector) table)))
                                                           (when old (durable-overlay-reference old))))))))

(defun apply-overlay-write (overlay pieces sequence &optional record)
  (unless (= sequence (1+ (overlay-sequence overlay)))
    (fail 'corrupt-state "Overlay sequence disagrees with journal"))
  (dolist (piece pieces)
    (when record (setf (overlay-reference-record (cdr piece)) record))
    (setf (gethash (car piece) (overlay-sectors overlay)) (cdr piece)))
  (setf (overlay-sequence overlay) sequence))

(defun recover-overlay (journal entry-limit)
  "Caller holds journal lock. Stream payloads; retain only bounded metadata."
  (let ((overlay (make-overlay (cache-sector-size (journal-cache journal)) entry-limit)))
    (setf (overlay-sequence overlay) (journal-base-sequence journal))
    (handler-case
        (progn
          (scan-journal journal
                        (lambda (offset data record)
                          (apply-overlay-write overlay
                                               (prepare-overlay-write overlay offset (length data) record)
                                               (journal-record-sequence record))))
          (unless (= (overlay-sequence overlay) (journal-sequence journal))
            (fail 'corrupt-state "Recovered overlay frontier disagrees with journal"))
          (mark-overlay-durable overlay (journal-durable-sequence journal))
          overlay)
      (error (e) (setf (journal-failed journal) t) (error e)))))

(defun snapshot-overlay-read (overlay offset length)
  "Capture bounded metadata only; group sectors by record to verify each once."
  (let ((groups (make-hash-table :test 'eq)) (sector (overlay-sector-size overlay))
        (gap nil) (holes nil))
    (loop for start from 0 below length by sector do
      (multiple-value-bind (ref present) (gethash (/ (+ offset start) sector) (overlay-sectors overlay))
        (cond
          (present
           (unless (and (overlay-reference-p ref) (journal-record-p (overlay-reference-record ref))
                        (typep (overlay-reference-displacement ref) '(integer 0 *))
                        (<= (+ (overlay-reference-displacement ref) sector)
                            (journal-record-length (overlay-reference-record ref)))
                        (= (+ offset start) (+ (journal-record-offset (overlay-reference-record ref))
                                              (overlay-reference-displacement ref))))
             (fail 'corrupt-state "Invalid cached sector reference"))
           (when gap (push (cons gap (- start gap)) holes) (setf gap nil))
           (push (cons start (overlay-reference-displacement ref))
                 (gethash (overlay-reference-record ref) groups)))
          ((null gap) (setf gap start)))))
    (when gap (push (cons gap (- length gap)) holes))
    (values groups (nreverse holes))))

(defun complete-overlay-read (journal backing offset length sector groups holes &optional (output (bytes length)))
  "Keep one journal frame live at a time; no session lock is held during I/O."
  (unless (and (typep output 'octets) (= (length output) length)) (fail 'corrupt-state "Invalid read/merge buffer"))
  (let ()
    (maphash (lambda (record pieces)
               (let ((data (read-journal-record journal record)))
                 (dolist (piece pieces)
                   (replace output data :start1 (car piece) :end1 (+ (car piece) sector)
                                        :start2 (cdr piece) :end2 (+ (cdr piece) sector)))))
             groups)
    (dolist (hole holes)
      (let ((start (car hole)) (count (cdr hole)))
        (multiple-value-bind (data status) (backing-read backing (+ offset start) count)
          (case status
            (:hole (when data (fail 'corrupt-state "Backing hole unexpectedly carries data")))
            (:data
             (unless (and (typep data 'octets) (= (length data) count))
               (fail 'corrupt-state "Missing or short backing read"))
             (replace output data :start1 start))
            (otherwise (fail 'corrupt-state "Backing read did not return data or an explicit hole"))))))
    output))
