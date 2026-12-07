;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defconstant +journal-header-size+ 80)
(defconstant +maximum-write-size+ (* 1024 1024))
(defvar *journal-writer* nil "Session authorized to append/flush an attached journal.")
(defstruct journal-record position sequence offset length)
(defstruct (journal (:constructor %make-journal))
  cache stream id budget (used +journal-header-size+) (sequence 0)
  (durable-sequence 0) (durable-end +journal-header-size+)
  (base-sequence 0) (base-end +journal-header-size+) failed session uploader
  (mutex (sb-thread:make-mutex :name "local journal")))

(defun journal-identity (cache id)
  (encode-record 3 (make-journal-layout :volume (cache-volume cache) :cache (cache-id cache)
                                        :generation id :size (cache-size cache) :sector (cache-sector-size cache))))

(defun frontier (journal)
  (let ((cache (journal-cache journal)))
    (encode-record 5 (make-frontier-layout :volume (cache-volume cache) :cache (cache-id cache)
                                           :generation (journal-id journal) :sequence (journal-sequence journal)
                                           :end (journal-used journal)))))

(defun read-exact (s count)
  (let ((out (bytes count)))
    (unless (= count (read-sequence out s))
      (fail 'corrupt-state "Truncated committed journal"))
    out))

(defun scan-journal (journal &optional function)
  "Stream and validate committed records with at most one frame live at a time.
FUNCTION, if supplied, receives logical offset, payload and immutable record reference."
  (let ((s (journal-stream journal)) (end (journal-durable-end journal))
        (sequence (journal-base-sequence journal)))
    (file-position s (journal-base-end journal))
    (loop while (< (file-position s) end) do
      (let* ((position (file-position s))
             (header (read-exact s 16))
             (length (envelope-header-payload-size (decode-layout 'envelope-header header))))
        ;; Bound allocations before trusting the length or reading a payload.
        (unless (and (<= 20 length (+ 20 +maximum-write-size+))
                     (<= (+ position length 20) end))
          (fail 'corrupt-state "Invalid committed journal frame length"))
        (let* ((frame (concatenate 'octets header (read-exact s (+ length 4))))
               (p (decode-record frame 4 'write-layout (+ +maximum-write-size+ 40)))
               (seq (write-layout-sequence p)) (offset (write-layout-offset p))
               (count (write-layout-length p)))
          (unless (and (= seq (1+ sequence)) (plusp count)
                       (= count (length (write-layout-data p)))
                       (<= (+ offset count) (cache-size (journal-cache journal))))
            (fail 'corrupt-state "Invalid committed journal sequence/range"))
          (setf sequence seq)
          (when function
            (funcall function offset (write-layout-data p)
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
                 (let* ((header (read-exact s 16))
                        (length (envelope-header-payload-size (decode-layout 'envelope-header header))))
                   (unless (= length (+ 20 (journal-record-length record)))
                     (fail 'corrupt-state "Referenced journal length changed"))
                   (let ((p (decode-record
                             (concatenate 'octets header (read-exact s (+ length 4)))
                             4 'write-layout (+ +maximum-write-size+ 40))))
                     (unless (and (= (write-layout-sequence p) (journal-record-sequence record))
                                  (= (write-layout-offset p) (journal-record-offset record))
                                  (= (write-layout-length p) (journal-record-length record)))
                       (fail 'corrupt-state "Referenced journal identity changed"))
                     (write-layout-data p))))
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
                 (header (decode-record (read-exact s +journal-header-size+) 3 'journal-layout))
                 (f (decode-record (read-small-file frontier-path) 5 'frontier-layout)))
            (unless (and (equalp (journal-layout-volume header) (cache-volume cache))
                         (equalp (journal-layout-cache header) (cache-id cache))
                         (= (journal-layout-size header) (cache-size cache))
                         (= (journal-layout-sector header) (cache-sector-size cache))
                         (equalp (journal-layout-volume header) (frontier-layout-volume f))
                         (equalp (journal-layout-cache header) (frontier-layout-cache f))
                         (equalp (journal-layout-generation header) (frontier-layout-generation f)))
              (fail 'corrupt-state "Journal/frontier identity mismatch"))
            (setf (journal-id j) (journal-layout-generation header)
                  (journal-sequence j) (frontier-layout-sequence f)
                  (journal-durable-sequence j) (journal-sequence j)
                  (journal-used j) (frontier-layout-end f)
                  (journal-durable-end j) (journal-used j))
            (let ((reclaimed (merge-pathnames "reclaimed" directory)))
              (when (probe-file reclaimed)
                (let ((r (decode-record (read-small-file reclaimed) 10 'frontier-layout)))
                  (unless (and (equalp (frontier-layout-volume r) (cache-volume cache))
                               (equalp (frontier-layout-cache r) (cache-id cache))
                               (equalp (frontier-layout-generation r) (journal-id j))
                               (<= 0 (frontier-layout-sequence r) (journal-durable-sequence j))
                               (<= +journal-header-size+ (frontier-layout-end r) (journal-durable-end j))
                               (probe-file (merge-pathnames "chunks" directory)))
                    (fail 'corrupt-state "Invalid reclaimed frontier or missing chunk catalog"))
                  (setf (journal-base-sequence j) (frontier-layout-sequence r)
                        (journal-base-end j) (frontier-layout-end r)))))
            (unless (and (<= +journal-header-size+ (journal-used j) (file-length s))
                         (<= (journal-occupied j) budget))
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

(defun journal-occupied (j)
  "Live journal bytes; the reclaimed sparse prefix is excluded."
  (+ +journal-header-size+ (- (journal-used j) (journal-base-end j))))

(defun require-journal-writer (j)
  (when (and (plusp (journal-base-sequence j)) (not (journal-session j)))
    (fail 'ownership-conflict "Attach the chunk-backed session before writing a reclaimed journal"))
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
      (when (> (+ (journal-occupied j) cost) (journal-budget j))
        (fail 'capacity-exhausted "Journal budget exhausted; admission must wait for reclamation"))
      (when (= (journal-sequence j) #xffffffffffffffff)
        (fail 'storage-error "Journal sequence exhausted"))
      (let ((record (make-journal-record :position (journal-used j) :sequence (1+ (journal-sequence j))
                                         :offset offset :length (length data))))
        (handler-case
            (progn
              (write-sequence (encode-record 4 (make-write-layout :sequence (1+ (journal-sequence j))
                                                                  :offset offset :length (length data) :data data))
                              (journal-stream j))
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
    (when (journal-uploader j) (fail 'ownership-conflict "Stop chunk upload before closing its journal"))
    (when (journal-stream j)
      (close (journal-stream j) :abort t)
      (setf (journal-stream j) nil))
    (when (eq (cache-journal (journal-cache j)) j)
      (setf (cache-journal (journal-cache j)) nil))))
