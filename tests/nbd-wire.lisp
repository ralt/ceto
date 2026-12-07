;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto/tests)
(in-suite persistence)

(test nbd-wire-contract
  ;; Independent network-order vectors, rather than a codec-only round trip.
  (dolist (case (list
                (list (ceto::make-nbd-greeting) 'ceto::nbd-greeting
                      "4e42444d4147494349484156454f50540003")
                (list (ceto::make-nbd-request :type 1 :cookie #xfedcba9876543210 :offset 4096 :length 8192)
                      'ceto::nbd-request "2560951300000001fedcba9876543210000000000000100000002000")
                (list (ceto::make-nbd-reply :errno 5 :cookie #xfedcba9876543210)
                      'ceto::nbd-reply "6744669800000005fedcba9876543210")
                (list (ceto::make-nbd-block-info :minimum 512 :preferred 4096)
                      'ceto::nbd-block-info "0003000002000000100000100000")))
    (destructuring-bind (record type hex) case
      (let ((expected (ic:hex-string-to-byte-array hex)))
        (is (equalp expected (ceto::encode-layout record)))
        (is (equalp record (ceto::decode-layout type expected)))
        (signals corrupt-state (ceto::decode-layout type (subseq expected 1)))
        (signals corrupt-state (ceto::decode-layout type (concatenate 'octets expected (bytes 1)))))))
  (dolist (hex '("00001000" "00000000ffff" "000000000001"))
    (signals corrupt-state
      (ceto::decode-layout 'ceto::nbd-info-query (ic:hex-string-to-byte-array hex)))))

(test (session-live-limits :fixture retained-fixtures)
  (with-device-fixture (store cache session "live-limits" :dirty-byte-budget 65536 :dirty-sector-limit 1)
    (ceto:session-write session 0 (filled 4096 7))
    (signals capacity-exhausted (ceto:set-session-limits session :dirty-byte-budget 65535))
    (signals capacity-exhausted (ceto:set-session-limits session :dirty-byte-budget 131072 :dirty-sector-limit 0))
    (is (= 65536 (getf (ceto:session-state session) :dirty-budget)))
    (ceto:set-session-limits session :dirty-byte-budget 131072)
    (signals capacity-exhausted (ceto:session-write session 4096 (bytes 4096)))
    (is (= 1 (getf (ceto:session-state session) :sector-limit)))
    (ceto:set-session-limits session :dirty-sector-limit 2)
    (ceto:session-write session 4096 (filled 4096 8)) (ceto:session-flush session)
    (is (equalp (ceto:session-read session 0 8192) (concatenate 'octets (filled 4096 7) (filled 4096 8))))))
