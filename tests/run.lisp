;;; SPDX-License-Identifier: GPL-3.0-only
(load "tests/load.lisp")
;; The runtime system preloads the complete application, excluding test libraries.
(assert (and (find-package :swank) (find-package :swank-repl) (find-package :ceto/azure) (find-package :ceto/gcs) (find-package :yason) (find-package :ceto/s3) (find-package :zs3) (find-package :drakma)
             (not (find-package :fiveam))))
(asdf:load-system :ceto/tests)
(asdf:test-system :ceto)
