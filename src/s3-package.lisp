;;; SPDX-License-Identifier: GPL-3.0-only
(eval-when (:compile-toplevel :load-toplevel :execute)
  (unless (find-symbol "*FOLLOW-REDIRECTS*" :zs3)
    (error "Ceto requires patched ZS3; run ./scripts/deps.sh install")))
(defpackage #:ceto/s3
  (:use #:cl)
  (:local-nicknames (#:core #:ceto) (#:s3 #:zs3) (#:http #:drakma) (#:uri #:puri) (#:cloud #:ceto/cloud))
  (:import-from #:ceto/cloud #:ascii-token-p #:safe-key #:valid-version-p #:require-version)
  (:export #:make-s3-store #:set-credential-source #:s3-store-state #:estimate-cost))
(in-package #:ceto/s3)
