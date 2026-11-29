"""Servidor Git HTTPS efímero de un solo repositorio para el laboratorio."""
import base64
import hmac
import os
import ssl
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import urlsplit


class GitHandler(BaseHTTPRequestHandler):
    def handle_git(self):
        if not hmac.compare_digest(self.headers.get("Authorization", ""), expected_auth):
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="Flux Lab"')
            self.end_headers()
            return
        url = urlsplit(self.path)
        if url.path not in {
            "/gitops.git/info/refs", "/gitops.git/git-upload-pack", "/gitops.git/git-receive-pack",
        }:
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 <= length <= 8 * 1024 * 1024 or self.headers.get("Transfer-Encoding"):
            self.send_error(413)
            return
        env = os.environ | {
            "GIT_PROJECT_ROOT": str(root),
            "GIT_HTTP_EXPORT_ALL": "1",
            "REMOTE_USER": "flux",
            "REQUEST_METHOD": self.command,
            "PATH_INFO": url.path,
            "QUERY_STRING": url.query,
            "CONTENT_TYPE": self.headers.get("Content-Type", ""),
            "CONTENT_LENGTH": str(length),
            "HTTP_GIT_PROTOCOL": self.headers.get("Git-Protocol", ""),
        }
        result = subprocess.run(
            ["git", "http-backend"], input=self.rfile.read(length),
            env=env, capture_output=True, timeout=30, check=False,
        )
        headers, separator, payload = result.stdout.partition(b"\r\n\r\n")
        if result.returncode or not separator:
            self.send_error(500)
            return
        fields = [line.decode().split(": ", 1) for line in headers.split(b"\r\n")]
        status = next((int(value.split()[0]) for key, value in fields if key == "Status"), 200)
        self.send_response(status)
        for key, value in fields:
            if key.lower() not in {"status", "content-length"}:
                self.send_header(key, value)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    do_GET = handle_git
    do_POST = handle_git


root = Path(sys.argv[1])
gateway = sys.argv[2]
expected_auth = "Basic " + base64.b64encode(
    ("flux:" + (root / "password").read_text().strip()).encode()
).decode()
server = HTTPServer((gateway, 0), GitHandler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(root / "server.pem", root / "server-key.pem")
server.socket = context.wrap_socket(server.socket, server_side=True)
(root / "port").write_text(str(server.server_port))
server.serve_forever()
