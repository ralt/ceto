# SPDX-License-Identifier: GPL-3.0-only
"""Bounded Swank test client shared by admin checks and VM diagnostics."""
from pathlib import Path
import socket

def lisp_string(text):
    return '"' + text.replace('\\', '\\\\').replace('"', '\\"') + '"'


def send(stream, text):
    data = text.encode('utf-8')
    stream.sendall(f'{len(data):06x}'.encode('ascii') + data)


def exact(stream, count):
    data = bytearray()
    while len(data) < count:
        part = stream.recv(count - len(data))
        if not part:
            raise RuntimeError('Swank closed before a complete packet')
        data.extend(part)
    return bytes(data)


def evaluate(stream, expression, request, expected=""):
    send(stream, f'(:emacs-rex (swank:interactive-eval {lisp_string(expression)}) "CL-USER" t {request})')
    for _ in range(32):
        length = int(exact(stream, 6), 16)
        assert 0 < length <= 1048576
        reply = exact(stream, length).decode('utf-8')
        if reply.startswith('(:return '):
            assert reply.rstrip().endswith(f' {request})'), reply
            assert ':ok' in reply and expected in reply, reply
            return reply
        assert not reply.startswith('(:debug '), reply
    raise RuntimeError('No evaluation result within packet budget')


def connect(port):
    stream = socket.create_connection(('127.0.0.1', port), timeout=5)
    secret = Path.home() / '.slime-secret'
    if secret.exists():
        # Respect the operator's existing Swank authentication, without logging it.
        with secret.open() as source:
            send(stream, lisp_string(source.readline().rstrip('\n')))
    return stream
