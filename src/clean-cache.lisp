;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defstruct clean-entry offset sequence digest slot size (frequency 1) (touch 0) protected trusted)
(defstruct (clean-cache (:constructor %make-clean-cache))
  backing byte-budget entry-limit aging-interval slots
  (entries (make-hash-table :test 'eql)) (used 0) (clock 0) (since-aging 0)
  (read-bytes 0) (hits 0) (misses 0) (evictions 0) (invalidations 0) (corruptions 0) (bypasses 0)
  (mutex (sb-thread:make-mutex :name "clean SSD cache")))

(defun clean-slot-path (cache slot)
  (chunk-path (clean-cache-backing cache) (format nil "clean-slot-~D" slot)))
(defun clean-config-record (backing byte-budget entry-limit aging-interval)
  (let* ((session (chunk-backing-session backing)) (journal (volume-session-journal session)) (disk (journal-cache journal)))
    (encode-record 16 (make-clean-config-layout
                      :volume (cache-volume disk) :cache (cache-id disk) :generation (journal-id journal)
                      :owner (volume-session-owner session) :chunk-size (chunk-backing-size backing)
                      :byte-budget byte-budget :entry-limit entry-limit :aging-interval aging-interval))))

(defun validate-clean-limits (byte-budget entry-limit aging-interval)
  (unless (and (typep byte-budget '(integer 0 18446744073709551615))
               (typep entry-limit '(integer 1 65536)) (typep aging-interval '(integer 1 4294967295)))
    (error "Invalid independent clean-cache disk/index/aging budgets")))

(defun clean-touch (cache entry &optional hit)
  (let ((promoted (and hit (not (clean-entry-protected entry)))))
    (incf (clean-cache-clock cache))
    (setf (clean-entry-touch entry) (clean-cache-clock cache))
    (when hit
      (setf (clean-entry-frequency entry) (min 255 (1+ (clean-entry-frequency entry)))
            (clean-entry-protected entry) t))
    (when (>= (incf (clean-cache-since-aging cache)) (clean-cache-aging-interval cache))
      (maphash (lambda (offset item) (declare (ignore offset))
                 (setf (clean-entry-frequency item) (ash (clean-entry-frequency item) -1)))
               (clean-cache-entries cache))
      (setf (clean-cache-since-aging cache) 0))
    (when promoted (clean-balance-protected cache))))

(defun clean-least-frequent (cache &optional tier)
  (let (victim)
    (maphash (lambda (offset entry)
               (declare (ignore offset))
               (when (and (or (null tier) (eq (not (null (clean-entry-protected entry))) (eq tier :protected)))
                          (or (null victim) (< (clean-entry-frequency entry) (clean-entry-frequency victim))
                              (and (= (clean-entry-frequency entry) (clean-entry-frequency victim))
                                   (< (clean-entry-touch entry) (clean-entry-touch victim)))))
                 (setf victim entry)))
             (clean-cache-entries cache))
    victim))

(defun clean-balance-protected (cache)
  (let ((count 0) (size 0))
    (maphash (lambda (offset entry) (declare (ignore offset))
               (when (clean-entry-protected entry) (incf count) (incf size (clean-entry-size entry))))
             (clean-cache-entries cache))
    (loop while (or (> count (floor (* 3 (clean-cache-entry-limit cache)) 4))
                    (> size (floor (* 3 (clean-cache-byte-budget cache)) 4))) do
      (let ((entry (clean-least-frequent cache :protected)))
        (unless entry (return))
        (setf (clean-entry-protected entry) nil)
        (decf count) (decf size (clean-entry-size entry))))))

(defun clean-remove (cache entry &optional eviction)
  ;; The file is a disposable copy. Keep a failed unlink visible to the caller;
  ;; never claim its disk space was freed before the filesystem accepts deletion.
  (let ((path (clean-slot-path cache (clean-entry-slot entry))))
    (when (probe-file path) (delete-file path)))
  (remhash (clean-entry-offset entry) (clean-cache-entries cache))
  (setf (aref (clean-cache-slots cache) (clean-entry-slot entry)) nil)
  (decf (clean-cache-used cache) (clean-entry-size entry))
  (when eviction (incf (clean-cache-evictions cache))))

(defun clean-make-room (cache size &optional replacing)
  (when (> size (clean-cache-byte-budget cache)) (return-from clean-make-room nil))
  (loop while (or (> (+ (clean-cache-used cache) size (- (if replacing (clean-entry-size replacing) 0)))
                     (clean-cache-byte-budget cache))
                  (and (not replacing) (>= (hash-table-count (clean-cache-entries cache)) (clean-cache-entry-limit cache)))) do
    (let ((victim (or (clean-least-frequent cache :probation) (clean-least-frequent cache :protected))))
      (unless victim (return-from clean-make-room nil))
      (when (eq replacing victim)
        ;; Updated chunks retain their popularity if possible. It is still safe
        ;; to discard their old, remotely durable version to make room.
        (setf replacing nil))
      (clean-remove cache victim t)))
  t)

(defun clean-cache-get (backing entry &key (start 0) length)
  "Return a clean range and T, or NIL NIL. Caller pins publication.
Retained copies verify once per process before range reads. Whole-chunk callers
(upload merges) always verify. Live range reads delegate application payload
integrity to the consumer, primarily BlueStore."
  (let ((cache (chunk-backing-clean-cache backing)))
    (unless cache (return-from clean-cache-get (values nil nil)))
    (sb-thread:with-mutex ((clean-cache-mutex cache))
      (let ((item (gethash (chunk-entry-layout-offset entry) (clean-cache-entries cache))))
        (when (and item (or (/= (clean-entry-sequence item) (chunk-entry-layout-sequence entry))
                           (not (equalp (clean-entry-digest item) (chunk-entry-layout-digest entry)))))
          (clean-remove cache item) (incf (clean-cache-invalidations cache)) (setf item nil))
        (when item
          (handler-case
              (with-open-file (stream (clean-slot-path cache (clean-entry-slot item)) :element-type '(unsigned-byte 8))
                (unless (= (file-length stream) (clean-entry-size item)) (fail 'corrupt-state "Clean slot length changed"))
                (let* ((saved (read-bounded-record stream 15 73 'chunk-entry-layout))
                       (prefix-end (file-position stream))
                       (payload-size (min (chunk-backing-size backing)
                                          (- (cache-size (journal-cache (volume-session-journal
                                                                         (chunk-backing-session backing))))
                                             (chunk-entry-layout-offset entry)))))
                  (unless (and (= (chunk-entry-layout-offset saved) (chunk-entry-layout-offset entry))
                               (= (chunk-entry-layout-sequence saved) (chunk-entry-layout-sequence entry))
                               (equalp (chunk-entry-layout-digest saved) (chunk-entry-layout-digest entry))
                               (null (entry-token saved)))
                    (fail 'corrupt-state "Clean slot identity changed"))
                  (unless (and (<= 0 start payload-size)
                               (or (null length) (<= 0 length (- payload-size start))))
                    (fail 'corrupt-state "Invalid clean-cache range"))
                  (let ((data
                          (if (and length (clean-entry-trusted item))
                              (progn
                                ;; Kind-14's final field is payload, followed by CRC32.
                                ;; No format change or whole-payload allocation on hits.
                                (unless (file-position stream (+ (- (file-length stream) payload-size 4) start))
                                  (fail 'corrupt-state "Invalid clean payload position"))
                                (incf (clean-cache-read-bytes cache) (+ prefix-end length))
                                (read-exact stream length))
                              (let* ((body (read-exact stream (- (file-length stream) prefix-end)))
                                     (payload (decode-chunk-body backing body entry)))
                                (incf (clean-cache-read-bytes cache) (+ prefix-end (length body)))
                                (setf (clean-entry-trusted item) t)
                                (if length (subseq payload start (+ start length)) payload)))))
                    (incf (clean-cache-hits cache)) (clean-touch cache item t)
                    (return-from clean-cache-get (values data t)))))
            ((or file-error corrupt-state sb-posix:syscall-error) ()
              (incf (clean-cache-corruptions cache))
              (clean-remove cache item))))
        (incf (clean-cache-misses cache))
        (values nil nil)))))

(defun clean-cache-put (backing entry body)
  "Cache already verified/confirmed bytes. Failure cannot fail a durable upload."
  (let ((cache (chunk-backing-clean-cache backing)))
    (unless cache (return-from clean-cache-put nil))
    (sb-thread:with-mutex ((clean-cache-mutex cache))
      (handler-case
          (let* ((offset (chunk-entry-layout-offset entry))
                 (old (gethash offset (clean-cache-entries cache)))
                 (saved (make-chunk-entry-layout :offset offset :sequence (chunk-entry-layout-sequence entry)
                                                :digest (chunk-entry-layout-digest entry)))
                 (prefix (encode-record 15 saved)) (size (+ (length prefix) (length body))))
            (unless (clean-make-room cache size old)
              (incf (clean-cache-bypasses cache)) (return-from clean-cache-put nil))
            ;; Eviction may have removed OLD; resolve it again before accounting.
            (setf old (gethash offset (clean-cache-entries cache)))
            (let* ((slot (if old (clean-entry-slot old) (position nil (clean-cache-slots cache))))
                   (path (clean-slot-path cache slot)) (temporary (chunk-path backing "clean-next"))
                   (item (make-clean-entry :offset offset :sequence (chunk-entry-layout-sequence entry)
                                           :digest (copy-seq (chunk-entry-layout-digest entry)) :slot slot :size size
                                           :trusted t :frequency (if old (clean-entry-frequency old) 1)
                                           :protected (when old (clean-entry-protected old)))))
              (with-open-file (stream temporary :direction :output :if-exists :supersede :element-type '(unsigned-byte 8))
                (write-sequence prefix stream) (write-sequence body stream)
                ;; Clean copies need no fsync. Reopened entries start untrusted;
                ;; their first access verifies the whole body before range reads.
                ;; The catalog and provider remain authoritative.
                (finish-output stream))
              (sb-posix:rename (namestring temporary) (namestring path))
              (when old (decf (clean-cache-used cache) (clean-entry-size old)))
              (setf (aref (clean-cache-slots cache) slot) item (gethash offset (clean-cache-entries cache)) item)
              (incf (clean-cache-used cache) size) (clean-touch cache item)
              t))
        ((or file-error sb-posix:syscall-error) () (incf (clean-cache-bypasses cache)) nil)))))

(defun open-clean-cache (backing)
  (let ((path (chunk-path backing "clean-config")))
    (when (probe-file path)
      (let* ((raw (read-small-file path)) (config (decode-record raw 16 'clean-config-layout))
             (budget (clean-config-layout-byte-budget config)) (limit (clean-config-layout-entry-limit config))
             (aging (clean-config-layout-aging-interval config)))
        (validate-clean-limits budget limit aging)
        (unless (equalp raw (clean-config-record backing budget limit aging)) (fail 'corrupt-state "Clean cache identity mismatch"))
        (let ((cache (%make-clean-cache :backing backing :byte-budget budget :entry-limit limit :aging-interval aging
                                        :slots (make-array limit :initial-element nil))))
          (dotimes (slot limit)
            (let ((file (clean-slot-path cache slot)))
              (when (probe-file file)
                (handler-case
                    (with-open-file (stream file :element-type '(unsigned-byte 8))
                      (let* ((saved (validate-chunk-entry backing (read-bounded-record stream 15 73 'chunk-entry-layout) t))
                             (offset (chunk-entry-layout-offset saved)) (size (file-length stream))
                             (expected (+ 145 (min (chunk-backing-size backing)
                                                  (- (cache-size (journal-cache (volume-session-journal (chunk-backing-session backing)))) offset)))))
                        (unless (and (= size expected) (null (entry-token saved))
                                     (not (gethash offset (clean-cache-entries cache))))
                          (fail 'corrupt-state "Invalid or duplicate clean slot"))
                        (if (clean-make-room cache size)
                            (let ((item (make-clean-entry :offset offset :sequence (chunk-entry-layout-sequence saved)
                                                         :digest (chunk-entry-layout-digest saved) :slot slot :size size)))
                              (setf (aref (clean-cache-slots cache) slot) item (gethash offset (clean-cache-entries cache)) item)
                              (incf (clean-cache-used cache) size) (clean-touch cache item))
                            (delete-file file))))
                  ((or corrupt-state file-error sb-posix:syscall-error) ()
                    (incf (clean-cache-corruptions cache))
                    (when (probe-file file) (delete-file file)))))))
          (setf (chunk-backing-clean-cache backing) cache)
          cache)))))

(defun configure-clean-cache (session &key (byte-budget (* 64 1024 1024)) (entry-limit 1024) (aging-interval 1024))
  "Enable/change independent disk and metadata budgets. Only clean copies evict."
  (validate-clean-limits byte-budget entry-limit aging-interval)
  (sb-thread:with-mutex ((volume-session-io-mutex session))
    (call-with-chunk-remote-read session
      (lambda ()
        (sb-thread:with-mutex ((volume-session-mutex session)) (require-active-session session))
        (let* ((backing (or (volume-session-chunks session) (fail 'storage-error "Initialize offset chunks before configuring the clean cache")))
               (cache (or (chunk-backing-clean-cache backing) (open-clean-cache backing)
                          (%make-clean-cache :backing backing :byte-budget byte-budget :entry-limit entry-limit
                                             :aging-interval aging-interval :slots (make-array entry-limit :initial-element nil)))))
          (sb-thread:with-mutex ((clean-cache-mutex cache))
            (when (/= entry-limit (clean-cache-entry-limit cache))
              (loop for item across (clean-cache-slots cache) when item do (clean-remove cache item t))
              (setf (clean-cache-slots cache) (make-array entry-limit :initial-element nil)))
            (setf (clean-cache-byte-budget cache) byte-budget (clean-cache-entry-limit cache) entry-limit
                  (clean-cache-aging-interval cache) aging-interval)
            (loop while (> (clean-cache-used cache) byte-budget) do
              (clean-remove cache (or (clean-least-frequent cache :probation) (clean-least-frequent cache :protected)) t))
            (clean-balance-protected cache)
            (replace-durable-file (chunk-path backing "clean-config") (clean-config-record backing byte-budget entry-limit aging-interval))
            (setf (chunk-backing-clean-cache backing) cache))
          cache))))
  session)

(defun clean-cache-state (session)
  "Bounded counters and metadata cardinality; never return payloads or histories."
  (let* ((backing (volume-session-chunks session)) (cache (when backing (chunk-backing-clean-cache backing))))
    (when cache
      (sb-thread:with-mutex ((clean-cache-mutex cache))
        (list :byte-budget (clean-cache-byte-budget cache) :bytes-used (clean-cache-used cache)
              :entry-limit (clean-cache-entry-limit cache) :entries (hash-table-count (clean-cache-entries cache))
              :aging-interval (clean-cache-aging-interval cache) :read-bytes (clean-cache-read-bytes cache)
              :hits (clean-cache-hits cache) :misses (clean-cache-misses cache)
              :evictions (clean-cache-evictions cache) :invalidations (clean-cache-invalidations cache)
              :corruptions (clean-cache-corruptions cache) :bypasses (clean-cache-bypasses cache))))))
