;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defvar *swank-port* nil "Listener started through Ceto; existing clients are owned by Swank.")
(defvar *swank-mutex* (sb-thread:make-mutex :name "Swank lifecycle"))

(defun swank-listening-p (port)
  ;; Swank 2.30 registers its listener in the spawned thread, after CREATE-SERVER
  ;; can return. This small, locked SDK seam lets immediate STOP work reliably.
  (swank::with-lock swank::*connection-lock*
    (not (null (find port swank::*servers* :key #'second)))))

(defun start-swank-server (&key (port 4005))
  "Start an opt-in Emacs administration listener on IPv4 loopback. Return its port.
PORT zero asks the OS for an unused port. Remote access should use SSH forwarding."
  (unless (typep port '(integer 0 65535)) (fail 'storage-error "Invalid Swank port"))
  (sb-thread:with-mutex (*swank-mutex*)
    (when (and *swank-port* (swank-listening-p *swank-port*))
      (fail 'ownership-conflict "Ceto's Swank listener is already running"))
    (setf *swank-port* (swank:create-server :port port :interface "127.0.0.1"
                                          :style :spawn :dont-close t))
    ;; Registration performs no I/O. Wait for the library's listener thread before
    ;; publishing readiness; do not make a probe connection or alter client state.
    (loop until (swank-listening-p *swank-port*) do (sleep 0.001))
    *swank-port*))

(defun stop-swank-server ()
  "Stop Ceto's listener. Existing Emacs connections remain usable until disconnected."
  (sb-thread:with-mutex (*swank-mutex*)
    (when (and *swank-port* (swank-listening-p *swank-port*))
      (swank:stop-server *swank-port*))
    (setf *swank-port* nil))
  nil)

(defun swank-server-state ()
  (sb-thread:with-mutex (*swank-mutex*)
    (list :listening (and *swank-port* (swank-listening-p *swank-port*))
          :port *swank-port* :interface "127.0.0.1")))
