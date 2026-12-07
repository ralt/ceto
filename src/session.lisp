;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defstruct (volume-session (:constructor %make-volume-session))
  journal owner overlay read-slots store chunks uploader
  (io-mutex (sb-thread:make-mutex :name "chunk publication and read snapshots"))
  (gate-mutex (sb-thread:make-mutex :name "chunk transfer gate"))
  (gate-changed (sb-thread:make-waitqueue :name "chunk read/transfer gate"))
  (remote-readers 0) (waiting-remote-readers 0) (transfers 0) (capacity-servers nil) (reclaim-waiting nil)
  (statistics (make-statistics)) (active t)
  (mutex (sb-thread:make-mutex :name "volume session")))

(defun local-node-id ()
  "Unique Linux host identity. Cloned hosts must have distinct machine IDs."
  (with-open-file (s #p"/etc/machine-id")
    (let ((line (read-line s)))
      (unless (and (= (length line) 32) (every (lambda (c) (digit-char-p c 16)) line))
        (fail 'ownership-conflict "Missing or invalid Linux machine identity"))
      (let ((id (ic:hex-string-to-byte-array line)))
        (when (every #'zerop id) (fail 'ownership-conflict "Empty Linux machine identity"))
        id))))

(defvar *node-id-source* #'local-node-id "Test seam; runtime uses /etc/machine-id.")

(defun owner-record (journal owner)
  (let* ((cache (journal-cache journal))
         (node (funcall *node-id-source*))
         (path (sb-ext:string-to-octets (namestring (cache-directory cache)) :external-format :utf-8)))
    (unless (and (= (length node) 16) (<= (length path) 2048))
      (fail 'ownership-conflict "Invalid host identity or cache path too long"))
    (encode-record 6 (make-owner-layout :volume (cache-volume cache) :cache (cache-id cache)
                                         :generation (journal-id journal) :owner owner :node node
                                         :length (length path) :path path))))

(defun read-owner-record (journal path)
  (let* ((data (read-small-file path)) (p (decode-record data 6 'owner-layout))
         (owner (owner-layout-owner p)))
    ;; Re-encoding validates all immutable fields, including host and canonical path.
    (unless (equalp data (owner-record journal owner))
      (fail 'ownership-conflict "Owner record does not match host, cache path or journal"))
    owner))

(defun open-volume-session (store journal &key (index-entry-limit 65536) (read-concurrency 4))
  "Claim a clean head or resume its exact same-host/cache/journal owner.
Caller holds the cache lock through JOURNAL. Never transfers ownership, expires
a lease or clears a dirty marker. Only local private filesystems are supported.
An ambiguous remote update returns an error; reopen/retry reconciles the owner."
  (unless (and (typep index-entry-limit '(integer 1 *)) (typep read-concurrency '(integer 1 64)))
    (error "Invalid independent index/read budgets"))
  (sb-thread:with-mutex ((journal-mutex journal))
    (require-healthy-journal journal)
    (when (journal-session journal) (fail 'ownership-conflict "Journal session already claimed"))
    (unless (= (journal-sequence journal) (journal-durable-sequence journal))
      (fail 'ownership-conflict "Cannot attach a journal with unflushed component writes"))
    (let* ((cache (journal-cache journal))
           (path (merge-pathnames "owner" (cache-directory cache))))
      (multiple-value-bind (head version) (read-volume-head store cache)
        (let* ((dirty (= (head-layout-dirty head) 1))
               (owner (if (probe-file path)
                          (read-owner-record journal path)
                          (progn
                            (when (or dirty (plusp (journal-sequence journal)))
                              (fail 'ownership-conflict "Required owner record is missing"))
                            (let ((id (new-id)))
                              (write-durable-file path (owner-record journal id))
                              (boundary :owner-file-synced)
                              id)))))
          (cond
            (dirty
             (unless (and (equalp (head-layout-cache head) (cache-id cache))
                          (equalp (head-layout-owner head) owner))
               (fail 'ownership-conflict "Remote dirty owner does not match local state")))
            (t
             (unless (zerop (journal-sequence journal))
               (fail 'ownership-conflict "Clean head with a nonempty local journal"))
             ;; Also sync an existing provisional record left by an interrupted claim.
             (with-open-file (s path :element-type '(unsigned-byte 8)) (sb-posix:fsync s))
             (sync-directory (cache-directory cache))
             (boundary :owner-directory-synced)
             (object-replace store (volume-key (cache-volume cache)) version
                             (volume-head (cache-volume cache) (cache-size cache)
                                          (cache-sector-size cache) (cache-id cache) owner))
             (boundary :dirty-marker-published)))
          (let ((session (%make-volume-session :journal journal :owner owner :store store
                                               :overlay (recover-overlay journal index-entry-limit)
                                               :read-slots (sb-thread:make-semaphore :count read-concurrency))))
            (attach-chunk-backing session)
            (setf (journal-session journal) session)
            session))))))

(defun require-active-session (session)
  (unless (and (volume-session-active session)
               (eq (journal-session (volume-session-journal session)) session))
    (fail 'ownership-conflict "Volume session is closed"))
  (require-healthy-journal (volume-session-journal session))
  (unless (and (= (overlay-sequence (volume-session-overlay session))
                  (journal-sequence (volume-session-journal session)))
               (= (overlay-durable-sequence (volume-session-overlay session))
                  (journal-durable-sequence (volume-session-journal session))))
    (setf (journal-failed (volume-session-journal session)) t)
    (fail 'corrupt-state "Session overlay no longer matches journal")))

(defun validate-session-range (session offset length)
  (let* ((cache (journal-cache (volume-session-journal session)))
         (sector (cache-sector-size cache)))
    (unless (and (typep offset '(integer 0 *))
                 (typep length `(integer 1 ,+maximum-write-size+))
                 (zerop (mod offset sector)) (zerop (mod length sector))
                 (<= (+ offset length) (cache-size cache)))
      (fail 'storage-error "Invalid volume range, logical-sector alignment or request length"))))

(defun %session-write (session offset data)
  (sb-thread:with-mutex ((volume-session-mutex session))
    (require-active-session session)
    (unless (typep data 'octets) (fail 'storage-error "Volume write requires octets"))
    (validate-session-range session offset (length data))
    (let* ((journal (volume-session-journal session))
           (overlay (volume-session-overlay session))
           ;; Keep the journal and overlay independent of caller-owned buffers.
           (payload (copy-seq data))
           (pieces (prepare-overlay-write overlay offset (length payload)))
           (*journal-writer* session))
      (multiple-value-bind (sequence record) (append-write journal offset payload)
        (handler-case
            (progn
              (boundary :write-appended)
              (apply-overlay-write overlay pieces sequence record)
              (boundary :overlay-published)
              sequence)
          (error (e)
            ;; Never acknowledge an append without its complete visible index.
            (setf (journal-failed journal) t)
            (error e)))))))

(defun %session-read (session offset length)
  "Capture coherent local and backing bytes. Local reads need no provider."
  (let ((slots (volume-session-read-slots session)))
    (unless (sb-thread:try-semaphore slots)
      (fail 'capacity-exhausted "Concurrent read-buffer budget exhausted"))
    (unwind-protect
         (sb-thread:with-mutex ((volume-session-io-mutex session))
           (labels ((capture ()
                      (sb-thread:with-mutex ((volume-session-mutex session))
                        (require-active-session session)
                        (validate-session-range session offset length)
                        (let ((overlay (volume-session-overlay session)))
                          (handler-case
                              (multiple-value-bind (groups holes) (snapshot-overlay-read overlay offset length)
                                (values groups holes (overlay-backing overlay) (overlay-sector-size overlay)))
                            (corrupt-state (e) (setf (journal-failed (volume-session-journal session)) t) (error e))))))
                    (read-view ()
                      (multiple-value-bind (groups holes backing sector) (capture)
                        (complete-overlay-read (volume-session-journal session) backing offset length sector groups holes))))
             (multiple-value-bind (groups holes backing sector) (capture)
               (if (and holes (chunk-backing-p backing))
                   ;; Re-capture after waiting: publication may have advanced.
                   (call-with-chunk-remote-read session #'read-view)
                   (complete-overlay-read (volume-session-journal session) backing offset length sector groups holes)))))
      (sb-thread:signal-semaphore slots)
      (let ((uploader (sb-thread:with-mutex ((volume-session-mutex session))
                        (when (volume-session-reclaim-waiting session)
                          (setf (volume-session-reclaim-waiting session) nil)
                          (volume-session-uploader session)))))
        (when uploader (notify-uploader uploader))))))

(defun %session-flush (session)
  (sb-thread:with-mutex ((volume-session-mutex session))
    (require-active-session session)
    (let* ((*journal-writer* session) (j (volume-session-journal session)) (before (journal-durable-sequence j)))
      (handler-case
          (prog1 (flush-journal j)
            (mark-overlay-durable (volume-session-overlay session) (journal-durable-sequence j))
            (when (and (> (journal-durable-sequence j) before) (volume-session-uploader session))
              (notify-uploader (volume-session-uploader session))))
        (error (e) (setf (journal-failed j) t) (error e))))))

(defun close-volume-session (session)
  "Close the journal without clearing its dirty marker or implicitly flushing."
  (let ((uploader (sb-thread:with-mutex ((volume-session-mutex session))
                    (setf (volume-session-active session) nil)
                    (volume-session-uploader session))))
    (when uploader (stop-uploader uploader))
    (sb-thread:with-mutex ((volume-session-io-mutex session))
      (close-journal (volume-session-journal session)))))

(defun set-session-limits (session &key journal-budget index-entry-limit)
  "Change independent capacity limits under the session and journal locks.
Never shrink below occupied space. Notify admission workers separately after
changing policy; increasing disk capacity never increases the RAM index limit."
  (sb-thread:with-mutex ((volume-session-mutex session))
    (require-active-session session)
    (let ((journal (volume-session-journal session)) (overlay (volume-session-overlay session)))
      (sb-thread:with-mutex ((journal-mutex journal))
        (when (and journal-budget
                   (not (typep journal-budget `(integer ,(journal-occupied journal) 18446744073709551615))))
          (fail 'capacity-exhausted "Journal limit is below occupied space or invalid"))
        (when (and index-entry-limit
                   (not (and (integerp index-entry-limit)
                             (>= index-entry-limit (max 1 (hash-table-count (overlay-sectors overlay)))))))
          (fail 'capacity-exhausted "Index limit is below occupied space or invalid"))
        (when journal-budget (setf (journal-budget journal) journal-budget))
        (when index-entry-limit (setf (overlay-entry-limit overlay) index-entry-limit)))))
  session)

(defun session-write (session offset data)
  "Append a private, aligned write. Persistence requires SESSION-FLUSH."
  (call-with-statistics (volume-session-statistics session) :write
                        (lambda () (%session-write session offset data))
                        (if (typep data 'octets) (length data) 0)))

(defun session-read (session offset length)
  "Return private bytes from a coherent overlay snapshot; backing I/O is outside the lock."
  (call-with-statistics (volume-session-statistics session) :read
                        (lambda () (%session-read session offset length))))

(defun session-flush (session)
  "Persist accepted writes locally. No remote upload is implied."
  (call-with-statistics (volume-session-statistics session) :flush
                        (lambda () (%session-flush session))))

(defun session-state (session)
  "Inspect capacity and local durability without reading payloads or remote state."
  (sb-thread:with-mutex ((volume-session-mutex session))
    (let ((journal (volume-session-journal session)) (overlay (volume-session-overlay session)))
      (sb-thread:with-mutex ((journal-mutex journal))
        (list :active (volume-session-active session) :failed (journal-failed journal)
              :journal-used (journal-occupied journal)
              :journal-end (journal-used journal) :reclaimed-sequence (journal-base-sequence journal) :journal-budget (journal-budget journal)
              :unflushed-bytes (- (journal-used journal) (journal-durable-end journal))
              :sequence (journal-sequence journal) :durable-sequence (journal-durable-sequence journal)
              :index-entries (hash-table-count (overlay-sectors overlay))
              :index-entry-limit (overlay-entry-limit overlay)
              :statistics (statistics-snapshot (volume-session-statistics session)))))))
