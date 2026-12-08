;;; SPDX-License-Identifier: GPL-3.0-only
(defpackage #:ceto
  (:use #:cl)
  (:local-nicknames (#:bin #:lisp-binary) (#:ic #:ironclad) (#:fs #:flexi-streams)
                    (#:sock #:sb-bsd-sockets))
  (:export #:start-ublk-server #:stop-ublk-server #:ublk-server-state #:remove-dead-ublk-device
           #:configure-catalog-cache #:catalog-cache-state
           #:cache-state #:clear-clean-cache
           #:start-uploader #:stop-uploader #:notify-uploader #:upload-next-chunk #:uploader-state
           #:start-swank-server #:stop-swank-server #:swank-server-state
           #:statistics-snapshot #:session-state
           #:object-store-error #:ambiguous-object-write
           #:object-read-range
           #:storage-error #:corrupt-state #:ownership-conflict #:capacity-exhausted
           #:new-id #:create-cache #:open-cache #:close-cache
           #:cache-volume #:cache-id #:cache-size #:cache-sector-size
           #:object-read #:object-replace #:make-memory-store
           #:create-volume #:mark-dirty
           #:start-nbd-server #:stop-nbd-server #:nbd-server-state #:notify-nbd-capacity
           #:set-session-limits
           #:open-volume-session #:session-write #:session-read #:session-flush #:close-volume-session))
(in-package #:ceto)

(define-condition storage-error (error)
  ((reason :initarg :reason :reader storage-error-reason))
  (:report (lambda (c s) (write-string (storage-error-reason c) s))))
(define-condition object-store-error (storage-error) ())
(define-condition ambiguous-object-write (object-store-error) ())
(define-condition corrupt-state (storage-error) ())
(define-condition ownership-conflict (storage-error) ())
(define-condition capacity-exhausted (storage-error) ())

(defun fail (class control &rest arguments)
  (error class :reason (apply #'format nil control arguments)))
