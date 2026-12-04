;;; SPDX-License-Identifier: GPL-3.0-only
;;; Install only the explicitly approved isolated SDK evaluation dependencies.
(require :asdf)
(load "artifacts/evaluation/.zs3-env/.qlot/setup.lisp")
(ql:quickload :zs3)
