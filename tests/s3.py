#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Local HTTP adapter tests. Uses an existing Moto; never touches a real cloud."""
from collections import Counter
from contextlib import closing
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import threading
import time
from urllib.parse import urlsplit
from xml.etree import ElementTree as ET
import uuid

ROOT = Path(__file__).resolve().parents[1]
RUN = ROOT / 'artifacts/s3' / uuid.uuid4().hex
RUN.mkdir(parents=True)
BUCKET = 'ceto-adapter-' + uuid.uuid4().hex
COUNTS = Counter()
LOCK = threading.Lock()
STATE = {'offline': False, 'drop': None, 'hold': None}
ENTERED = threading.Event()
RELEASE = threading.Event()


def moto(method, path, body=b'', headers=None):
    with closing(http.client.HTTPConnection('127.0.0.1', 19000, timeout=10)) as conn:
        conn.request(method, path, body, headers or {'Authorization': 'AWS ceto-lab:fixture'})
        reply = conn.getresponse()
        return reply.status, list(reply.getheaders()), reply.read()


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *_):
        pass

    def reply(self, status, data=b'', headers=(), declared=None):
        self.send_response(status)
        for name, value in headers:
            if name.lower() not in ('content-length', 'connection', 'server', 'date', 'transfer-encoding'):
                self.send_header(name, value)
        self.send_header('Content-Length', str(len(data) if declared is None else declared))
        self.send_header('Connection', 'close')
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True

    def error_reply(self, status, code, message=b'fixture'):
        self.reply(status, b'<Error><Code>' + code.encode() + b'</Code><Message>' + message + b'</Message>'
                   b'<Endpoint>127.0.0.1:19000</Endpoint></Error>')

    def do_POST(self):
        command = self.path.rsplit('/', 1)[-1]
        data = self.rfile.read(int(self.headers.get('Content-Length', '0'))).decode()
        with LOCK:
            if command in ('offline', 'online'):
                STATE['offline'] = command == 'offline'
            elif command == 'drop-next':
                STATE['drop'] = data
            elif command == 'hold':
                STATE['hold'] = data
                ENTERED.clear()
                RELEASE.clear()
            elif command == 'release':
                STATE['hold'] = None
                RELEASE.set()
        if command == 'entered':
            assert ENTERED.wait(10)
        self.reply(200)

    def do_GET(self):
        self.forward()

    def do_PUT(self):
        self.forward()

    def forward(self):
        path = urlsplit(self.path).path
        parts = path.strip('/').split('/', 1)
        assert len(parts) == 2 and parts[0] == BUCKET
        key = parts[1]
        body = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        with LOCK:
            COUNTS[self.command + ' ' + key] += 1
            offline = STATE['offline']
            hold = STATE['hold'] == key
            drop = self.command == 'PUT' and STATE['drop'] == key
            if drop:
                STATE['drop'] = None
        if offline:
            self.error_reply(503, 'ServiceUnavailable')
            return
        if hold and self.command == 'GET':
            ENTERED.set()
            assert RELEASE.wait(10)
        if key == 'fault/short':
            self.reply(200, b'abcd', [('ETag', '"fixture"')], declared=8)
        elif key == 'fault/huge':
            self.reply(200, declared=1073741824)
        elif key == 'fault/redirect':
            self.error_reply(307, 'TemporaryRedirect')
        elif key == 'fault/large-error':
            self.error_reply(500, 'InternalError', b'x' * 65536)
        elif key == 'fault/false-absence':
            self.error_reply(503, 'NoSuchKey')
        elif key == 'fault/false-precondition':
            self.error_reply(503, 'PreconditionFailed')
        elif key == 'fault/slow':
            time.sleep(3)
            self.reply(200, b'123456', [('ETag', '"fixture"')])
        elif key == 'fault/no-etag':
            self.reply(200, b'123456' if self.command == 'GET' else b'')
        elif key == 'fault/range':
            self.reply(200, b'123456', [('ETag', '"fixture"')])
        else:
            status, headers, data = moto(self.command, path, body, dict(self.headers))
            if self.command == 'PUT' and (drop or key == 'fault/lost'):
                assert status == 200
                self.connection.shutdown(socket.SHUT_RDWR)
                self.close_connection = True
            else:
                self.reply(status, data, headers)


def archive_or_clean(success):
    status, _, listing = moto('GET', '/' + BUCKET)
    assert status == 200
    (RUN / 'listing.xml').write_bytes(listing)
    entries = ET.fromstring(listing).findall('.//{*}Contents')
    owned = {operation[4:] for operation in COUNTS if operation.startswith('PUT ')}
    assert all(entry.findtext('{*}Key') in owned for entry in entries), 'Refusing cleanup of an unrecorded key'
    for number, entry in enumerate(entries):
        key = entry.findtext('{*}Key')
        assert key
        if success:
            assert moto('DELETE', f'/{BUCKET}/{key}')[0] == 204
        else:
            status, headers, data = moto('GET', f'/{BUCKET}/{key}')
            assert status == 200
            (RUN / f'object-{number}.bin').write_bytes(data)
            (RUN / f'object-{number}.json').write_text(json.dumps({'key': key, 'headers': headers}, indent=2))
    if success:
        assert moto('DELETE', '/' + BUCKET)[0] == 204


def main():
    # Read-only readiness check; never retry a bucket/object mutation.
    deadline = time.monotonic() + 10
    while True:
        try:
            if moto('GET', '/')[0] == 200:
                break
        except (OSError, http.client.HTTPException):
            pass
        if time.monotonic() >= deadline:
            raise RuntimeError('Start the existing s3mock service first')
        time.sleep(0.1)
    assert moto('PUT', '/' + BUCKET)[0] == 200
    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    fixtures = RUN / 'cache-fixtures'
    fixtures.mkdir()
    env = {**os.environ, 'CETO_S3_ENDPOINT': f'http://127.0.0.1:{server.server_port}',
           'CETO_S3_BUCKET': BUCKET, 'CETO_S3_FIXTURES': str(fixtures) + '/'}
    report = {'bucket': BUCKET, 'passed': False, 'fixtures': str(RUN)}
    success = False
    try:
        with (RUN / 'tests.log').open('wb') as log:
            result = subprocess.run(['sbcl', '--noinform', '--no-sysinit', '--no-userinit', '--disable-debugger',
                                     '--script', 'tests/s3-run.lisp'], cwd=ROOT, env=env,
                                    stdout=log, stderr=subprocess.STDOUT, timeout=120)
        print('\n'.join((RUN / 'tests.log').read_text().splitlines()[-12:]), flush=True)
        assert result.returncode == 0, f'S3 regressions failed: {RUN / "tests.log"}'
        for operation in ['GET fault/redirect', 'GET fault/large-error', 'PUT fault/lost',
                          'GET fault/false-absence', 'PUT fault/false-precondition', 'PUT fault/large-error']:
            assert COUNTS[operation] == 1, (operation, COUNTS)
        success = True
    finally:
        report['requests'] = dict(COUNTS)
        (RUN / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
        RELEASE.set()
        server.shutdown()
        server.server_close()
        archive_or_clean(success)
        report['passed'] = success
        (RUN / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print('PASS: S3 adapter; fixtures retained:', RUN)


if __name__ == '__main__':
    main()
