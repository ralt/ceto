;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

;; Load every runtime dependency through the main system, including saved images.
(eval-when (:load-toplevel :execute)
  (let ((library (or (uiop:getenv "CETO_NATIVE_LIBRARY")
                     (namestring (asdf:system-relative-pathname :ceto "artifacts/.native/libceto-ublk.so")))))
    (unless (probe-file library) (error "Missing ublk bridge ~A; run scripts/native-build.sh" library))
    (sb-alien:load-shared-object library)))
(sb-alien:define-alien-type ublk-request
  (sb-alien:struct ublk-request
    (offset sb-alien:unsigned-long-long) (length sb-alien:unsigned-int)
    (op sb-alien:unsigned-int) (tag sb-alien:unsigned-int) (flags sb-alien:unsigned-int)
    (buffer sb-alien:system-area-pointer)))
(sb-alien:define-alien-routine ("ceto_ublk_abi" %ublk-abi) sb-alien:unsigned-int)
(sb-alien:define-alien-routine ("ceto_ublk_create" %ublk-create) sb-alien:system-area-pointer
  (id sb-alien:int) (bytes sb-alien:unsigned-long-long) (sector sb-alien:unsigned-int)
  (depth sb-alien:unsigned-int) (max-io sb-alien:unsigned-int)
  (cookie sb-alien:unsigned-long-long) (error (* sb-alien:int)))
(sb-alien:define-alien-routine ("ceto_ublk_start" %ublk-start) sb-alien:int (handle sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("ceto_ublk_id" %ublk-id) sb-alien:int (handle sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("ceto_ublk_next" %ublk-next) sb-alien:int
  (handle sb-alien:system-area-pointer) (op sb-alien:unsigned-int) (request (* ublk-request)))
(sb-alien:define-alien-routine ("ceto_ublk_complete" %ublk-complete) sb-alien:int
  (handle sb-alien:system-area-pointer) (tag sb-alien:unsigned-int) (result sb-alien:int))
(sb-alien:define-alien-routine ("ceto_ublk_stop" %ublk-stop) sb-alien:int (handle sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("ceto_ublk_destroy" %ublk-destroy) sb-alien:int (handle sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("memcpy" %ublk-copy) sb-alien:system-area-pointer
  (destination sb-alien:system-area-pointer) (source sb-alien:system-area-pointer) (count sb-alien:unsigned-long))
(sb-alien:define-alien-routine ("ceto_ublk_delete_dead" %ublk-delete-dead) sb-alien:int
  (id sb-alien:int) (pid sb-alien:int) (cookie sb-alien:unsigned-long-long))
(sb-alien:define-alien-routine ("ceto_ublk_begin_stop" %ublk-begin-stop) sb-alien:int
  (handle sb-alien:system-area-pointer))
(assert (= 3 (%ublk-abi)))

(defstruct (ublk-server (:constructor %make-ublk-server))
  session handle id cookie path (depth 8) (max-io +maximum-write-size+) (write-workers 1) workers stopping
  (generation 0) last-error (phase :created)
  (stop-mutex (sb-thread:make-mutex :name "ublk stop serialization"))
  (mutex (sb-thread:make-mutex :name "ublk lifecycle and capacity"))
  (changed (sb-thread:make-waitqueue :name "ublk capacity")))
(defun ublk-error (server condition)
  (let ((message (princ-to-string condition)))
    (sb-thread:with-mutex ((ublk-server-mutex server))
      (setf (ublk-server-last-error server) (subseq message 0 (min 1024 (length message)))))))
(defmethod notify-block-capacity ((server ublk-server))
  (sb-thread:with-mutex ((ublk-server-mutex server))
    (incf (ublk-server-generation server))
    (sb-thread:condition-broadcast (ublk-server-changed server))))
(defun ublk-admit-write (server offset data)
  ;; Reserve no additional payload when admission waits. The active tag and one
  ;; worker buffer remain bounded; READ/FLUSH have independent workers.
  (loop
    (let ((generation (sb-thread:with-mutex ((ublk-server-mutex server))
                        (when (ublk-server-stopping server) (return-from ublk-admit-write nil))
                        (ublk-server-generation server))))
      (handler-case (progn (session-write (ublk-server-session server) offset data) (return t))
        (capacity-exhausted ()
          (sb-thread:with-mutex ((ublk-server-mutex server))
            (when (ublk-server-stopping server) (return-from ublk-admit-write nil))
            (when (= generation (ublk-server-generation server))
              (sb-thread:condition-wait (ublk-server-changed server) (ublk-server-mutex server) :timeout 0.5))))))))
(defun ublk-worker (server op)
  (handler-case
      (sb-alien:with-alien ((request ublk-request))
        (loop for available = (%ublk-next (ublk-server-handle server) op (sb-alien:addr request)) do
          (when (zerop available) (return))
          (when (minusp available) (fail 'storage-error "ublk request wait failed: ~D" available))
          (let ((tag (sb-alien:slot request 'tag)) (offset (sb-alien:slot request 'offset))
                (length (sb-alien:slot request 'length)) (buffer (sb-alien:slot request 'buffer))
                (result -5))
            (unwind-protect
                 (handler-case
                     (ecase op
                       (0 (let ((data (session-read (ublk-server-session server) offset length)))
                            (sb-sys:with-pinned-objects (data) (%ublk-copy buffer (sb-sys:vector-sap data) length))
                            (setf result length)))
                       (1 (let ((data (bytes length)))
                            (sb-sys:with-pinned-objects (data) (%ublk-copy (sb-sys:vector-sap data) buffer length))
                            (when (ublk-admit-write server offset data) (setf result length))))
                       (2 (session-flush (ublk-server-session server)) (setf result 0)))
                   (error (e) (ublk-error server e)))
              (unless (zerop (%ublk-complete (ublk-server-handle server) tag result))
                (fail 'storage-error "ublk completion did not own its active tag"))))))
    (error (e) (ublk-error server e))))

(defun start-ublk-server (session &key (device-id -1) (queue-depth 8) (write-workers 1))
  "Expose one claimed session through a native Linux ublk device. Requires ublk_drv.
One queue, fixed foreign buffers, and separate read/write/flush workers. No FUA,
TRIM or transparent kernel request reissue is advertised. No socket data path."
  (unless (and (typep device-id '(integer -1 1048575)) (typep queue-depth '(integer 4 64))
               (typep write-workers '(integer 1 8)) (<= write-workers queue-depth))
    (error "Invalid ublk device or bounded queue depth"))
  (sb-thread:with-mutex ((volume-session-mutex session)) (require-active-session session))
  (sb-alien:with-alien ((errno sb-alien:int))
    (let* ((cache (volume-session-cache session))
           (random (new-id))
           (cookie (max 1 (loop for i below 6 sum (ash (aref random i) (* 8 i)))))
           (handle (%ublk-create device-id (cache-size cache) (cache-sector-size cache)
                                 queue-depth +maximum-write-size+ cookie (sb-alien:addr errno))))
      (when (zerop (sb-sys:sap-int handle)) (fail 'storage-error "Cannot create ublk device: errno ~D" errno))
      (let* ((id (%ublk-id handle))
             (server (%make-ublk-server :session session :handle handle :id id :cookie cookie :path (format nil "/dev/ublkb~D" id)
                                       :depth queue-depth :write-workers write-workers)))
        (handler-case
            (progn
              (sb-thread:with-mutex ((volume-session-mutex session))
                (require-active-session session)
                (push server (volume-session-capacity-servers session)))
              ;; Start Lisp workers before publishing: partition discovery can
              ;; issue IO as soon as the kernel exposes the block device.
              (dotimes (op 3)
                (dotimes (index (if (= op 1) write-workers 1))
                  (let ((operation op))
                    (push (sb-thread:make-thread (lambda () (ublk-worker server operation))
                                                :name (format nil "ublk ~D operation ~D worker ~D" id operation index))
                          (ublk-server-workers server)))))
              (let ((result (%ublk-start handle)))
                (when (minusp result) (fail 'storage-error "Cannot publish ublk device: errno ~D" result)))
              server)
          (error (e) (stop-ublk-server server) (error e)))))))
(defun ublk-phase (server phase)
  (sb-thread:with-mutex ((ublk-server-mutex server)) (setf (ublk-server-phase server) phase)))
(defun stop-ublk-server (server &key (timeout 60))
  "Stop exactly this device. Retain buffers until every worker leaves foreign IO."
  (sb-thread:with-mutex ((ublk-server-stop-mutex server))
    (let ((handle (ublk-server-handle server)))
      (when handle
        (sb-thread:with-mutex ((ublk-server-mutex server))
          (setf (ublk-server-stopping server) t (ublk-server-phase server) :admission-stop)
          (sb-thread:condition-broadcast (ublk-server-changed server)))
        (%ublk-begin-stop handle)
        (dolist (worker (ublk-server-workers server))
          (ublk-phase server (sb-thread:thread-name worker))
          (when (eq :timeout (sb-thread:join-thread worker :timeout timeout :default :timeout))
            (fail 'storage-error "ublk worker still active; retained its device and buffers")))
        (ublk-phase server :driver-stop)
        (let ((result (%ublk-stop handle)))
          (when (minusp result) (fail 'storage-error "Cannot stop drained ublk device: errno ~D" result)))
        (ublk-phase server :queue-teardown)
        (let ((result (%ublk-destroy handle)))
          (when (minusp result) (fail 'storage-error "Cannot delete stopped ublk device; retained context: errno ~D" result))
          (setf (ublk-server-handle server) nil)
          (sb-thread:with-mutex ((volume-session-mutex (ublk-server-session server)))
            (setf (volume-session-capacity-servers (ublk-server-session server))
                  (remove server (volume-session-capacity-servers (ublk-server-session server)))))
          (ublk-phase server :stopped))))) server)
(defun ublk-server-state (server)
  (sb-thread:with-mutex ((ublk-server-mutex server))
    (list :device (ublk-server-path server) :instance-token (ublk-server-cookie server) :queue-depth (ublk-server-depth server)
          :write-workers (ublk-server-write-workers server)
          :maximum-request (ublk-server-max-io server)
          :foreign-buffer-budget (* (ublk-server-depth server) (ublk-server-max-io server))
          :phase (ublk-server-phase server) :stopping (ublk-server-stopping server) :last-error (ublk-server-last-error server))))

(defun remove-dead-ublk-device (device-id previous-pid instance-token)
  "Explicit cleanup of an exact dead export; never detach a live or reused ID.
The supervisor must retain the previous PID and instance token from server state."
  (unless (and (typep device-id '(integer 0 1048575)) (typep previous-pid '(integer 1 2147483647))
               (typep instance-token '(integer 1 281474976710655)))
    (error "Invalid exact ublk cleanup identity"))
  (let ((result (%ublk-delete-dead device-id previous-pid instance-token)))
    (when (minusp result) (fail 'ownership-conflict "Refused dead ublk cleanup: errno ~D" result))) t)
