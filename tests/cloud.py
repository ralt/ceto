#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Azure/Azurite and GCS/fake-gcs-server conformance with transport faults."""
from collections import Counter
from contextlib import closing
import argparse
import base64
import http.client
from http.server import ThreadingHTTPServer
from http_fixture import FixtureHandler
import json
import os
from pathlib import Path
import socket
import selectors
import ssl
import subprocess
import threading
import time
from urllib.parse import parse_qs, quote, unquote, urlsplit
import uuid

ROOT = Path(__file__).resolve().parents[1]
RUN = ROOT / 'artifacts' / 'cloud' / uuid.uuid4().hex
RUN.mkdir(parents=True)
AZURE_ADMIN = '''
import base64,json,sys
from azure.storage.blob import BlobServiceClient
args=json.load(sys.stdin)
client=BlobServiceClient('http://azurite:10000/ceto',credential={'account_name':'ceto','account_key':'b2JqZWN0YmQtbGFiLXN0b3JhZ2Uta2V5LWRldmVsb3BtZW50LW9ubHk='})
container=client.get_container_client(args['namespace'])
if args['action']=='create':
 container.create_container()
 print('{}')
else:
 names=[entry.name for entry in container.list_blobs()]
 assert set(names)<=set(args['owned']), 'Refusing cleanup of unrecorded objects'
 output={}
 for name in names:
  blob=container.get_blob_client(name)
  if args['success']: blob.delete_blob()
  else: output[name]=base64.b64encode(blob.download_blob().readall()).decode()
 if args['success']: container.delete_container()
 print(json.dumps(output))
'''


def azure_admin(action, namespace, owned=(), success=False):
    result = subprocess.run(['docker', 'compose', 'exec', '-T', 's3mock', 'python', '-c', AZURE_ADMIN],
                            cwd=ROOT, input=json.dumps(dict(action=action, namespace=namespace,
                                                          owned=list(owned), success=success)),
                            text=True, capture_output=True, timeout=30)
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)


def backend(provider, method, path, body=b'', headers=None):
    port = 11000 if provider == 'azure' else 14443
    cleaned = {k: v for k, v in (headers or {}).items() if k.lower() not in ('host', 'connection')}
    with closing(http.client.HTTPConnection('127.0.0.1', port, timeout=10)) as conn:
        conn.request(method, path, body, cleaned)
        response = conn.getresponse()
        return response.status, list(response.getheaders()), response.read()


class Context:
    def __init__(self, provider):
        self.provider = provider
        self.namespace = 'ceto-adapter-' + uuid.uuid4().hex
        self.directory = RUN / provider
        self.directory.mkdir()
        self.counts = Counter()
        self.lock = threading.Lock()
        self.offline = False
        self.drop = self.hold = None
        self.entered = threading.Event()
        self.release = threading.Event()
        self.records = []
        self.bucket_status = 200

    def key(self, method, target):
        uri = urlsplit(target)
        if self.provider == 'azure':
            prefix = '/ceto/' + self.namespace + '/'
            assert uri.path.startswith(prefix), uri.path
            return uri.path[len(prefix):]
        if uri.path.startswith('/upload/'):
            assert uri.path == f'/upload/storage/v1/b/{self.namespace}/o', uri.path
            return parse_qs(uri.query)['name'][0]
        prefix = f'/storage/v1/b/{self.namespace}/o/'
        if uri.path.startswith(prefix):
            return unquote(uri.path[len(prefix):])
        assert method == 'GET' and uri.path == f'/storage/v1/b/{self.namespace}', uri.path
        return ':bucket'

    def create(self):
        if self.provider == 'azure':
            azure_admin('create', self.namespace)
        else:
            status, _, _ = backend('gcs', 'POST', '/storage/v1/b',
                                    json.dumps({'name': self.namespace}).encode(), {'Content-Type': 'application/json'})
            assert status == 200

    def archive_or_clean(self, success):
        owned = {entry[4:] for entry in self.counts if entry.startswith('PUT ')}
        if self.provider == 'azure':
            objects = azure_admin('finish', self.namespace, owned, success)
        else:
            status, _, body = backend('gcs', 'GET', f'/storage/v1/b/{self.namespace}/o')
            assert status == 200
            listing = json.loads(body)
            (self.directory / 'listing.json').write_bytes(body)
            names = [entry['name'] for entry in listing.get('items', [])]
            assert set(names) <= owned, 'Refusing cleanup of unrecorded objects'
            objects = {}
            for name in names:
                path = f'/storage/v1/b/{self.namespace}/o/{quote(name, safe="")}'
                if success:
                    assert backend('gcs', 'DELETE', path)[0] in (200, 204)
                else:
                    status, _, data = backend('gcs', 'GET', path + '?alt=media')
                    assert status == 200
                    objects[name] = base64.b64encode(data).decode()
            if success:
                assert backend('gcs', 'DELETE', f'/storage/v1/b/{self.namespace}')[0] in (200, 204)
        for number, (name, data) in enumerate(objects.items()):
            (self.directory / f'object-{number}.bin').write_bytes(base64.b64decode(data))
            (self.directory / f'object-{number}.json').write_text(json.dumps({'key': name}))


def make_handler(context):
    class Handler(FixtureHandler):
        def version_headers(self, wrong=False):
            if context.provider == 'azure':
                return [('ETag', '"wrong"' if wrong else '"fixture"')]
            return [('x-goog-generation', '6' if wrong else '5')]

        def do_POST(self):
            if self.path.startswith('/__control/'):
                command = self.path.rsplit('/', 1)[-1]
                data = self.rfile.read(int(self.headers.get('Content-Length', '0'))).decode()
                with context.lock:
                    if command == 'bucket-status':
                        context.bucket_status = int(data)
                    elif command in ('offline', 'online'):
                        context.offline = command == 'offline'
                    elif command == 'drop-next':
                        context.drop = data
                    elif command == 'hold':
                        context.hold = data
                        context.entered.clear()
                        context.release.clear()
                    elif command == 'release':
                        context.hold = None
                        context.release.set()
                if command == 'entered':
                    assert context.entered.wait(10)
                self.reply(200)
            else:
                self.forward()

        def do_GET(self):
            self.forward()

        def do_PUT(self):
            self.forward()

        def forward(self):
            key = context.key(self.command, self.path)
            operation = 'PUT' if self.command in ('PUT', 'POST') else 'GET'
            body = self.rfile.read(int(self.headers.get('Content-Length', '0')))
            assert len(body) <= 16777216
            with context.lock:
                context.counts[operation + ' ' + key] += 1
                context.records.append({'method': self.command, 'target': self.path,
                                        'range': self.headers.get('Range'),
                                        'if-match': self.headers.get('If-Match'),
                                        'if-none-match': self.headers.get('If-None-Match')})
                offline = context.offline
                hold = context.hold == key
                drop = operation == 'PUT' and context.drop == key
                if drop:
                    context.drop = None
            if offline:
                self.reply(503)
                return
            if hold and operation == 'GET':
                context.entered.set()
                assert context.release.wait(10)
            if key == ':bucket' and context.bucket_status != 200:
                self.reply(context.bucket_status)
            elif key == 'fault/short':
                self.reply(200, b'abcd', self.version_headers(), declared=8)
            elif key == 'fault/huge':
                self.reply(200, declared=1073741824)
            elif key == 'fault/redirect':
                self.reply(307, headers=[('Location', self.path.replace('redirect', 'redirected'))])
            elif key == 'fault/large-error':
                self.reply(503, b'x' * 65536)
            elif key == 'fault/false-absence':
                self.reply(503, b'Not Found', [('x-ms-error-code', 'BlobNotFound')])
            elif key == 'fault/slow':
                time.sleep(3)
                self.reply(200, bytes([7]) * 6, self.version_headers())
            elif key == 'fault/encoded':
                self.reply(200, bytes([7]) * 6, self.version_headers() + [('Content-Encoding', 'gzip')])
            elif key in ('fault/unknown-length', 'fault/broken-chunk', 'fault/chunked', 'fault/large-chunk'):
                self.send_response(200)
                for name, value in self.version_headers():
                    self.send_header(name, value)
                if key != 'fault/unknown-length':
                    self.send_header('Transfer-Encoding', 'chunked')
                self.send_header('Connection', 'close')
                self.end_headers()
                if key == 'fault/chunked':
                    self.wfile.write(b'6\r\n' + bytes([7]) * 6 + b'\r\n0\r\n\r\n')
                elif key == 'fault/large-chunk':
                    try:
                        self.wfile.write(b'10000\r\n' + b'x' * 65536 + b'\r\n0\r\n\r\n')
                    except (BrokenPipeError, ConnectionResetError):
                        pass
                elif key == 'fault/broken-chunk':
                    self.wfile.write(b'8\r\nabcd')
                else:
                    self.wfile.write(b'abcd')
                self.close_connection = True
            elif key == 'fault/no-version':
                self.reply(200 if operation == 'GET' or context.provider == 'gcs' else 201,
                           bytes([7]) * 6 if operation == 'GET' else b'{}')
            elif key == 'fault/ignored-range':
                self.reply(200, bytes([7]) * 6, self.version_headers())
            elif key in ('fault/wrong-range', 'fault/wrong-version'):
                self.reply(206, bytes([7]) * 6, self.version_headers(key == 'fault/wrong-version') +
                           [('Content-Range', 'bytes 1-6/7' if key == 'fault/wrong-range' else 'bytes 0-5/6')])
            elif key == 'fault/precondition':
                self.reply(412)
            elif key.startswith('fault/') and context.provider == 'gcs' and key.rsplit('/', 1)[1] in (
                    'duplicate-generation', 'wrong-identity', 'deep-json', 'trailing-json'):
                metadata = json.dumps({'bucket': context.namespace, 'name': key, 'generation': '5'})
                if key.endswith('duplicate-generation'):
                    metadata = metadata[:-1] + ', "generation":"6"}'
                elif key.endswith('wrong-identity'):
                    metadata = metadata.replace(context.namespace, 'wrong-bucket')
                elif key.endswith('deep-json'):
                    metadata = '[' * 40 + '0' + ']' * 40
                elif key.endswith('trailing-json'):
                    metadata += '{}'
                self.reply(200, metadata.encode())
            else:
                status, headers, data = backend(context.provider, self.command, self.path, body, dict(self.headers))
                if operation == 'PUT' and (drop or key == 'fault/lost'):
                    assert status in (200, 201)
                    self.connection.shutdown(socket.SHUT_RDWR)
                    self.close_connection = True
                else:
                    self.reply(status, data, headers)
    return Handler


CRASH_POINTS = ('chunk-prepared', 'chunk-object-replaced', 'chunk-catalog-synced',
                'cache-range-published', 'chunk-pending-removed', 'prepared-newer-write')


def chunk_crash_cases(context, env, points=CRASH_POINTS):
    results = []
    for point in points:
        directory = context.directory / point
        directory.mkdir()
        def command(mode):
            return ['sbcl', '--noinform', '--no-sysinit', '--no-userinit', '--disable-debugger',
                    '--script', 'tests/chunk-worker.lisp', mode, str(directory) + '/', point]
        def run(mode):
            result = subprocess.run(command(mode), cwd=ROOT, env=env, capture_output=True, timeout=60)
            (directory / (mode + '.log')).write_bytes(result.stdout + result.stderr)
            assert result.returncode == 0, directory
            return result.stdout
        run('prepare')
        with (directory / 'killed-stderr.log').open('wb') as log:
            child = subprocess.Popen(command('interrupt'), cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=log)
            try:
                output = bytearray()
                with selectors.DefaultSelector() as selector:
                    selector.register(child.stdout, selectors.EVENT_READ)
                    deadline = time.monotonic() + 60
                    while b'READY\n' not in output:
                        remaining = deadline - time.monotonic()
                        assert remaining > 0 and selector.select(remaining), directory
                        chunk = os.read(child.stdout.fileno(), 4096)
                        assert chunk, directory
                        output.extend(chunk)
                (directory / 'killed-stdout.log').write_bytes(output)
            finally:
                child.kill()
                child.wait(timeout=10)
                child.stdout.close()
            assert child.returncode == -9
        assert b'VERIFIED' in run('verify')
        results.append({'point': point, 'passed': True})
    return results


def run(provider, certificate, private_key, crash_points=CRASH_POINTS):
    context = Context(provider)
    context.create()
    server = ThreadingHTTPServer(('127.0.0.1', 0), make_handler(context))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    tls = ThreadingHTTPServer(('127.0.0.1', 0), make_handler(context))
    ssl_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ssl_context.load_cert_chain(certificate, private_key)
    tls.socket = ssl_context.wrap_socket(tls.socket, server_side=True)
    threading.Thread(target=tls.serve_forever, daemon=True).start()
    fixtures = context.directory / 'cache-fixtures'
    fixtures.mkdir()
    env = {**os.environ, 'CETO_CLOUD_PROVIDER': provider, 'CETO_CLOUD_NAMESPACE': context.namespace,
           'CETO_CLOUD_ENDPOINT': f'http://127.0.0.1:{server.server_port}',
           'CETO_CLOUD_FIXTURES': str(fixtures) + '/',
           'CETO_CLOUD_TLS_ENDPOINT': f'https://localhost:{tls.server_port}',
           'CETO_CLOUD_TLS_WRONG_HOST': f'https://127.0.0.1:{tls.server_port}',
           'CETO_CLOUD_CA_FILE': str(certificate)}
    report = {'namespace': context.namespace, 'passed': False, 'provider': provider}
    success = False
    try:
        with (context.directory / 'tests.log').open('wb') as log:
            result = subprocess.run(['sbcl', '--noinform', '--no-sysinit', '--no-userinit', '--disable-debugger',
                                     '--script', 'tests/cloud-run.lisp'], cwd=ROOT, env=env,
                                    stdout=log, stderr=subprocess.STDOUT, timeout=180)
        print('\n'.join((context.directory / 'tests.log').read_text().splitlines()[-15:]), flush=True)
        assert result.returncode == 0, context.directory / 'tests.log'
        for entry in ('GET fault/redirect', 'GET fault/huge', 'GET fault/false-absence', 'PUT fault/lost'):
            assert context.counts[entry] == 1, (entry, context.counts)
        assert context.counts['PUT race'] == 8
        assert context.counts['GET held'] == 1
        report['chunk-crashes'] = chunk_crash_cases(context, env, crash_points)
        success = True
    finally:
        report['requests'] = dict(context.counts)
        (context.directory / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
        (context.directory / 'requests.json').write_text(json.dumps(context.records, indent=2) + '\n')
        context.release.set()
        server.shutdown()
        server.server_close()
        tls.shutdown()
        tls.server_close()
        context.archive_or_clean(success)
        report['passed'] = success
        (context.directory / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(f'PASS: {provider}; fixtures retained: {context.directory}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--provider', action='append', choices=('azure', 'gcs'),
                        help='Limit to selected providers; defaults to both')
    parser.add_argument('--crash-point', action='append', choices=CRASH_POINTS,
                        help='Limit SIGKILL cases; adapter checks still run')
    args = parser.parse_args()
    certificate = RUN / 'certificate.pem'
    private_key = RUN / 'private-key.pem'
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2',
                    '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost',
                    '-keyout', str(private_key), '-out', str(certificate)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for provider in args.provider or ('azure', 'gcs'):
        run(provider, certificate, private_key, args.crash_point or CRASH_POINTS)
