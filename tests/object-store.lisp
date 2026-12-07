;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto/tests)
(in-suite persistence)

(test memory-object-range-contract
  (let* ((store (make-memory-store)) (data (filled 8192 7))
         (version (object-replace store "payload" nil data)))
    (is (equalp (ceto:object-read-range store "payload" version 512 4096) (filled 4096 7)))
    (let ((read (ceto:object-read-range store "payload" version 0 1)))
      (setf (aref read 0) 99))
    (is (= 7 (aref (ceto:object-read-range store "payload" version 0 1) 0)))
    (signals ownership-conflict (ceto:object-read-range store "payload" nil 0 1))
    (signals corrupt-state (ceto:object-read-range store "absent" version 0 1))
    (signals corrupt-state (ceto:object-read-range store "payload" version 8192 1))
    (dolist (range '((-1 1) (0 0) (0 1048577) (18446744073709551615 2)))
      (signals storage-error (ceto:object-read-range store "payload" version (first range) (second range))))
    (object-replace store "payload" version (filled 8192 8))
    (signals ownership-conflict (ceto:object-read-range store "payload" version 0 1))))
