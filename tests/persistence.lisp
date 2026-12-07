;;; SPDX-License-Identifier: GPL-3.0-only
(defpackage #:ceto/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:bin #:lisp-binary) (#:ic #:ironclad) (#:fs #:flexi-streams)
                    (#:http #:drakma) (#:cloud #:ceto/s3))
  (:import-from #:ceto
   #:new-id #:bytes #:octets #:crc32 #:envelope #:decode-envelope
   #:read-small-file #:replace-durable-file #:*persistence-hook*
   #:create-cache #:open-cache #:close-cache #:cache-size #:cache-id #:cache-sector-size
   #:make-memory-store #:create-volume #:mark-dirty #:object-read #:object-replace
   #:open-journal #:append-write #:flush-journal #:replay-journal #:close-journal
   #:journal-used #:journal-stream #:journal-durable-sequence #:+journal-header-size+
   #:storage-error #:corrupt-state #:ownership-conflict #:capacity-exhausted)
  (:export #:run-tests))
(in-package #:ceto/tests)

(def-suite persistence :description "Identity, ownership and journal recovery")
(in-suite persistence)

(defvar *fixtures* nil)

(defun make-fixture-directory ()
  (let ((path (merge-pathnames
               (format nil "artifacts/persistence/~{~2,'0x~}/" (coerce (new-id) 'list))
               (asdf:system-source-directory :ceto))))
    (ensure-directories-exist path)
    (format t "Fixtures retained: ~A~%" path)
    path))

(def-fixture retained-fixtures ()
  (let ((*fixtures* (or *fixtures* (make-fixture-directory))))
    (&body)))

(defun fixture (name)
  (let ((p (merge-pathnames (format nil "~A/" name) *fixtures*)))
    (ensure-directories-exist p) p))

(defun damage (path offset)
  (with-open-file (s path :direction :io :if-exists :overwrite :element-type '(unsigned-byte 8))
    (file-position s offset)
    (let ((b (read-byte s))) (file-position s offset) (write-byte (logxor b 1) s))))

(defun recover-image (cache)
  (let ((j (open-journal cache)) (model (bytes (cache-size cache))))
    (unwind-protect
         (progn (replay-journal j (lambda (offset data) (replace model data :start1 offset))) model)
      (close-journal j))))

(test (format-contract :fixture retained-fixtures)
  (is (= (crc32 (map 'octets #'char-code "123456789")) #xcbf43926))
  (let ((e (envelope 99 (bytes 8))))
    (is (equalp (decode-envelope e 99) (bytes 8)))
    (signals corrupt-state (decode-envelope e 98))
    (setf (aref e 4) 2)
    (setf (ic:ub32ref/le e (- (length e) 4)) (crc32 e 0 (- (length e) 4)))
    (signals corrupt-state (decode-envelope e 99)))
  (loop for n below 20 do (signals corrupt-state (decode-envelope (bytes n) 1))))

(test (disk-format-compatibility :fixture retained-fixtures)
  ;; Frozen files produced before adopting Ironclad, copied before any mutation.
  (let* ((dir (fixture "format-v1"))
         (source (asdf:system-relative-pathname :ceto "tests/fixtures/v1/")))
    (dolist (name '("identity" "journal" "frontier"))
      (uiop:copy-file (merge-pathnames name source) (merge-pathnames name dir)))
    (let* ((identity (decode-envelope (read-small-file (merge-pathnames "identity" dir)) 1))
           (c (open-cache dir (subseq identity 0 16) (ic:ub64ref/le identity 32)
                          :sector-size (ic:ub32ref/le identity 40))))
      (unwind-protect
           (progn
             (let ((image (recover-image c)))
               (is (equalp (subseq image 0 4) #(7 7 7 7)))
               (is (every #'zerop (subseq image 4))))
             (let ((j (open-journal c)))
               (unwind-protect
                    (progn (append-write j 4 (bytes 4)) (is (= 2 (flush-journal j))))
                 (close-journal j)))
             (is (equalp (subseq (recover-image c) 0 8) #(7 7 7 7 0 0 0 0))))
        (close-cache c)))))

(test (identity-and-marker :fixture retained-fixtures)
  (let* ((dir (fixture "identity")) (volume (new-id))
         (cache (create-cache dir volume 4096)) (store (make-memory-store)))
    (unwind-protect
         (progn
           (signals ownership-conflict (open-cache dir volume 4096))
           (create-volume store volume 4096)
           (signals ownership-conflict (create-volume store volume 4096))
           (is (= 16 (length (mark-dirty store cache))))
           (signals ownership-conflict (mark-dirty store cache))
           ;; A fresh cache for the same volume must not cold-attach a dirty head.
           (let ((replacement (create-cache (fixture "lost-cache") volume 4096)))
             (unwind-protect (signals ownership-conflict (mark-dirty store replacement))
               (close-cache replacement))))
      (close-cache cache))
    (signals corrupt-state (open-cache dir (new-id) 4096))
    (signals corrupt-state (open-cache dir volume 8192))
    (signals corrupt-state (open-cache dir volume 4096 :sector-size 512))
    (let ((reopened (open-cache dir volume 4096)))
      (is (equalp (cache-id cache) (cache-id reopened)))
      (close-cache reopened))
    (damage (merge-pathnames "identity" dir) 30)
    (signals corrupt-state (open-cache dir volume 4096))))

(test (geometry :fixture retained-fixtures)
  (dolist (sector '(0 256 1000 131072))
    (signals error (create-volume (make-memory-store) (new-id) 4096 :sector-size sector)))
  (signals error (create-volume (make-memory-store) (new-id) 4097))
  (let* ((store (make-memory-store)) (v (new-id))
         (dir (fixture "512-byte-sectors")) (c (create-cache dir v 4096 :sector-size 512)))
    (unwind-protect
         (progn
           (is (= 512 (cache-sector-size c)))
           (create-volume store v 4096) ; Same byte capacity, incompatible sector geometry.
           (signals corrupt-state (mark-dirty store c)))
      (close-cache c))
    (setf c (open-cache dir v 4096 :sector-size 512))
    (is (= 512 (cache-sector-size c)))
    (let ((j (open-journal c :create t)))
      (append-write j 512 (bytes 512)) (flush-journal j) (close-journal j))
    (is (equalp (bytes 4096) (recover-image c)))
    (close-cache c)))

(test (conditional-publication :fixture retained-fixtures)
  (let* ((store (make-memory-store)) (v (object-replace store "head" nil (bytes 1))))
    (object-replace store "head" v (bytes 2))
    (signals ownership-conflict (object-replace store "head" v (bytes 3)))
    (multiple-value-bind (data version) (object-read store "head")
      (declare (ignore version))
      (setf (aref data 0) 99)
      (is (zerop (aref (object-read store "head") 0)))))
  ;; Concurrent conditional creates must produce exactly one winner.
  (let* ((store (make-memory-store))
         (threads (loop repeat 16 collect
                    (sb-thread:make-thread
                     (lambda ()
                       (handler-case (progn (object-replace store "race" nil (bytes 1)) t)
                         (ownership-conflict () nil)))))))
    (is (= 1 (count t (mapcar #'sb-thread:join-thread threads))))))

(test (budget-and-frontier :fixture retained-fixtures)
  (let* ((volume (new-id)) (dir (fixture "budget")) (c (create-cache dir volume 4096))
         (j (open-journal c :create t :budget (+ +journal-header-size+ 44))))
    (unwind-protect
         (progn
           (signals ownership-conflict (open-journal c))
           (signals ownership-conflict (close-cache c))
           (append-write j 0 (make-array 4 :element-type '(unsigned-byte 8) :initial-element 7))
           (signals capacity-exhausted (append-write j 0 (bytes 1)))
           ;; Capacity rejection must not poison already accepted writes or flush.
           (is (= 1 (flush-journal j)))
           (is (= (+ +journal-header-size+ 44) (journal-used j)))
           (close-journal j)
           (is (= 7 (aref (recover-image c) 0)))
           (signals corrupt-state (open-journal c :create t)))
      (close-journal j) (close-cache c))))

(test (replay-and-corruption :fixture retained-fixtures)
  (let* ((dir (fixture "corrupt")) (v (new-id)) (c (create-cache dir v 4096))
         (j (open-journal c :create t)))
    (unwind-protect
         (progn
           (append-write j 0 (bytes 32)) (flush-journal j)
           (signals error (append-write j 4090 (bytes 32)))
           (close-journal j)
           ;; A complete committed record must never be treated as a torn tail.
           (damage (merge-pathnames "journal" dir) (+ +journal-header-size+ 36))
           (signals corrupt-state (open-journal c)))
      (close-journal j) (close-cache c)))
  (let* ((dir (fixture "frontier-corrupt")) (v (new-id)) (c (create-cache dir v 4096))
         (j (open-journal c :create t)))
    (unwind-protect
         (progn
           (append-write j 0 (bytes 32)) (flush-journal j) (close-journal j)
           (damage (merge-pathnames "frontier" dir) 70)
           (signals corrupt-state (open-journal c)))
      (close-journal j) (close-cache c)))
  (let* ((dir (fixture "torn-tail")) (v (new-id)) (c (create-cache dir v 4096))
         (j (open-journal c :create t)))
    (unwind-protect
         (progn
           (append-write j 0 (bytes 32)) (flush-journal j) (close-journal j)
           (with-open-file (s (merge-pathnames "journal" dir) :direction :output
                              :if-exists :append :element-type '(unsigned-byte 8))
             (write-sequence #(67 69 84) s))
           (setf j (open-journal c))
           (is (= (journal-used j) (file-length (journal-stream j))))
           (is (= 1 (journal-durable-sequence j))))
      (close-journal j) (close-cache c))))

(test (flush-faults :fixture retained-fixtures)
  (dolist (point '(:journal-synced :metadata-synced :metadata-renamed :directory-synced))
    (let* ((dir (fixture (string-downcase point))) (v (new-id))
           (c (create-cache dir v 4096)) (j (open-journal c :create t)))
      (unwind-protect
           (progn
             (append-write j 0 (make-array 8 :element-type '(unsigned-byte 8) :initial-element 1))
             (flush-journal j)
             (append-write j 8 (make-array 8 :element-type '(unsigned-byte 8) :initial-element 2))
             (let ((*persistence-hook* (lambda (boundary)
                                        (when (eq point boundary) (error "Injected flush failure")))))
               (signals error (flush-journal j)))
             (signals storage-error (append-write j 16 (bytes 8)))
             (signals storage-error (flush-journal j))
             (close-journal j)
             (let ((image (recover-image c)))
               (is (= 1 (aref image 0)))
               ;; Failed/ambiguous flush may have reached disk, but cannot tear.
               (is (member (aref image 8) '(0 2)))))
        (close-journal j) (close-cache c)))))

(test (live-replay-corruption :fixture retained-fixtures)
  (let* ((dir (fixture "live-corruption")) (v (new-id))
         (c (create-cache dir v 4096)) (j (open-journal c :create t)) (applied 0))
    (unwind-protect
         (progn
           (append-write j 0 (bytes 8)) (append-write j 8 (bytes 8)) (flush-journal j)
           ;; Corrupt the second frame; no callback may apply even the first one.
           (damage (merge-pathnames "journal" dir) (+ +journal-header-size+ 48 36))
           (signals corrupt-state (replay-journal j (lambda (&rest args)
                                                     (declare (ignore args)) (incf applied))))
           (is (zerop applied))
           (signals storage-error (append-write j 16 (bytes 8)))
           (signals storage-error (flush-journal j)))
      (close-journal j) (close-cache c))))

(test (missing-and-truncated-state :fixture retained-fixtures)
  (dolist (kind '(:journal-truncated :frontier-missing :foreign-frontier))
    (let* ((dir (fixture (string-downcase kind))) (v (new-id))
           (c (create-cache dir v 4096)) (j (open-journal c :create t)))
      (unwind-protect
           (progn
             (append-write j 0 (bytes 32)) (flush-journal j) (close-journal j)
             (ecase kind
               (:journal-truncated
                (with-open-file (s (merge-pathnames "journal" dir) :direction :io
                                   :if-exists :overwrite :element-type '(unsigned-byte 8))
                  (sb-posix:ftruncate s (1- (file-length s)))))
               (:frontier-missing (delete-file (merge-pathnames "frontier" dir)))
               (:foreign-frontier
                (let* ((path (merge-pathnames "frontier" dir))
                       (p (decode-envelope (read-small-file path) 5)))
                  ;; A valid checksum cannot make a different journal identity acceptable.
                  (setf (aref p 32) (logxor (aref p 32) 1))
                  (replace-durable-file path (envelope 5 p)))))
             (signals error (open-journal c)))
        (close-journal j) (close-cache c)))))

(test (seeded-model :fixture retained-fixtures)
  ;; Explicit portable LCG gives a stable operation stream, unlike RANDOM-STATE.
  (let* ((seed 20261204) (state seed) (size 16384) (model (bytes size))
         (dir (fixture "seed-20261204")) (v (new-id)) (c (create-cache dir v size))
         (j (open-journal c :create t)))
    (labels ((next (n) (setf state (mod (+ (* state 1664525) 1013904223) (ash 1 32)))
               (mod state n))
             (save-model (count)
               (with-open-file (s (merge-pathnames "expected.bin" dir) :direction :output
                                  :if-exists :supersede :element-type '(unsigned-byte 8))
                 (write-sequence model s))
               (with-open-file (s (merge-pathnames "model.txt" dir) :direction :output
                                  :if-exists :supersede)
                 (format s "seed=~D writes=~D lcg-state=~D~%" seed count state))))
      (unwind-protect
           (progn
             (dotimes (i 1500)
               (let* ((count (1+ (next 256))) (offset (next (- size count)))
                      (data (bytes count)))
                 (dotimes (k count) (setf (aref data k) (next 256)))
                 (append-write j offset data) (replace model data :start1 offset))
               (when (zerop (mod i 37))
                 (save-model (1+ i))
                 (flush-journal j) (close-journal j)
                 (is (equalp model (recover-image c)))
                 (setf j (open-journal c))))
             (save-model 1500)
             (flush-journal j) (close-journal j)
             (is (equalp model (recover-image c))))
        (close-journal j) (close-cache c)))))

(defun run-tests ()
  "Run a fresh suite with a unique fixture directory, including repeated REPL runs."
  (let ((*fixtures* (make-fixture-directory)))
    (run! 'persistence)))
