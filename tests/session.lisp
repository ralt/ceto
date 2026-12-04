;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto/tests)
(in-suite persistence)

(defclass ambiguous-store ()
  ((backend :initform (make-memory-store) :reader backend)
   (fail-mode :initform nil :accessor fail-mode)))

(defmethod object-read ((store ambiguous-store) key)
  (when (eq (fail-mode store) :offline) (error "Object store offline"))
  (object-read (backend store) key))

(defmethod object-replace ((store ambiguous-store) key version data)
  (when (member (fail-mode store) '(:before :offline)) (error "Network failure before commit"))
  (prog1 (object-replace (backend store) key version data)
    (when (eq (fail-mode store) :after) (error "Reply lost after commit"))))

(test (dirty-session-restart :fixture retained-fixtures)
  (let* ((dir (fixture "session")) (v (new-id)) (store (make-memory-store))
         (c (create-cache dir v 8192)) (j (open-journal c :create t))
         (session nil) (data (bytes 4096)))
    (create-volume store v 8192)
    (setf (aref data 0) 17)
    (unwind-protect
         (progn
           (setf session (ceto:open-volume-session store j))
           (signals ownership-conflict (ceto:open-volume-session store j))
           (signals storage-error (ceto:session-write session 1 data))
           (signals storage-error (ceto:session-write session 0 (bytes 1)))
           (is (= 1 (ceto:session-write session 0 data)))
           (is (= 1 (ceto:session-flush session)))
           (ceto:close-volume-session session)
           (signals ownership-conflict (ceto:session-flush session))
           (close-cache c)
           (setf c (open-cache dir v 8192) j (open-journal c))
           (setf session (ceto:open-volume-session store j))
           (let ((model (bytes 8192)))
             (replay-journal j (lambda (offset payload) (replace model payload :start1 offset)))
             (is (equalp (subseq model 0 4096) data)))
           (is (= 2 (ceto:session-write session 4096 data)))
           (is (= 2 (ceto:session-flush session))))
      (when session (ceto:close-volume-session session))
      (close-journal j) (close-cache c))))

(test (dirty-session-state-loss :fixture retained-fixtures)
  (dolist (kind '(:owner-lost :owner-corrupt :journal-replaced :host-changed :cache-copied
                  :remote-owner-changed))
    (let* ((dir (fixture (string-downcase kind))) (v (new-id)) (store (make-memory-store))
           (c (create-cache dir v 8192)) (j (open-journal c :create t)))
      (create-volume store v 8192)
      (ceto:close-volume-session (ceto:open-volume-session store j))
      (unwind-protect
           (progn
             (ecase kind
               (:owner-lost (delete-file (merge-pathnames "owner" dir)))
               (:owner-corrupt (damage (merge-pathnames "owner" dir) 50))
               (:journal-replaced
                (delete-file (merge-pathnames "journal" dir))
                (delete-file (merge-pathnames "frontier" dir)))
               (:host-changed nil)
               (:remote-owner-changed
                (multiple-value-bind (head version) (object-read store (ceto::volume-key v))
                  (declare (ignore head))
                  (object-replace store (ceto::volume-key v) version
                                  (ceto::volume-head v 8192 4096 (cache-id c) (new-id)))))
               (:cache-copied
                (close-cache c)
                (let ((copy (fixture "copied-session-cache")))
                  (dolist (name '("identity" "journal" "frontier" "owner"))
                    (uiop:copy-file (merge-pathnames name dir) (merge-pathnames name copy)))
                  (setf dir copy c (open-cache copy v 8192)))))
             (setf j (open-journal c :create (eq kind :journal-replaced)))
             (if (eq kind :host-changed)
                 (let ((ceto::*node-id-source* (lambda () (bytes 16))))
                   (signals ownership-conflict (ceto:open-volume-session store j)))
                 (signals storage-error (ceto:open-volume-session store j))))
        (close-journal j) (close-cache c)))))

(test (claim-interruption-reconciliation :fixture retained-fixtures)
  (dolist (point '(:owner-file-synced :owner-directory-synced :dirty-marker-published
                  :network-before :network-after))
    (let* ((dir (fixture (string-downcase point))) (v (new-id))
           (store (make-instance 'ambiguous-store)) (c (create-cache dir v 8192))
           (j (open-journal c :create t)) (session nil))
      (create-volume store v 8192)
      (unwind-protect
           (progn
             (setf (fail-mode store) (case point (:network-before :before) (:network-after :after)))
             (let ((*persistence-hook* (lambda (p) (when (eq p point) (error "Claim interrupted")))))
               (signals error (ceto:open-volume-session store j)))
             (is (null (ceto::journal-session j)))
             (close-journal j) (close-cache c)
             (setf (fail-mode store) nil c (open-cache dir v 8192) j (open-journal c))
             (setf session (ceto:open-volume-session store j))
             ;; Once claimed, local writes and flushes must not need the remote store.
             (setf (fail-mode store) :offline)
             (is (= 1 (ceto:session-write session 0 (bytes 4096))))
             (is (= 1 (ceto:session-flush session))))
        (when session (ceto:close-volume-session session))
        (close-journal j) (close-cache c)))))

(test (competing-cache-claim :fixture retained-fixtures)
  (let* ((v (new-id)) (store (make-memory-store))
         (a (create-cache (fixture "claim-a") v 8192))
         (b (create-cache (fixture "claim-b") v 8192))
         (ja (open-journal a :create t)) (jb (open-journal b :create t)) (session nil))
    (create-volume store v 8192)
    (unwind-protect
         (progn
           (setf session (ceto:open-volume-session store ja))
           (signals ownership-conflict (ceto:open-volume-session store jb))
           (is (= 1 (ceto:session-write session 0 (bytes 4096))))
           (is (= 1 (ceto:session-flush session))))
      (when session (ceto:close-volume-session session))
      (close-journal ja) (close-journal jb) (close-cache a) (close-cache b))))
