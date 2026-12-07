;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto/tests)
(def-suite cloud-primitives)
(in-suite cloud-primitives)

(defun cloud-provider () (if (equal (uiop:getenv "CETO_CLOUD_PROVIDER") "azure") :azure :gcs))
(defun test-cloud-store (&rest options)
  (let ((defaults (list :endpoint (uiop:getenv "CETO_CLOUD_ENDPOINT") :allow-insecure-http t))
        (namespace (uiop:getenv "CETO_CLOUD_NAMESPACE")))
    (if (eq (cloud-provider) :azure)
        (apply #'ceto/azure:make-azure-store
               (append options defaults (list :account "ceto" :container namespace :emulator t
                  :authentication :shared-key
                  :credential-source (lambda () "b2JqZWN0YmQtbGFiLXN0b3JhZ2Uta2V5LWRldmVsb3BtZW50LW9ubHk="))))
        (apply #'ceto/gcs:make-gcs-store
               (append options defaults (list :bucket namespace :credential-source (lambda () "fixture-token")))))))
(defun cloud-control (command &optional (data ""))
  (is (= 200 (nth-value 1 (http:http-request
                          (format nil "~A/__control/~A" (uiop:getenv "CETO_CLOUD_ENDPOINT") command)
                          :method :post :content data :redirect nil :proxy nil)))))

(test cloud-configuration-and-credentials
  (signals storage-error (ceto/azure:make-azure-store :account "bad/account" :container "container"))
  (signals storage-error (ceto/gcs:make-gcs-store :bucket "bucket" :credential-source (lambda () "token")
                                                :endpoint "http://example.com"))
  (let ((store (test-cloud-store :body-limit 4096)))
    (dolist (key '("../head" "head/" "a//b" "a b" "a?query"))
      (signals storage-error (object-read store key)))
    (signals storage-error (object-replace store "head" nil (bytes 4097)))
    (ceto/cloud:set-credential-source store (lambda () (ceto::fail 'storage-error "DO-NOT-LEAK-CREDENTIAL")))
    (handler-case (progn (object-read store "head") (fail "Credential error escaped"))
      (ceto:object-store-error (condition)
        (is (not (search "DO-NOT-LEAK" (princ-to-string condition))))))
    (let ((row (statistic-operation (getf (ceto/cloud:store-state store) :statistics) :get)))
      (is (zerop (getf row :dispatched)))
      (is (= 6 (getf row :failed)))))
  (when (eq (cloud-provider) :azure)
    (let ((store (test-cloud-store)))
      (ceto/cloud:set-credential-source store (lambda () "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="))
      (signals ceto:object-store-error (object-read store "auth-missing")))))

(test cloud-binary-cas-and-ranges
  (let* ((store (test-cloud-store)) (data (filled 8192 7))
         (version (object-replace store "nested/payload" nil data)))
    (is (stringp version))
    (is (equalp data (object-read store "nested/payload")))
    (signals ownership-conflict (object-replace store "nested/payload" nil data))
    (is (equalp (filled 4096 7) (ceto:object-read-range store "nested/payload" version 512 4096)))
    (let ((read (object-read store "nested/payload"))) (setf (aref read 0) 99))
    (is (= 7 (aref (object-read store "nested/payload") 0)))
    (let ((updated (object-replace store "nested/payload" version (filled 8192 8))))
      (is (not (equal version updated)))
      (signals ownership-conflict (object-replace store "nested/payload" version data))
      ;; fake-gcs-server ignores read preconditions; returned-generation checking
      ;; still rejects its stale response. Real GCS specifies HTTP 412.
      (signals storage-error (ceto:object-read-range store "nested/payload" version 0 4096))
      (is (equalp (filled 4096 8) (ceto:object-read-range store "nested/payload" updated 0 4096))))
    (object-replace store "empty" nil (bytes 0))
    (is (equalp (bytes 0) (object-read store "empty")))
    (is (null (object-read store "missing")))
    (let ((cost (ceto/cloud:estimate-cost store :put-per-1000 5)))
      (is (= 5 (getf cost :put-attempts)))
      (is (= 1/40 (getf cost :put-cost))))))

(test cloud-tls-and-missing-namespace
  (let ((endpoint (uiop:getenv "CETO_CLOUD_TLS_ENDPOINT"))
        (ca (uiop:getenv "CETO_CLOUD_CA_FILE")))
    (signals ceto:object-store-error (object-read (test-cloud-store :endpoint endpoint) "tls-payload"))
    (let ((store (test-cloud-store :endpoint endpoint :ca-file ca)))
      (object-replace store "tls-payload" nil (filled 6 8))
      (is (equalp (filled 6 8) (object-read store "tls-payload"))))
    (signals ceto:object-store-error
      (object-read (test-cloud-store :endpoint (uiop:getenv "CETO_CLOUD_TLS_WRONG_HOST") :ca-file ca) "tls-payload")))
  (when (eq (cloud-provider) :gcs)
    (unwind-protect
         (dolist (status '(403 404))
           (cloud-control "bucket-status" (princ-to-string status))
           (signals ceto:object-store-error (object-read (test-cloud-store) "missing")))
      (cloud-control "bucket-status" "200"))))

(test cloud-concurrent-create
  (let* ((store (test-cloud-store :concurrency 16))
         (outcomes (make-array 8))
         (threads (loop for index below 8 collect
                        (let ((index index))
                          (sb-thread:make-thread
                           (lambda ()
                             (setf (aref outcomes index)
                                   (handler-case (progn (object-replace store "race" nil (bytes 6)) :won)
                                     (ownership-conflict () :lost)))))))))
    (mapc #'sb-thread:join-thread threads)
    (is (= 1 (count :won outcomes))) (is (= 7 (count :lost outcomes)))))

(test cloud-http-faults
  (let ((store (test-cloud-store :body-limit 4096 :request-timeout 1))
        (version (if (eq (cloud-provider) :azure) "\"fixture\"" "5")))
    (dolist (key '("short" "huge" "redirect" "large-error" "slow" "false-absence" "encoded" "unknown-length" "broken-chunk" "large-chunk"))
      (signals ceto:object-store-error (object-read store (format nil "fault/~A" key))))
    (is (equalp (filled 6 7) (object-read store "fault/chunked")))
    (signals corrupt-state (object-read store "fault/no-version"))
    (signals storage-error (ceto:object-read-range store "fault/ignored-range" version 0 6))
    (signals corrupt-state (ceto:object-read-range store "fault/wrong-range" version 0 6))
    (signals corrupt-state (ceto:object-read-range store "fault/wrong-version" version 0 6))
    (signals ownership-conflict (ceto:object-read-range store "fault/precondition" version 0 6))
    (signals ceto:ambiguous-object-write (object-replace store "fault/no-version" nil (filled 6 7)))
    (signals ceto:ambiguous-object-write (object-replace store "fault/lost" nil (filled 6 7)))
    (is (equalp (filled 6 7) (object-read store "fault/lost")))
    (when (eq (cloud-provider) :gcs)
      (dolist (key '("duplicate-generation" "wrong-identity" "deep-json" "trailing-json"))
        (signals ceto:ambiguous-object-write (object-replace store (format nil "fault/~A" key) nil (bytes 6)))))
    (is (zerop (getf (ceto/cloud:store-state store) :active)))))

(test cloud-transfer-budget
  (let* ((store (test-cloud-store :concurrency 1)) (thread nil) (result nil) (failure nil))
    (object-replace store "held" nil (filled 6 7))
    (cloud-control "hold" "held")
    (unwind-protect
         (progn
           (setf thread (sb-thread:make-thread
                         (lambda () (handler-case (setf result (object-read store "held"))
                                      (error (condition) (setf failure condition))))))
           (cloud-control "entered")
           (signals capacity-exhausted (object-read store "held"))
           (let ((row (statistic-operation (getf (ceto/cloud:store-state store) :statistics) :get)))
             (is (= 1 (getf row :dispatched))) (is (= 1 (getf row :rejected))))
           (cloud-control "release")
           (sb-thread:join-thread thread) (setf thread nil)
           (is (null failure)) (is (equalp result (filled 6 7))))
      (cloud-control "release") (when thread (sb-thread:join-thread thread)))))

(test (cloud-lost-claim-recovery :fixture retained-fixtures)
  (let* ((store (test-cloud-store)) (volume (new-id))
         (cache (create-cache (fixture "cloud-owner") volume 8192))
         (journal (open-journal cache :create t)) (session nil))
    (unwind-protect
         (progn
           (create-volume store volume 8192)
           (cloud-control "drop-next" (ceto::volume-key volume))
           (signals ceto:ambiguous-object-write (ceto:open-volume-session store journal))
           (is (null (ceto::journal-session journal)))
           (setf session (ceto:open-volume-session store journal))
           (cloud-control "offline")
           (ceto:session-write session 0 (filled 4096 9)) (ceto:session-flush session)
           (is (equalp (filled 4096 9) (ceto:session-read session 0 4096)))
           (ceto:close-volume-session session) (setf session nil) (close-cache cache)
           (setf cache (open-cache (fixture "cloud-owner") volume 8192) journal (open-journal cache))
           (signals ceto:object-store-error (ceto:open-volume-session store journal))
           (cloud-control "online")
           (setf session (ceto:open-volume-session store journal))
           (is (equalp (filled 4096 9) (ceto:session-read session 0 4096))))
      (cloud-control "online")
      (when session (ceto:close-volume-session session))
      (close-journal journal) (close-cache cache))))

(test (cloud-journal-uploader :fixture retained-fixtures)
  (exercise-http-uploader (test-cloud-store) #'cloud-control "http-uploader"))

(defun run-cloud-tests ()
  (let ((*fixtures* (pathname (uiop:getenv "CETO_CLOUD_FIXTURES"))))
    (run! 'cloud-primitives)))
