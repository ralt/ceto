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
                                                :data (ic:ascii-string-to-byte-array "ABC")))
                 (list "frontier" 5 'ceto::frontier-layout
                       (ceto::make-frontier-layout :volume v :cache c :generation g :sequence 7 :end 552))
                 (list "owner" 6 'ceto::owner-layout
                       (ceto::make-owner-layout :volume v :cache c :generation g :owner o :node n
                                                :length 7 :path (ic:ascii-string-to-byte-array "/cache/"))))))
    (dolist (case cases)
      (destructuring-bind (name kind type record) case
        (let ((expected (read-small-file (asdf:system-relative-pathname
                                         :ceto (format nil "tests/fixtures/v1-layouts/~A" name)))))
          (is (equalp expected (ceto::encode-record kind record)))
          (is (equalp record (ceto::decode-record expected kind type))))))))

(test (declarative-layout-allocation-bounds :fixture retained-fixtures)
  (dolist (claimed '(1048576 1048577 4294967295))
    (let ((p (bytes 20)))
      (setf (ic:ub32ref/le p 16) claimed)
      ;; Valid envelope checksum; reject the field before allocating its array.
      (signals corrupt-state (ceto::decode-record (envelope 4 p) 4 'ceto::write-layout))))
  (let ((p (bytes (+ 84 2049))))
    (setf (ic:ub32ref/le p 80) 2049)
    (signals corrupt-state (ceto::decode-record (envelope 6 p) 6 'ceto::owner-layout)))
  (signals corrupt-state (ceto::decode-layout 'ceto::cache-layout (bytes 43)))
  (signals corrupt-state (ceto::decode-layout 'ceto::cache-layout (bytes 45))))

(test bulk-octet-fields-preserve-wire-format
  ;; SHA-256 fixtures assembled independently with Python struct/zlib. Headers,
  ;; payload bytes and CRC must remain identical to the version-1 contract.
  (let ((data (bytes 1048576)))
    (dotimes (i (length data)) (setf (aref data i) (mod (+ (* i 17) 3) 256)))
    (let ((encoded (ceto::encode-record 4 (ceto::make-write-layout :sequence 1 :offset 4096 :length (length data) :data data))))
      (is (string= "980200d7de9e57856e67ca09482301a344298ccdf3a7e3eff1671043c867f22a" (ic:byte-array-to-hex-string (ic:digest-sequence :sha256 encoded))))
      (is (equalp data (ceto::write-layout-data (ceto::decode-record encoded 4 'ceto::write-layout (+ 1048576 40))))))
    (let ((encoded (ceto::encode-record 14 (ceto::make-chunk-data-layout :volume (filled 16 1) :owner (filled 16 2)
                                                                      :offset 1048576 :sequence 5 :length (length data) :data data))))
      (is (string= "88e4a9f39c2a957b4adae9c91e11051af09d97f2cd9d9826d0746568655b0cff" (ic:byte-array-to-hex-string (ic:digest-sequence :sha256 encoded))))
      (is (equalp data (ceto::chunk-data-layout-data (ceto::decode-record encoded 14 'ceto::chunk-data-layout (+ 1048576 72))))))
    (signals corrupt-state (ceto::encode-layout (ceto::make-write-layout :length 1048577 :data data)))
    (signals corrupt-state (ceto::encode-layout (ceto::make-write-layout :length 1 :data data)))))

(test bulk-payload-slices-and-library-compatibility
  (let* ((data (filled 8192 37))
         (record (ceto::make-write-layout :sequence 3 :offset 4096 :length 8192 :data data))
         (encoded (ceto::encode-layout record))
         (padded (concatenate 'octets (filled 13 99) encoded (filled 7 88)))
         (end (+ 13 (length encoded))))
    (is (equalp data (ceto::write-layout-data
                      (ceto::decode-layout 'ceto::write-layout padded :start 13 :end end))))
    (signals corrupt-state (ceto::decode-layout 'ceto::write-layout padded :start 13 :end (1- end)))
    (signals corrupt-state (ceto::decode-layout 'ceto::write-layout padded :start 13 :end (1+ end)))
    (signals corrupt-state (ceto::decode-layout 'ceto::write-layout padded :start -1 :end end))
    (is (equalp encoded (fs:with-output-to-sequence (stream) (bin:write-binary record stream))))
    (fs:with-input-from-sequence (stream encoded)
      (is (equalp data (ceto::write-layout-data (bin:read-binary 'ceto::write-layout stream)))))
    (let ((frame (ceto::encode-record 4 record)))
      (setf (aref frame 100) (logxor (aref frame 100) 1))
      (signals corrupt-state (ceto::decode-record frame 4 'ceto::write-layout 9000)))))
