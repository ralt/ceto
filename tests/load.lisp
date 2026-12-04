;;; SPDX-License-Identifier: GPL-3.0-only
(require :asdf)
(asdf:initialize-source-registry
 `(:source-registry (:directory ,(truename ".")) :ignore-inherited-configuration))
(unless (find-package :ql)
  (let ((setup (or (uiop:getenv "CETO_QUICKLISP_SETUP")
                   (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname)))))
    (unless (probe-file setup)
      (error "Quicklisp setup missing at ~A; set CETO_QUICKLISP_SETUP to setup.lisp" setup))
    (load setup)))
(uiop:symbol-call :ql :quickload :ceto :silent t)
