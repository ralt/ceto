;;; SPDX-License-Identifier: GPL-3.0-only
(load "tests/load.lisp")
(asdf:load-system :ceto/cloud-tests)
(asdf:test-system :ceto/cloud-tests)
