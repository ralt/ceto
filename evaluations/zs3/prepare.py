#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Build a reviewable, local-only ZS3 extension. Never edits installed sources."""
from pathlib import Path
import difflib
import shutil

ROOT = Path(__file__).resolve().parents[2]
PIN = 'afa0ad9f0f3d16facb07ae00a7f2271ba4a9f073'
SOURCE = ROOT / f'artifacts/evaluation/.zs3-env/.qlot/dists/zs3/software/zs3-{PIN}'
TARGET = ROOT / 'artifacts/evaluation/.zs3-patched'
RECEIPTS = ROOT / 'artifacts/evaluation/zs3-20261204'


def replace(text, old, new):
    assert text.count(old) == 1, (old, text.count(old))
    return text.replace(old, new)


def main():
    TARGET.mkdir(exist_ok=True)
    for path in SOURCE.iterdir():
        if path.is_file():
            shutil.copyfile(path, TARGET / path.name)
    patch = []
    for name in ['package.lisp', 'request.lisp', 'response.lisp', 'interface.lisp']:
        original = (SOURCE / name).read_text()
        text = original
        if name == 'package.lisp':
            text = replace(text, '(:export #:*use-ssl*', '''(:export #:*follow-redirects* #:*path-style* #:*ssl-verify* #:*ssl-ca-file*
           #:*connection-timeout* #:*maximum-response-size*
           #:*use-ssl*''')
        elif name == 'request.lisp':
            text = replace(text, '(defvar *use-ssl* nil)', '''(defvar *use-ssl* nil)
(defvar *path-style* nil)
(defvar *ssl-verify* :required)
(defvar *ssl-ca-file* nil)
(defvar *connection-timeout* 20)''')
            text = replace(text, '''(when (and (bucket request)
                   (string= (endpoint request)
                            (region-endpoint (region request))))''', '''(when (and (bucket request)
                   (or *path-style*
                       (string= (endpoint request)
                                (region-endpoint (region request)))))''')
            text = replace(text, ':redirect nil\n                                :want-stream', ''':redirect nil
                                :verify *ssl-verify*
                                :ca-file *ssl-ca-file*
                                :connection-timeout *connection-timeout*
                                :want-stream''')
        elif name == 'response.lisp':
            text = replace(text, '(defvar *backoff* (cons 3 100)', '(defvar *follow-redirects* t)\n\n(defvar *backoff* (cons 3 100)')
            for condition_type in ['temporary-redirect', 'authorization-header-malformed', 'permanent-redirect']:
                text = replace(text, '(' + condition_type + ' (condition)\n', '(' + condition_type + ' (condition)\n          (unless *follow-redirects* (error condition))\n')
            text = replace(text, '''                         body-stream
                         keep-stream''', '''                         body-stream
                         handoff-stream
                         keep-stream''')
            text = replace(text, '''      (if (and keep-stream (not must-close))''', '''      (if handoff-stream
          (progn
            (when (eq *keep-alive-stream* stream) (setf *keep-alive-stream* nil))
            (handler-case (funcall handler response)
              (error (condition) (ignore-errors (close stream)) (error condition))))
          (if (and keep-stream (not must-close))''')
            text = replace(text, '(funcall handler response))))))', '(funcall handler response)))))))')
            text = replace(text, '''&key body-stream
                         (keep-stream''', '''&key body-stream handoff-stream
                         (keep-stream''')
            text = replace(text, ''':body-stream body-stream
                                            :handler''', ''':body-stream body-stream
                                            :handoff-stream handoff-stream
                                            :handler''')
        elif name == 'interface.lisp':
            start = text.index('(defun vector-writer-handler')
            end = text.index('(defun make-string-writer-handler', start)
            text = text[:start] + '''(defvar *maximum-response-size* nil)

(defun checked-response-length (response)
  (let ((size (if (= (http-code response) 204) 0 (content-length response))))
    (unless (and (<= 0 size)
                 (or (null *maximum-response-size*) (<= size *maximum-response-size*)))
      (error "S3 response exceeds configured buffer limit"))
    size))

(defun read-response-octets (response)
  (let* ((size (checked-response-length response))
         (buffer (make-octet-vector size)) (input (body response)) (position 0))
    (loop while (< position size) do
      (let ((next (read-sequence buffer input :start position)))
        (when (= next position) (error 'end-of-file :stream input))
        (setf position next)))
    buffer))

(defmethod send :around ((request request) &key want-stream stream)
  ;; Optional cap applies before XML/error buffering as well as successful GETs.
  ;; Unknown-length responses fail closed when a cap is configured.
  (if (null *maximum-response-size*)
      (call-next-method)
      (multiple-value-bind (input code headers uri response-stream must-close phrase)
          (call-next-method request :want-stream t :stream stream)
        (handler-case
            (let ((response (make-instance 'response :body input :http-code code :http-headers headers)))
              (checked-response-length response)
              (values (if want-stream input (read-response-octets response))
                      code headers uri response-stream must-close phrase))
          (error (condition)
            (ignore-errors (close response-stream))
            (error condition))))))

(defun vector-writer-handler (response)
  (check-request-success response)
  (setf (body response) (read-response-octets response))
  response)

(defun stream-identity-handler (response)
  (check-request-success response)
  (checked-response-length response)
  response)

''' + text[end:]
            text = replace(text, '(defun get-object (bucket key &key',
                           '(defun get-object (bucket key &key signal-precondition-failed')
            text = replace(text, '(precondition-failed (c)\n',
                           '(precondition-failed (c)\n            (when signal-precondition-failed (error c))\n')
            text = replace(text, ''':body-stream t
                                            :handler handler''', ''':body-stream t
                                            :handoff-stream (eql output :stream)
                                            :handler handler''')
            text = replace(text, '''(defun put-object (object bucket key &key
                                       access-policy''', '''(defun put-object (object bucket key &key
                                       when-etag-matches unless-etag-matches
                                       access-policy''')
            text = replace(text, ''':cache-control cache-control
                                    :content-encoding''', ''':if-match when-etag-matches
                                    :if-none-match unless-etag-matches
                                    :cache-control cache-control
                                    :content-encoding''')
            text = replace(text, '''(defun put-vector (vector bucket key &key
                   start end''', '''(defun put-vector (vector bucket key &key
                   when-etag-matches unless-etag-matches
                   start end''')
            text = replace(text, '''  (put-object vector bucket key
              :access-policy''', '''  (put-object vector bucket key
              :when-etag-matches when-etag-matches
              :unless-etag-matches unless-etag-matches
              :access-policy''')
        (TARGET / name).write_text(text)
        patch.extend(difflib.unified_diff(original.splitlines(True), text.splitlines(True),
                                         fromfile='a/' + name, tofile='b/' + name))
    (ROOT / 'patches/zs3.patch').write_text(''.join(patch))
    print(TARGET)


if __name__ == '__main__':
    main()
