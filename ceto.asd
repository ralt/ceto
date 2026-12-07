;;; SPDX-License-Identifier: GPL-3.0-only
(asdf:defsystem "ceto"
  :description "Object-backed block volumes: local journal, native NBD and cloud object primitives"
  :version "0.1.0"
  :license "GPL-3.0-only"
  :depends-on ("sb-posix" "sb-bsd-sockets" "ironclad" "lisp-binary" "flexi-streams"
               "zs3" "drakma" "puri" "cl-base64" "yason" "swank/exts")
  :in-order-to ((test-op (test-op "ceto/tests")))
  :serial t
  :components ((:file "src/package")
               (:file "src/layouts")
               (:file "src/format")
               (:file "src/cache")
               (:file "src/store")
               (:file "src/journal")
               (:file "src/overlay")
               (:file "src/statistics")
               (:file "src/session")
               (:file "src/cloud-package")
               (:file "src/cloud-common")
               (:file "src/cloud-http")
               (:file "src/azure")
               (:file "src/gcs")
               (:file "src/s3-package")
               (:file "src/s3")
               (:file "src/chunks")
               (:file "src/catalog-cache")
               (:file "src/clean-cache")
               (:file "src/nbd-wire")
               (:file "src/nbd")
               (:file "src/admin")))

(asdf:defsystem "ceto/tests"
  :description "Ceto persistence regressions"
  :license "GPL-3.0-only"
  :depends-on ("ceto" (:version "fiveam" "1.4.3"))
  :serial t
  :components ((:file "tests/persistence") (:file "tests/session") (:file "tests/overlay")
               (:file "tests/layouts") (:file "tests/nbd-wire")
               (:file "tests/object-store") (:file "tests/statistics") (:file "tests/chunks") (:file "tests/catalog-cache") (:file "tests/clean-cache"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :ceto/tests :run-tests)
               (error "Ceto persistence tests failed; fixtures retained"))))

(asdf:defsystem "ceto/s3-tests"
  :description "Local HTTP S3 adapter regressions"
  :license "GPL-3.0-only"
  :depends-on ("ceto/tests")
  :components ((:file "tests/s3"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :ceto/tests :run-s3-tests)
               (error "S3 adapter regressions failed; fixtures retained"))))

(asdf:defsystem "ceto/cloud-tests"
  :description "Local Azure and GCS adapter regressions"
  :license "GPL-3.0-only"
  :depends-on ("ceto/tests")
  :components ((:file "tests/cloud"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :ceto/tests :run-cloud-tests)
               (error "Cloud adapter regressions failed; fixtures retained"))))
