# SPDX-License-Identifier: GPL-3.0-only
"""Shared HTTP fixture mechanics; provider contracts stay in their harnesses."""
from http.server import BaseHTTPRequestHandler


class FixtureHandler(BaseHTTPRequestHandler):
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
