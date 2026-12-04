;;; SPDX-License-Identifier: GPL-3.0-only
(load "tests/load.lisp")
(uiop:symbol-call :ql :quickload :ceto/tests :silent t)
(asdf:test-system :ceto)
