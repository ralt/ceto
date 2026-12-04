;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defconstant +journal-header-size+ 80)
(defconstant +maximum-write-size+ (* 1024 1024))
(defvar *journal-writer* nil "Session authorized to append/flush an attached journal.")
(defstruct journal-record position sequence offset length)
(defstruct (journal (:constructor %make-journal))
  cache stream id budget (used +journal-header-size+) (sequence 0)
  (durable-sequence 0) (durable-end +journal-header-size+) failed session
  (mutex (sb-thread:make-mutex :name "local journal")))

(defun journal-identity (cache id)
  (let ((p (bytes 60)))
    (replace p (cache-volume cache)) (replace p (cache-id cache) :start1 16)
    (replace p id :start1 32) (put-number p 48 8 (cache-size cache))
    (put-number p 56 4 (cache-sector-size cache))
    (envelope 3 p)))

(defun frontier (journal)
  (let ((p (bytes 64)) (cache (journal-cache journal)))
    (replace p (cache-volume cache)) (replace p (cache-id cache) :start1 16)
    (replace p (journal-id journal) :start1 32)
    (put-number p 48 8 (journal-sequence journal))
    (put-number p 56 8 (journal-used journal))
    (envelope 5 p)))

(defun read-exact (s count)
  (let ((out (bytes count)))
    (unless (= count (read-sequence out s))
      (fail 'corrupt-state "Truncated committed journal"))
    out))

(defun scan-journal (journal &optional function)
  "Stream and validate committed records with at most one frame live at a time.
FUNCTION, if supplied, receives logical offset, payload and immutable record reference."
  (let ((s (journal-stream journal)) (end (journal-durable-end journal))
        (sequence 0))
    (file-position s +journal-header-size+)
    (loop while (< (file-position s) end) do
      (let* ((position (file-position s))
             (header (read-exact s 16))
             (length (get-number header 12 4)))
        ;; Bound allocations before trusting the length or reading a payload.
        (unless (and (<= 20 length (+ 20 +maximum-write-size+))
                     (<= (+ position length 20) end))
          (fail 'corrupt-state "Invalid committed journal frame length"))
        (let* ((frame (concatenate 'octets header (read-exact s (+ length 4))))
               (p (decode-envelope frame 4 (+ +maximum-write-size+ 40)))
               (seq (get-number p 0 8)) (offset (get-number p 8 8))
               (count (get-number p 16 4)))
          (unless (and (= seq (1+ sequence)) (plusp count)
                       (= count (- (length p) 20))
                       (<= (+ offset count) (cache-size (journal-cache journal))))
            (fail 'corrupt-state "Invalid committed journal sequence/range"))
          (setf sequence seq)
          (when function
            (funcall function offset (subseq p 20)
                     (make-journal-record :position position :sequence seq :offset offset :length count))))))
    (unless (and (= (file-position s) end) (= sequence (journal-durable-sequence journal)))
      (fail 'corrupt-state "Journal does not reach its durable frontier"))
    sequence))

(defun read-journal-record (journal record)
  "Read and checksum a single referenced record, including accepted/unflushed data."
  (sb-thread:with-mutex ((journal-mutex journal))
    (require-healthy-journal journal)
    (let ((s (journal-stream journal)))
      (unwind-protect
           (handler-case
               (progn
                 (unless (and (journal-record-p record)
                              (<= +journal-header-size+ (journal-record-position record))
                              (<= 1 (journal-record-length record) +maximum-write-size+)
                              (<= (+ (journal-record-position record) 40 (journal-record-length record))
                                  (journal-used journal)))
                   (fail 'corrupt-state "Invalid journal reference"))
                 (finish-output s) ; make accepted buffered appends readable, without fsync
                 (file-position s (journal-record-position record))
                 (let* ((header (read-exact s 16)) (length (get-number header 12 4)))
                   (unless (= length (+ 20 (journal-record-length record)))
                     (fail 'corrupt-state "Referenced journal length changed"))
                   (let ((p (decode-envelope
                             (concatenate 'octets header (read-exact s (+ length 4)))
                             4 (+ +maximum-write-size+ 40))))
                     (unless (and (= (get-number p 0 8) (journal-record-sequence record))
                                  (= (get-number p 8 8) (journal-record-offset record))
                                  (= (get-number p 16 4) (journal-record-length record)))
                       (fail 'corrupt-state "Referenced journal identity changed"))
                     (subseq p 20))))
             (error (e) (setf (journal-failed journal) t) (error e)))
        (file-position s (journal-used journal))))))

(defun open-journal (cache &key create (budget (* 64 1024 1024)))
  "Open a serialized append journal. CREATE is explicit and never repairs files.
Budget includes header/framing; frontier files require separate filesystem headroom.
This is a persistence component, not yet an attached writable volume."
  (require-open-cache cache)
  (when (cache-journal cache) (fail 'ownership-conflict "Journal already open"))
  (unless (typep budget `(integer ,+journal-header-size+ 18446744073709551615))
    (error "Invalid journal budget"))
  (let* ((directory (cache-directory cache))
         (path (merge-pathnames "journal" directory))
         (frontier-path (merge-pathnames "frontier" directory))
         (j (%make-journal :cache cache :budget budget)))
    (handler-case
        (progn
          (when create
            (when (or (probe-file path) (probe-file frontier-path))
              (fail 'corrupt-state "Refusing to overwrite journal state"))
            (setf (journal-id j) (new-id))
            (write-durable-file path (journal-identity cache (journal-id j)))
            (write-durable-file frontier-path (frontier j))
            (sync-directory directory))
          (setf (journal-stream j)
                (open path :direction :io :if-exists :overwrite
                           :if-does-not-exist :error :element-type '(unsigned-byte 8)))
          (let* ((s (journal-stream j))
                 (header (decode-envelope (read-exact s +journal-header-size+) 3))
                 (f (decode-envelope (read-small-file frontier-path) 5)))
            (unless (and (= (length header) 60) (= (length f) 64)
                         (equalp (subseq header 0 16) (cache-volume cache))
                         (equalp (subseq header 16 32) (cache-id cache))
                         (= (get-number header 48 8) (cache-size cache))
                         (= (get-number header 56 4) (cache-sector-size cache))
                         (equalp (subseq header 0 48) (subseq f 0 48)))
              (fail 'corrupt-state "Journal/frontier identity mismatch"))
            (setf (journal-id j) (subseq header 32 48)
                  (journal-sequence j) (get-number f 48 8)
                  (journal-durable-sequence j) (journal-sequence j)
                  (journal-used j) (get-number f 56 8)
                  (journal-durable-end j) (journal-used j))
            (unless (<= +journal-header-size+ (journal-used j) (file-length s) budget)
              (fail 'corrupt-state "Journal/frontier length exceeds file or budget"))
            (scan-journal j)
            ;; Bytes beyond a validated frontier were never promised durable.
            (sb-posix:ftruncate s (journal-used j))
            (file-position s (journal-used j)))
          (setf (cache-journal cache) j)
          j)
      (error (e)
        (when (journal-stream j) (close (journal-stream j) :abort t))
        (error e)))))

(defun require-healthy-journal (j)
  (require-open-cache (journal-cache j))
  (unless (and (eq (cache-journal (journal-cache j)) j)
               (journal-stream j) (not (journal-failed j)))
    (fail 'storage-error "Journal is closed or failed; reopen for recovery")))

(defun require-journal-writer (j)
  (when (and (journal-session j) (not (eq *journal-writer* (journal-session j))))
    (fail 'ownership-conflict "Use the attached session to write or flush its journal")))

(defun append-write (j offset data)
  (sb-thread:with-mutex ((journal-mutex j))
    (require-healthy-journal j)
    (require-journal-writer j)
    (unless (and (typep data 'octets) (<= 1 (length data) +maximum-write-size+)
                 (typep offset '(integer 0 18446744073709551615))
                 (<= (+ offset (length data)) (cache-size (journal-cache j))))
      (error "Invalid write range or payload"))
    (let ((cost (+ 40 (length data))))
      (when (> (+ (journal-used j) cost) (journal-budget j))
        (fail 'capacity-exhausted "Journal budget exhausted; admission must wait for reclamation"))
      (let ((p (bytes (+ 20 (length data))))
            (record (make-journal-record :position (journal-used j) :sequence (1+ (journal-sequence j))
                                         :offset offset :length (length data))))
        (put-number p 0 8 (1+ (journal-sequence j)))
        (put-number p 8 8 offset) (put-number p 16 4 (length data))
        (replace p data :start1 20)
        (handler-case
            (progn
              (write-sequence (envelope 4 p) (journal-stream j))
              (incf (journal-used j) cost)
              (incf (journal-sequence j))
              (values (journal-sequence j) record))
          (error (e) (setf (journal-failed j) t) (error e)))))))

(defun flush-journal (j)
  (sb-thread:with-mutex ((journal-mutex j))
    (require-healthy-journal j)
    (require-journal-writer j)
    (handler-case
        (progn
          (finish-output (journal-stream j))
          (sb-posix:fsync (journal-stream j))
          (boundary :journal-synced)
          (replace-durable-file (merge-pathnames "frontier" (cache-directory (journal-cache j)))
                                (frontier j))
          (setf (journal-durable-sequence j) (journal-sequence j)
                (journal-durable-end j) (journal-used j))
          (journal-durable-sequence j))
      (error (e) (setf (journal-failed j) t) (error e)))))

(defun replay-journal (j function)
  "Call FUNCTION with offset and octets for each locally durable write, in order.
Runs under the journal mutex; FUNCTION must not call back into this journal."
  (sb-thread:with-mutex ((journal-mutex j))
    (require-healthy-journal j)
    (unwind-protect
         (handler-case
             (progn
               (scan-journal j) ; validate the whole prefix before any callback
               (scan-journal j (lambda (offset data record)
                                 (declare (ignore record)) (funcall function offset data))))
           (error (e) (setf (journal-failed j) t) (error e)))
      (file-position (journal-stream j) (journal-used j)))))

(defun close-journal (j)
  "Close without promising a flush. The remote dirty marker is unchanged."
  (sb-thread:with-mutex ((journal-mutex j))
    (when (journal-stream j)
      (close (journal-stream j) :abort t)
      (setf (journal-stream j) nil))
    (when (eq (cache-journal (journal-cache j)) j)
      (setf (cache-journal (journal-cache j)) nil))))
