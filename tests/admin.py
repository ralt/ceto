#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise the actual Swank listener without an Emacs or client-library dependency."""
import json
import os
from pathlib import Path
import selectors
import socket
import subprocess
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / 'artifacts' / 'admin' / uuid.uuid4().hex
FIXTURES.mkdir(parents=True)
REPORT = {'passed': False, 'cases': []}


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


def evaluate(stream, expression, request, expected):
    send(stream, f'(:emacs-rex (swank:interactive-eval {lisp_string(expression)}) "CL-USER" t {request})')
    for _ in range(32):
        length = int(exact(stream, 6), 16)
        assert 0 < length <= 1048576
        reply = exact(stream, length).decode('utf-8')
        if reply.startswith('(:return '):
            assert reply.rstrip().endswith(f' {request})'), reply
            assert ':ok' in reply and expected in reply, reply
            return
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


with (FIXTURES / 'worker.log').open('wb') as log:
    child = subprocess.Popen(['sbcl', '--noinform', '--no-sysinit', '--no-userinit',
                              '--disable-debugger', '--script', 'tests/admin-worker.lisp'],
                             cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log)
    pending = bytearray()

    def line(prefix):
        deadline = time.monotonic() + 60
        with selectors.DefaultSelector() as selector:
            selector.register(child.stdout, selectors.EVENT_READ)
            while True:
                while b'\n' in pending:
                    raw, _, remainder = pending.partition(b'\n')
                    pending[:] = remainder
                    text = raw.decode('utf-8')
                    if text.startswith(prefix):
                        return text
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not selector.select(remaining):
                    raise TimeoutError(f'No {prefix}; see {FIXTURES}')
                data = os.read(child.stdout.fileno(), 4096)
                if not data:
                    raise RuntimeError(f'Worker exited; see {FIXTURES}')
                pending.extend(data)
                assert len(pending) <= 1048576

    def command(text):
        child.stdin.write((text + '\n').encode('ascii'))
        child.stdin.flush()

    try:
        port = int(line('READY ').split()[1])
        REPORT['cases'].append('loopback binding, duplicate rejection and 20 immediate start/stop cycles')
        with connect(port) as first:
            evaluate(first, '(defparameter *ceto-admin-test-value* 42)', 1, '*CETO-ADMIN-TEST-VALUE*')
            evaluate(first, '*ceto-admin-test-value*', 2, '42')
            evaluate(first, '(getf (ceto:swank-server-state) :listening)', 3, 'T')
            evaluate(first, '(getf (ceto:statistics-snapshot (ceto::make-statistics)) :operations)',
                     7, ':READ')
            evaluate(first, '(fboundp (find-symbol "CREATE-REPL" :swank-repl))', 8, 'FUNCTION')
        with connect(port) as second:
            evaluate(second, '(incf *ceto-admin-test-value*)', 4, '43')
            command('STOP')
            line('STOPPED')
            # Stopping the listener preserves the currently attached inspector.
            evaluate(second, '(+ *ceto-admin-test-value* 1)', 5, '44')
            try:
                unexpected = socket.create_connection(('127.0.0.1', port), timeout=2)
            except ConnectionRefusedError:
                pass
            else:
                unexpected.close()
                raise AssertionError('Stopped listener still accepts connections')
        REPORT['cases'].append('live evaluation, state inspection and reconnect retain the same Lisp image')
        REPORT['cases'].append('listener stop rejects new clients and preserves an existing connection')
        command(f'START {port}')
        assert int(line('READY ').split()[1]) == port
        with connect(port) as third:
            evaluate(third, '*ceto-admin-test-value*', 6, '43')
        command('QUIT')
        child.wait(timeout=10)
        assert child.returncode == 0
        REPORT['cases'].append('same-port restart retains live state and exits cleanly')
        REPORT['passed'] = True
        print(f'PASS: Swank administration; fixtures retained: {FIXTURES}')
    finally:
        if child.poll() is None:
            child.kill()
            child.wait(timeout=10)
        child.stdin.close()
        child.stdout.close()
        (FIXTURES / 'report.json').write_text(json.dumps(REPORT, indent=2) + '\n')
