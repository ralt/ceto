;;; SPDX-License-Identifier: GPL-3.0-only
(require :asdf)
(load ".qlot/setup.lisp")
(asdf:load-asd (truename "ceto.asd"))
(asdf:load-system :ceto)
(let* ((text (or (uiop:getenv "CETO_SWANK_PORT") "4005"))
       (port (parse-integer text)))
  (format t "~&Ceto administration: Swank on 127.0.0.1:~D~%"
          (ceto:start-swank-server :port port)))
