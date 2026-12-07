;;; SPDX-License-Identifier: GPL-3.0-only
(require :asdf)
(load (merge-pathnames "../.qlot/setup.lisp" *load-truename*))
(asdf:load-asd (merge-pathnames "../ceto.asd" *load-truename*))
;; Runtime libraries can emit initialization banners; reserve stdout for workers.
(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :ceto))
