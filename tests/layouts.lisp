;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto/tests)
(in-suite persistence)

(test (declarative-layout-format-compatibility :fixture retained-fixtures)
  (let* ((v (filled 16 1)) (c (filled 16 2)) (g (filled 16 3)) (o (filled 16 4)) (n (filled 16 5))
         (cases
           (list (list "cache" 1 'ceto::cache-layout
                       (ceto::make-cache-layout :volume v :cache c :size 8192 :sector 512))
                 (list "head" 2 'ceto::head-layout
                       (ceto::make-head-layout :volume v :size 8192 :dirty 1 :cache c :owner o :sector 512))
                 (list "journal" 3 'ceto::journal-layout
                       (ceto::make-journal-layout :volume v :cache c :generation g :size 8192 :sector 512))
                 (list "write" 4 'ceto::write-layout
                       (ceto::make-write-layout :sequence 7 :offset 512 :length 3
                                                :data (ironclad:ascii-string-to-byte-array "ABC")))
                 (list "frontier" 5 'ceto::frontier-layout
                       (ceto::make-frontier-layout :volume v :cache c :generation g :sequence 7 :end 552))
                 (list "owner" 6 'ceto::owner-layout
                       (ceto::make-owner-layout :volume v :cache c :generation g :owner o :node n
                                                :length 7 :path (ironclad:ascii-string-to-byte-array "/cache/"))))))
    (dolist (case cases)
      (destructuring-bind (name kind type record) case
        (let ((expected (read-small-file (asdf:system-relative-pathname
                                         :ceto (format nil "tests/fixtures/v1-layouts/~A" name)))))
          (is (equalp expected (ceto::encode-record kind record)))
          (is (equalp record (ceto::decode-record expected kind type))))))))

(test (declarative-layout-allocation-bounds :fixture retained-fixtures)
  (dolist (claimed '(1048576 1048577 4294967295))
    (let ((p (bytes 20)))
      (setf (ironclad:ub32ref/le p 16) claimed)
      ;; Valid envelope checksum; reject the field before allocating its array.
      (signals corrupt-state (ceto::decode-record (envelope 4 p) 4 'ceto::write-layout))))
  (let ((p (bytes (+ 84 2049))))
    (setf (ironclad:ub32ref/le p 80) 2049)
    (signals corrupt-state (ceto::decode-record (envelope 6 p) 6 'ceto::owner-layout)))
  (signals corrupt-state (ceto::decode-layout 'ceto::cache-layout (bytes 43)))
  (signals corrupt-state (ceto::decode-layout 'ceto::cache-layout (bytes 45))))
