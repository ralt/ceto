;;; SPDX-License-Identifier: GPL-3.0-only
(asdf:defsystem "ceto"
  :description "Object-backed block volumes: local persistence foundation"
  :version "0.1.0"
  :license "GPL-3.0-only"
  :depends-on ("sb-posix" "ironclad" "lisp-binary" "flexi-streams")
  :in-order-to ((test-op (test-op "ceto/tests")))
  :serial t
  :components ((:file "src/package")
               (:file "src/layouts")
               (:file "src/format")
               (:file "src/cache")
               (:file "src/store")
               (:file "src/journal")
               (:file "src/overlay")
               (:file "src/session")))

(asdf:defsystem "ceto/tests"
  :description "Ceto persistence regressions"
  :license "GPL-3.0-only"
  :depends-on ("ceto" (:version "fiveam" "1.4.3"))
  :serial t
  :components ((:file "tests/persistence") (:file "tests/session") (:file "tests/overlay")
               (:file "tests/layouts"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :ceto/tests :run-tests)
               (error "Ceto persistence tests failed; fixtures retained"))))
