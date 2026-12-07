;;; SPDX-License-Identifier: GPL-3.0-only
(defpackage #:ceto/cloud
  (:use #:cl)
  (:local-nicknames (#:core #:ceto) (#:http #:drakma) (#:uri #:puri)
                    (#:ic #:ironclad) (#:b64 #:cl-base64) (#:json #:yason))
  (:export #:store-state #:set-credential-source #:estimate-cost))
(defpackage #:ceto/azure
  (:use #:cl)
  (:local-nicknames (#:core #:ceto) (#:cloud #:ceto/cloud))
  (:export #:make-azure-store))
(defpackage #:ceto/gcs
  (:use #:cl)
  (:local-nicknames (#:core #:ceto) (#:cloud #:ceto/cloud))
  (:export #:make-gcs-store))
