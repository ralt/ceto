;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defstruct catalog-item entry data position stamp cost)
(defstruct catalog-cache
  (entries (make-hash-table :test 'eql)) (entry-limit 1024) (byte-budget 1048576) (used 0) (clock 0)
  (hits 0) (misses 0) (scans 0) (evictions 0) (invalidations 0) (bypasses 0)
  (mutex (sb-thread:make-mutex :name "discardable catalog metadata")))

(defun copy-catalog-entry (entry)
  (let ((copy (copy-chunk-entry-layout entry)))
    (setf (chunk-entry-layout-token copy) (copy-seq (chunk-entry-layout-token entry))
          (chunk-entry-layout-digest copy) (copy-seq (chunk-entry-layout-digest entry)))
    copy))

(defun forget-catalog-item (cache offset)
  (let ((item (gethash offset (catalog-cache-entries cache))))
    (when item
      (decf (catalog-cache-used cache) (catalog-item-cost item))
      (remhash offset (catalog-cache-entries cache)))))

(defun clear-catalog-cache (cache)
  (clrhash (catalog-cache-entries cache))
  (setf (catalog-cache-used cache) 0 (catalog-cache-clock cache) 0))

(defun catalog-tick (cache)
  ;; Heat is disposable. Avoid an ever-growing timestamp or access history.
  (when (= (catalog-cache-clock cache) #xffffffff) (clear-catalog-cache cache))
  (incf (catalog-cache-clock cache)))

(defun evict-catalog-item (cache)
  (let ((victim nil) (oldest nil))
    (maphash (lambda (offset item)
               (when (or (null oldest) (< (catalog-item-stamp item) oldest))
                 (setf victim offset oldest (catalog-item-stamp item))))
             (catalog-cache-entries cache))
    (when victim (forget-catalog-item cache victim) (incf (catalog-cache-evictions cache)))))

(defun admit-catalog-item (cache entry position data)
  (let* ((offset (chunk-entry-layout-offset entry))
         ;; Count every retained byte vector; entry count separately caps Lisp
         ;; structures, integer keys, hash cells and bookkeeping overhead.
         (cost (+ (length data) (length (chunk-entry-layout-token entry)) (length (chunk-entry-layout-digest entry)))))
    (forget-catalog-item cache offset)
    (cond ((or (zerop (catalog-cache-entry-limit cache)) (> cost (catalog-cache-byte-budget cache)))
           (incf (catalog-cache-bypasses cache)))
          (t
           (loop while (or (>= (hash-table-count (catalog-cache-entries cache)) (catalog-cache-entry-limit cache))
                           (> (+ (catalog-cache-used cache) cost) (catalog-cache-byte-budget cache)))
                 do (evict-catalog-item cache))
           (let ((stamp (catalog-tick cache)))
             (setf (gethash offset (catalog-cache-entries cache))
                   (make-catalog-item :entry (copy-catalog-entry entry) :data (copy-seq data)
                                      :position position :stamp stamp :cost cost))
             (incf (catalog-cache-used cache) cost))))))

(defun cached-chunk-lookup (backing offset)
  (let ((cache (chunk-backing-catalog-cache backing)))
    (sb-thread:with-mutex ((catalog-cache-mutex cache))
      (let ((item (gethash offset (catalog-cache-entries cache))))
        (when item
          ;; Verify the disk header and the exact cached record. A damaged or
          ;; missing disk catalog must never be hidden by a warm RAM entry.
          (with-open-file (stream (chunk-path backing "chunks") :element-type '(unsigned-byte 8))
            (read-chunk-catalog-header backing stream)
            (when (and (<= +chunk-catalog-header-size+ (catalog-item-position item)
                           (- (file-length stream) (length (catalog-item-data item))))
                       (file-position stream (catalog-item-position item))
                       (equalp (read-exact stream (length (catalog-item-data item))) (catalog-item-data item)))
              (incf (catalog-cache-hits cache))
              (setf (catalog-item-stamp item) (catalog-tick cache))
              (return-from cached-chunk-lookup (copy-catalog-entry (catalog-item-entry item)))))
          (forget-catalog-item cache offset)
          (incf (catalog-cache-invalidations cache))))
      (incf (catalog-cache-misses cache)) (incf (catalog-cache-scans cache))
      (let (found position data)
        (scan-chunk-catalog backing nil
          (lambda (entry start bytes)
            (when (= offset (chunk-entry-layout-offset entry)) (setf found entry position start data bytes))))
        ;; Admit only after the entire scan validates. Absence is never cached.
        (when found (admit-catalog-item cache found position data))
        found))))

(defun call-with-catalog-cache-replacement (backing entry function)
  "Maintain cached positions only after the disk replacement is durable."
  (let ((cache (chunk-backing-catalog-cache backing)))
    (sb-thread:with-mutex ((catalog-cache-mutex cache))
      (let ((updates nil) (new-position nil) (new-data nil) (committed nil))
        (unwind-protect
             (prog1
                 (funcall function
                   (lambda (item position data)
                     (let ((cached (gethash (chunk-entry-layout-offset item) (catalog-cache-entries cache))))
                       (cond ((and entry (= (chunk-entry-layout-offset item) (chunk-entry-layout-offset entry)))
                              (setf new-position position new-data data))
                             (cached
                              ;; At most entry-limit pairs. No catalog-sized map
                              ;; or second copy of cached byte vectors is built.
                              (push (list cached position (equalp data (catalog-item-data cached))) updates))))))
               (dolist (update updates)
                 (destructuring-bind (item position unchanged) update
                   (if unchanged (setf (catalog-item-position item) position)
                       (progn (forget-catalog-item cache (chunk-entry-layout-offset (catalog-item-entry item)))
                              (incf (catalog-cache-invalidations cache))))))
               (when entry
                 (unless new-position (fail 'corrupt-state "Replacement omitted its catalog entry"))
                 (admit-catalog-item cache entry new-position new-data))
               (setf committed t))
          ;; Includes a failure after rename/fsync: disk reconciliation, never
          ;; stale in-memory positions, decides the next operation.
          (unless committed (clear-catalog-cache cache)))))))

(defun configure-catalog-cache (session &key (byte-budget 1048576) (entry-limit 1024))
  "Live, process-local tuning; no persistence or durability depends on this cache."
  (unless (and (typep byte-budget '(integer 0 16777216)) (typep entry-limit '(integer 0 65536)))
    (error "Invalid catalog cache limits"))
  (let ((backing (volume-session-chunks session)))
    (unless backing (error "Enable chunk backing before configuring its metadata cache"))
    (let ((cache (chunk-backing-catalog-cache backing)))
      (sb-thread:with-mutex ((catalog-cache-mutex cache))
        (setf (catalog-cache-byte-budget cache) byte-budget (catalog-cache-entry-limit cache) entry-limit)
        (loop while (or (> (catalog-cache-used cache) byte-budget)
                        (> (hash-table-count (catalog-cache-entries cache)) entry-limit))
              do (evict-catalog-item cache)))))
  (catalog-cache-state session))

(defun catalog-cache-state (session)
  (let ((backing (volume-session-chunks session)))
    (when backing
      (let ((cache (chunk-backing-catalog-cache backing)))
        (sb-thread:with-mutex ((catalog-cache-mutex cache))
          (list :byte-budget (catalog-cache-byte-budget cache) :bytes-used (catalog-cache-used cache)
                :entry-limit (catalog-cache-entry-limit cache) :entries (hash-table-count (catalog-cache-entries cache))
                :hits (catalog-cache-hits cache) :misses (catalog-cache-misses cache) :catalog-scans (catalog-cache-scans cache)
                :evictions (catalog-cache-evictions cache) :invalidations (catalog-cache-invalidations cache)
                :bypasses (catalog-cache-bypasses cache)))))))
