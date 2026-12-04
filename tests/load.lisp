;;; SPDX-License-Identifier: GPL-3.0-only
(require :asdf)
(load (merge-pathnames "../.qlot/setup.lisp" *load-truename*))
(asdf:load-asd (merge-pathnames "../ceto.asd" *load-truename*))
(asdf:load-system :ceto)
