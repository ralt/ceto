#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise pinned ZS3 in isolation; all HTTP connections stay on localhost."""
import base64
import collections
from contextlib import closing
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import select
import socket
import ssl
import subprocess
import threading
import time
from urllib.parse import urlsplit
import uuid

ROOT = Path(__file__).resolve().parents[2]
RUN = ROOT / 'artifacts/evaluation/zs3-20261204/runs' / uuid.uuid4().hex
RUN.mkdir(parents=True)
BODY = bytes([0, 255, 2, 3, 128, 5])
COUNTS = collections.Counter()
CAPTURED = []
BUCKETS = []


def moto(method, path, body=b'', headers=None):
    with closing(http.client.HTTPConnection('127.0.0.1', 19000, timeout=10)) as conn:
        conn.request(method, path, body, headers or {'Authorization': 'AWS ceto-lab:local-evaluation'})
        reply = conn.getresponse()
        return reply.status, reply.getheaders(), reply.read()


class Quiet(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *_):
        pass

    def reply(self, status, data, headers=()):
        self.send_response(status)
        for name, value in headers:
            if name.lower() not in ('content-length', 'connection', 'server', 'date', 'transfer-encoding'):
                self.send_header(name, value)
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True


class TLS(Quiet):
    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
            pass  # Expected while testing rejected TLS handshakes.

    def do_GET(self):
        self.reply(200, BODY, [('ETag', '"fixture"')])


class Proxy(Quiet):
    def do_CONNECT(self):
        peer = socket.create_connection(('127.0.0.1', TLS_SERVER.server_port), timeout=10)
        self.send_response(200)
        self.end_headers()
        self.wfile.flush()
        try:
            sockets = [self.connection, peer]
            while True:
                ready, _, _ = select.select(sockets, [], [], 10)
                if not ready:
                    return
                for src in ready:
                    data = src.recv(65536)
                    if not data:
                        return
                    (peer if src is self.connection else self.connection).sendall(data)
        except (ConnectionError, OSError):
            pass
        finally:
            peer.close()
            self.close_connection = True

    def do_GET(self):
        self.forward()

    def do_PUT(self):
        self.forward()

    def forward(self):
        path = urlsplit(self.path).path
        name = path.rsplit('/', 1)[-1]
        count_key = self.command + ' ' + path
        COUNTS[count_key] += 1
        body = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        CAPTURED.append({'method': self.command, 'url': self.path,
                         'headers': dict(self.headers), 'body': base64.b64encode(body).decode()})
        if self.command == 'GET' and name in ('short', 'huge'):
            self.send_response(200)
            self.send_header('Content-Length', str(8 if name == 'short' else 1073741824))
            self.send_header('Connection', 'close')
            self.end_headers()
            self.wfile.write(b'abcd' if name == 'short' else b'')
            self.close_connection = True
            return
        if self.command == 'GET' and name == 'slow':
            time.sleep(3)
            try:
                self.reply(200, BODY)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        if self.command == 'PUT' and name == 'large-error':
            self.reply(500, b'<Error><Code>InternalError</Code><Message>' + b'x' * 65536 + b'</Message></Error>')
            return
        if self.command == 'PUT' and name in ('retry-default', 'retry-off'):
            self.reply(500, b'<Error><Code>InternalError</Code><Message>fixture</Message></Error>')
            return
        status, headers, data = moto(self.command, path, body, dict(self.headers))
        if self.command == 'PUT' and name == 'lost':
            assert status == 200
            self.connection.shutdown(socket.SHUT_RDWR)
            self.close_connection = True
            return
        if self.command == 'PUT' and name == 'commit-then-500' and COUNTS[count_key] == 1:
            assert status == 200
            self.reply(500, b'<Error><Code>InternalError</Code><Message>committed</Message></Error>')
            return
        self.reply(status, data, headers)


def start(server):
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server


def main():
    global TLS_SERVER
    subprocess.run(['python3', 'evaluations/zs3/prepare.py'], cwd=ROOT, check=True)
    cert, key = RUN / 'cert.pem', RUN / 'key.pem'
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2',
                    '-subj', '/CN=s3.amazonaws.com', '-addext', 'subjectAltName=DNS:s3.amazonaws.com',
                    '-keyout', str(key), '-out', str(cert)], check=True, capture_output=True)
    key.chmod(0o600)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    TLS_SERVER = ThreadingHTTPServer(('127.0.0.1', 0), TLS)
    TLS_SERVER.socket = context.wrap_socket(TLS_SERVER.socket, server_side=True)
    proxy = ThreadingHTTPServer(('127.0.0.1', 0), Proxy)
    start(TLS_SERVER)
    start(proxy)
    report = {'pin': 'afa0ad9f0f3d16facb07ae00a7f2271ba4a9f073', 'run': str(RUN), 'results': {}}
    success = False
    try:
        for mode in ('baseline', 'patched'):
            bucket = 'ceto-zs3-' + uuid.uuid4().hex
            BUCKETS.append(bucket)
            status, _, _ = moto('PUT', '/' + bucket)
            assert status == 200
            log = RUN / (mode + '.log')
            with log.open('wb') as output:
                result = subprocess.run(
                    ['sbcl', '--noinform', '--no-sysinit', '--no-userinit', '--disable-debugger',
                     '--script', 'evaluations/zs3/worker.lisp', mode, str(proxy.server_port), bucket,
                     str(RUN), str(TLS_SERVER.server_port), str(cert)], cwd=ROOT,
                    env={**os.environ, 'XDG_CACHE_HOME': str(ROOT / 'artifacts/evaluation/zs3-20261204/cache')},
                    stdout=output, stderr=subprocess.STDOUT, timeout=90)
            findings = [line for line in log.read_text().splitlines() if line.startswith('RESULT ')]
            report['results'][mode] = findings
            (RUN / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
            print('\n'.join(findings), flush=True)
            assert result.returncode == 0, f'{mode} failed: {log}'
            if mode == 'patched':
                assert COUNTS['PUT /' + bucket + '/retry-off'] == 1
                assert COUNTS['PUT /' + bucket + '/retry-default'] == 4
                assert COUNTS['PUT /' + bucket + '/lost'] == 1
                assert COUNTS['PUT /' + bucket + '/commit-then-500'] == 2
        reference = subprocess.run(
            ['docker', 'compose', 'exec', '-T', 's3mock', 'python', '-c',
             (ROOT / 'evaluations/zs3/verify-signatures.py').read_text()],
            input=json.dumps(CAPTURED), capture_output=True, text=True, timeout=30, cwd=ROOT)
        (RUN / 'signatures.log').write_text(reference.stdout + reference.stderr)
        assert reference.returncode == 0, 'Signature comparison failed; see signatures.log'
        report['signatures'] = json.loads(reference.stdout)
        report['counts'] = dict(COUNTS)
        (RUN / 'requests.json').write_text(json.dumps(CAPTURED, indent=2) + '\n')
        report['passed'] = True
        success = True
    finally:
        (RUN / 'requests.json').write_text(json.dumps(CAPTURED, indent=2) + '\n')
        report['buckets'] = BUCKETS
        report['counts'] = dict(COUNTS)
        # Preserve remote fixtures on failure; remove only known keys on success.
        (RUN / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
        if success:
            for bucket in BUCKETS:
                for name in ('ordinary', 'cas', 'lost', 'commit-then-500', 'path-style', 'race'):
                    status, _, _ = moto('DELETE', f'/{bucket}/{name}')
                    assert status == 204
                assert moto('DELETE', '/' + bucket)[0] == 204
            report['remote_fixtures_cleaned'] = True
        (RUN / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
        proxy.shutdown()
        TLS_SERVER.shutdown()
        proxy.server_close()
        TLS_SERVER.server_close()
    print('Evaluation receipts:', RUN, flush=True)


if __name__ == '__main__':
    main()
