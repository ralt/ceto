;;; SPDX-License-Identifier: GPL-3.0-only
(in-package #:ceto)

(defstruct nbd-job request data)
(defstruct (nbd-connection (:constructor make-nbd-connection (socket stream session)))
  socket stream session (stopped nil) failure last-io-error
  (mutex (sb-thread:make-mutex :name "NBD queues"))
  (changed (sb-thread:make-waitqueue :name "NBD admission"))
  (output-lock (sb-thread:make-mutex :name "NBD replies"))
  (writes nil) (reads nil) (write-count 0) (read-count 0) (write-bytes 0)
  (peak-write-count 0) (peak-read-count 0) (peak-write-bytes 0)
  (capacity-generation 0) (waiting-for-capacity nil) workers)
(defstruct (nbd-server (:constructor %make-nbd-server))
  session socket path device inode thread connection last-connection failure
  (stopped nil) (mutex (sb-thread:make-mutex :name "NBD listener")))

(defun nbd-stop-connection (connection &optional failure)
  (sb-thread:with-mutex ((nbd-connection-mutex connection))
    (when failure (setf (nbd-connection-failure connection) (princ-to-string failure)))
    (setf (nbd-connection-stopped connection) t)
    (sb-thread:condition-broadcast (nbd-connection-changed connection)))
  ;; Interrupt a reader or reply writer blocked in the kernel, without closing
  ;; an fd another thread might still be using (and the OS might reuse).
  (ignore-errors (sock:socket-shutdown (nbd-connection-socket connection) :direction :io)))

(defun nbd-send-reply (connection request errno &optional data)
  (sb-thread:with-mutex ((nbd-connection-output-lock connection))
    (let ((stream (nbd-connection-stream connection)))
      (write-sequence (encode-layout (make-nbd-reply :cookie (nbd-request-cookie request) :errno errno)) stream)
      (when data (write-sequence data stream))
      (finish-output stream))))

(defun nbd-reserve-job (connection write-p length)
  "Reserve before receiving payload. Counts include the active worker job."
  (sb-thread:with-mutex ((nbd-connection-mutex connection))
    (loop while (and (not (nbd-connection-stopped connection))
                     (if write-p (>= (nbd-connection-write-count connection) 8)
                                 (>= (nbd-connection-read-count connection) 4)))
          do (sb-thread:condition-wait (nbd-connection-changed connection)
                                      (nbd-connection-mutex connection)))
    (when (nbd-connection-stopped connection) (return-from nbd-reserve-job nil))
    (if write-p
        (progn (incf (nbd-connection-write-count connection))
               (incf (nbd-connection-write-bytes connection) length)
               (setf (nbd-connection-peak-write-count connection)
                     (max (nbd-connection-peak-write-count connection) (nbd-connection-write-count connection))
                     (nbd-connection-peak-write-bytes connection)
                     (max (nbd-connection-peak-write-bytes connection) (nbd-connection-write-bytes connection))))
        (progn (incf (nbd-connection-read-count connection))
               (setf (nbd-connection-peak-read-count connection)
                     (max (nbd-connection-peak-read-count connection) (nbd-connection-read-count connection)))))
    t))

(defun nbd-enqueue (connection job write-p)
  (sb-thread:with-mutex ((nbd-connection-mutex connection))
    (unless (nbd-connection-stopped connection)
      (if write-p (setf (nbd-connection-writes connection) (nconc (nbd-connection-writes connection) (list job)))
                  (setf (nbd-connection-reads connection) (nconc (nbd-connection-reads connection) (list job))))
      (sb-thread:condition-broadcast (nbd-connection-changed connection)))))

(defun nbd-next-job (connection write-p)
  (sb-thread:with-mutex ((nbd-connection-mutex connection))
    (loop
      (when (nbd-connection-stopped connection) (return nil))
      (let ((job (first (if write-p (nbd-connection-writes connection) (nbd-connection-reads connection)))))
        (when job (return job)))
      (sb-thread:condition-wait (nbd-connection-changed connection) (nbd-connection-mutex connection)))))

(defun nbd-finish-job (connection write-p)
  (sb-thread:with-mutex ((nbd-connection-mutex connection))
    (if write-p
        (let ((job (pop (nbd-connection-writes connection))))
          (decf (nbd-connection-write-count connection))
          (decf (nbd-connection-write-bytes connection) (nbd-request-length (nbd-job-request job))))
        (progn (pop (nbd-connection-reads connection)) (decf (nbd-connection-read-count connection))))
    (sb-thread:condition-broadcast (nbd-connection-changed connection))))

(defun nbd-admit-write (connection job)
  (loop
    (let ((generation (sb-thread:with-mutex ((nbd-connection-mutex connection))
                        (when (nbd-connection-stopped connection) (return-from nbd-admit-write nil))
                        (nbd-connection-capacity-generation connection))))
      (handler-case
          (progn (session-write (nbd-connection-session connection)
                                (nbd-request-offset (nbd-job-request job)) (nbd-job-data job))
                 (return t))
        (capacity-exhausted ()
          (sb-thread:with-mutex ((nbd-connection-mutex connection))
            (setf (nbd-connection-waiting-for-capacity connection) t)
            (unwind-protect
                 (loop while (and (not (nbd-connection-stopped connection))
                                  (= generation (nbd-connection-capacity-generation connection)))
                       do (sb-thread:condition-wait (nbd-connection-changed connection)
                                                   (nbd-connection-mutex connection)))
              (setf (nbd-connection-waiting-for-capacity connection) nil))))))))

(defun nbd-record-io-error (connection condition)
  (sb-thread:with-mutex ((nbd-connection-mutex connection))
    (setf (nbd-connection-last-io-error connection) (princ-to-string condition))))

(defun nbd-worker (connection write-p)
  (handler-case
      (loop for job = (nbd-next-job connection write-p) while job do
        (let ((request (nbd-job-request job)))
          ;; Prepare the complete READ before sending a success header. Translate
          ;; storage failures here; output failures must close the connection.
          (multiple-value-bind (errno data)
              (handler-case
                  (if write-p
                      (when (nbd-admit-write connection job) (values 0 nil))
                      (values 0 (session-read (nbd-connection-session connection)
                                              (nbd-request-offset request) (nbd-request-length request))))
                (capacity-exhausted () (values 12 nil))
                (error (e) (nbd-record-io-error connection e) (values 5 nil)))
            (when errno (nbd-send-reply connection request errno data)))
          (nbd-finish-job connection write-p)
          (setf job nil)))
    (error (e) (nbd-stop-connection connection e))))

(defun nbd-request-errno (session request)
  (let* ((cache (volume-session-cache session))
         (offset (nbd-request-offset request)) (length (nbd-request-length request))
         (type (nbd-request-type request)) (sector (cache-sector-size cache)))
    (cond
      ((not (zerop (nbd-request-flags request))) 22)
      ((member type '(2 3)) (unless (and (zerop offset) (zerop length)) 22))
      ((not (member type '(0 1))) 22)
      ((or (zerop length) (plusp (mod offset sector)) (plusp (mod length sector))) 22)
      ((> (+ offset length) (cache-size cache)) (if (= type 1) 28 22)))))

(defun nbd-drain (stream length)
  (let ((buffer (bytes (min length 65536))))
    (loop while (plusp length) for count = (min length (length buffer)) do
      (let ((position 0))
        (loop while (< position count) do
          (let ((next (read-sequence buffer stream :start position :end count)))
            (when (= next position) (error 'end-of-file :stream stream))
            (setf position next))))
      (decf length count))))

(defun nbd-transmit (connection)
  (let ((stream (nbd-connection-stream connection)) (session (nbd-connection-session connection)))
    (loop
      (let* ((request (decode-layout 'nbd-request (nbd-read-exact stream 28)))
             (kind (nbd-request-type request)) (length (nbd-request-length request))
             (errno (nbd-request-errno session request)))
        ;; Even a rejected WRITE must be bounded before receiving or draining.
        (when (> length +maximum-write-size+)
          (fail 'nbd-protocol-error "NBD request exceeds its buffer budget"))
        (cond
          (errno
           (when (= kind 1) (nbd-drain stream length))
           (nbd-send-reply connection request errno))
          ((= kind 2) (return))
          ((= kind 3)
           (let ((errno (handler-case (progn (session-flush session) 0)
                          (error (e) (nbd-record-io-error connection e) 5))))
             (nbd-send-reply connection request errno)))
          (t
           (let ((write-p (= kind 1)))
             (unless (nbd-reserve-job connection write-p length) (return))
             (nbd-enqueue connection
                          (make-nbd-job :request request :data (when write-p (nbd-read-exact stream length)))
                          write-p))))))))

(defun nbd-serve-connection (server socket)
  (let* ((stream (sock:socket-make-stream socket :input t :output t :element-type '(unsigned-byte 8)
                                               :buffering :none :auto-close t))
         (connection (make-nbd-connection socket stream (nbd-server-session server))))
    (sb-thread:with-mutex ((nbd-server-mutex server))
      (setf (nbd-server-connection server) connection)
      (when (nbd-server-stopped server) (nbd-stop-connection connection)))
    (unwind-protect
         (handler-case
             (when (nbd-negotiate (nbd-server-session server) stream stream
                                  (sb-ext:string-to-octets "ceto" :external-format :utf-8))
               (setf (nbd-connection-workers connection)
                     (loop for write-p in '(t nil) collect
                       (let ((write-p write-p))
                         (sb-thread:make-thread (lambda () (nbd-worker connection write-p))
                                                :name (if write-p "NBD writes" "NBD reads")))))
               (nbd-transmit connection))
           (end-of-file () nil)
           (error (e) (nbd-stop-connection connection e)))
      (nbd-stop-connection connection)
      (dolist (thread (nbd-connection-workers connection)) (sb-thread:join-thread thread))
      (ignore-errors (close stream))
      (sb-thread:with-mutex ((nbd-connection-mutex connection))
        (setf (nbd-connection-writes connection) nil (nbd-connection-reads connection) nil
              (nbd-connection-write-count connection) 0 (nbd-connection-read-count connection) 0
              (nbd-connection-write-bytes connection) 0))
      (sb-thread:with-mutex ((nbd-server-mutex server))
        (setf (nbd-server-connection server) nil (nbd-server-last-connection server) connection)))))

(defun nbd-accept-loop (server)
  (handler-case
      (loop until (nbd-server-stopped server) do
        (let ((socket (sock:socket-accept (nbd-server-socket server))))
          (if (nbd-server-stopped server) (sock:socket-close socket)
              (nbd-serve-connection server socket))))
    (error (e)
      (sb-thread:with-mutex ((nbd-server-mutex server))
        (unless (nbd-server-stopped server) (setf (nbd-server-failure server) (princ-to-string e)))))))

(defun nbd-owned-path-p (server)
  (handler-case
      (let ((stat (sb-posix:lstat (nbd-server-path server))))
        (and (= (sb-posix:stat-dev stat) (nbd-server-device server))
             (= (sb-posix:stat-ino stat) (nbd-server-inode server))))
    (sb-posix:syscall-error () nil)))

(defun start-nbd-server (session path)
  "Serve one session on a private Unix socket, one data connection at a time.
PATH must be absent in an owned directory accessible only to its owner. No
ownership transfer, remote drain, implicit flush, TCP or kernel attachment."
  (sb-thread:with-mutex ((volume-session-mutex session)) (require-active-session session))
  (let* ((path (namestring (merge-pathnames path)))
         (parent (truename (uiop:pathname-directory-pathname path)))
         (stat (sb-posix:stat parent)))
    (unless (and (< (length (sb-ext:string-to-octets path :external-format :utf-8)) 108)
                 (= (sb-posix:stat-uid stat) (sb-posix:getuid))
                 (zerop (logand (sb-posix:stat-mode stat) #o077)))
      (fail 'ownership-conflict "NBD socket needs a short path in an owned private directory"))
    (handler-case (progn (sb-posix:lstat path) (fail 'ownership-conflict "NBD socket path already exists"))
      (sb-posix:syscall-error (e) (unless (= (sb-posix:syscall-errno e) sb-posix:enoent) (error e))))
    (let* ((socket (make-instance 'sock:local-socket :type :stream :protocol 0))
           (server (%make-nbd-server :session session :socket socket :path path)))
      (handler-case
          (progn
            (sock:socket-bind socket path)
            (let ((bound (sb-posix:lstat path)))
              (setf (nbd-server-device server) (sb-posix:stat-dev bound)
                    (nbd-server-inode server) (sb-posix:stat-ino bound)))
            (sb-posix:chmod path #o600)
            (sock:socket-listen socket 1)
            (setf (nbd-server-thread server)
                  (sb-thread:make-thread (lambda () (nbd-accept-loop server)) :name "NBD listener"))
            (sb-thread:with-mutex ((volume-session-mutex session))
              (push server (volume-session-capacity-servers session)))
            server)
        (error (e)
          (ignore-errors (sock:socket-close socket))
          (when (and (nbd-server-inode server) (nbd-owned-path-p server)) (sb-posix:unlink path))
          (error e))))))

(defun stop-nbd-server (server)
  "Stop accepting and disconnect clients; retain the session and dirty cache."
  (let ((connection (sb-thread:with-mutex ((nbd-server-mutex server))
                      (setf (nbd-server-stopped server) t)
                      (nbd-server-connection server))))
    (when connection (nbd-stop-connection connection))
    (ignore-errors (sock:socket-shutdown (nbd-server-socket server) :direction :io))
    (sb-thread:join-thread (nbd-server-thread server))
    (ignore-errors (sock:socket-close (nbd-server-socket server)))
    (when (nbd-owned-path-p server) (sb-posix:unlink (nbd-server-path server))))
  (let ((session (nbd-server-session server)))
    (sb-thread:with-mutex ((volume-session-mutex session))
      (setf (volume-session-capacity-servers session) (remove server (volume-session-capacity-servers session)))))
  server)

(defun notify-nbd-capacity (server)
  "Wake write admission after synchronized capacity policy changes/reclamation."
  (let ((connection (sb-thread:with-mutex ((nbd-server-mutex server)) (nbd-server-connection server))))
    (when connection
      (sb-thread:with-mutex ((nbd-connection-mutex connection))
        (incf (nbd-connection-capacity-generation connection))
        (sb-thread:condition-broadcast (nbd-connection-changed connection)))))
  server)

(defun nbd-server-state (server)
  "Bounded inspection snapshot; never includes request or cache payloads."
  (sb-thread:with-mutex ((nbd-server-mutex server))
    (let ((connection (or (nbd-server-connection server) (nbd-server-last-connection server))))
      (append (list :stopped (nbd-server-stopped server) :failure (nbd-server-failure server)
                    :connected (not (null (nbd-server-connection server))))
              (when connection
                (sb-thread:with-mutex ((nbd-connection-mutex connection))
                  (list :client-failure (nbd-connection-failure connection)
                        :last-io-error (nbd-connection-last-io-error connection)
                        :queued-writes (nbd-connection-write-count connection)
                        :queued-write-bytes (nbd-connection-write-bytes connection)
                        :queued-reads (nbd-connection-read-count connection)
                        :peak-writes (nbd-connection-peak-write-count connection)
                        :peak-write-bytes (nbd-connection-peak-write-bytes connection)
                        :peak-reads (nbd-connection-peak-read-count connection)
                        :waiting-for-capacity (nbd-connection-waiting-for-capacity connection))))))))

(defmethod notify-block-capacity ((server nbd-server)) (notify-nbd-capacity server))
