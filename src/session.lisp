;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defstruct (volume-session (:constructor %make-volume-session))
  journal owner overlay read-slots (active t) (mutex (sb-thread:make-mutex :name "volume session")))

(defun local-node-id ()
  "Unique Linux host identity. Cloned hosts must have distinct machine IDs."
  (with-open-file (s #p"/etc/machine-id")
    (let ((line (read-line s)))
      (unless (and (= (length line) 32) (every (lambda (c) (digit-char-p c 16)) line))
        (fail 'ownership-conflict "Missing or invalid Linux machine identity"))
      (let ((id (ironclad:hex-string-to-byte-array line)))
        (when (every #'zerop id) (fail 'ownership-conflict "Empty Linux machine identity"))
        id))))

(defvar *node-id-source* #'local-node-id "Test seam; runtime uses /etc/machine-id.")

(defun owner-record (journal owner)
  (let* ((cache (journal-cache journal))
         (node (funcall *node-id-source*))
         (path (sb-ext:string-to-octets (namestring (cache-directory cache)) :external-format :utf-8))
         (p (bytes (+ 84 (length path)))))
    (unless (and (= (length node) 16) (<= (length path) 2048))
      (fail 'ownership-conflict "Invalid host identity or cache path too long"))
    (replace p (cache-volume cache)) (replace p (cache-id cache) :start1 16)
    (replace p (journal-id journal) :start1 32) (replace p owner :start1 48)
    (replace p node :start1 64) (put-number p 80 4 (length path))
    (replace p path :start1 84)
    (envelope 6 p)))

(defun read-owner-record (journal path)
  (let* ((p (decode-envelope (read-small-file path) 6))
         (owner (when (>= (length p) 84) (subseq p 48 64))))
    ;; Re-encoding validates all immutable fields, including host and canonical path.
    (unless (and owner (equalp (envelope 6 p) (owner-record journal owner)))
      (fail 'ownership-conflict "Owner record does not match host, cache path or journal"))
    owner))

(defun read-session-head (store cache)
  (multiple-value-bind (data version) (object-read store (volume-key (cache-volume cache)))
    (unless (and data version) (fail 'corrupt-state "Remote volume head is missing"))
    (let ((p (decode-envelope data 2)))
      (unless (and (= (length p) 61)
                   (equalp (subseq p 0 16) (cache-volume cache))
                   (= (get-number p 16 8) (cache-size cache))
                   (= (get-number p 57 4) (cache-sector-size cache))
                   (member (aref p 24) '(0 1))
                   (or (= (aref p 24) 1) (every #'zerop (subseq p 25 57))))
        (fail 'corrupt-state "Invalid remote volume head or geometry"))
      (values p version))))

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
      (multiple-value-bind (head version) (read-session-head store cache)
        (let* ((dirty (= (aref head 24) 1))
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
             (unless (and (equalp (subseq head 25 41) (cache-id cache))
                          (equalp (subseq head 41 57) owner))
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
          (let ((session (%make-volume-session :journal journal :owner owner
                                               :overlay (recover-overlay journal index-entry-limit)
                                               :read-slots (sb-thread:make-semaphore :count read-concurrency))))
            (setf (journal-session journal) session)
            session))))))

(defun require-active-session (session)
  (unless (and (volume-session-active session)
               (eq (journal-session (volume-session-journal session)) session))
    (fail 'ownership-conflict "Volume session is closed"))
  (require-healthy-journal (volume-session-journal session))
  (unless (= (overlay-sequence (volume-session-overlay session))
             (journal-sequence (volume-session-journal session)))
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

(defun session-write (session offset data)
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

(defun session-read (session offset length)
  "Return a private aligned read, linearized when its overlay view is captured.
Backing I/O happens outside the session mutex. An in-flight read may complete
after session close, but always uses its captured immutable backing generation."
  (let ((slots (volume-session-read-slots session)))
    (unless (sb-thread:try-semaphore slots)
      (fail 'capacity-exhausted "Concurrent read-buffer budget exhausted"))
    (unwind-protect
         (multiple-value-bind (groups holes backing sector)
             (sb-thread:with-mutex ((volume-session-mutex session))
               (require-active-session session)
               (validate-session-range session offset length)
               (let ((overlay (volume-session-overlay session)))
                 (handler-case
                     (multiple-value-bind (groups holes) (snapshot-overlay-read overlay offset length)
                       (values groups holes (overlay-backing overlay) (overlay-sector-size overlay)))
                   (corrupt-state (e)
                     (setf (journal-failed (volume-session-journal session)) t)
                     (error e)))))
           (complete-overlay-read (volume-session-journal session) backing offset length sector groups holes))
      (sb-thread:signal-semaphore slots))))

(defun session-flush (session)
  (sb-thread:with-mutex ((volume-session-mutex session))
    (require-active-session session)
    (let ((*journal-writer* session))
      (flush-journal (volume-session-journal session)))))

(defun close-volume-session (session)
  "Close the journal without clearing its dirty marker or implicitly flushing."
  (sb-thread:with-mutex ((volume-session-mutex session))
    (setf (volume-session-active session) nil)
    (close-journal (volume-session-journal session))))
