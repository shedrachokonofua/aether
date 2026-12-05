#!/usr/bin/env python3
"""Controlled localhost HTTP canary proving Nuclei execution end-to-end."""
import http.server
import os
import socketserver


class CanaryHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"metatron-vantage-fixture-canary-ok\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("X-Metatron-Canary", "fixture-marker")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        return


def main():
    host = os.environ.get("METATRON_FIXTURE_BIND", "127.0.0.1")
    port = int(os.environ.get("METATRON_FIXTURE_PORT", "18080"))
    socketserver.TCPServer.allow_reuse_address = True
    with socketserver.TCPServer((host, port), CanaryHandler) as httpd:
        httpd.serve_forever()


if __name__ == "__main__":
    main()
