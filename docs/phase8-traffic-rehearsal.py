#!/usr/bin/env python3
"""Rehearse a read-only cutover with a temporary loopback listener."""

import argparse
from collections import Counter
from hashlib import sha256
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import subprocess
from threading import Thread


STATE = Path.home() / ".local/state/parcial3-dev/security-recovery"
HOST = "catalog.dev.parcial3.test"
ROUTE = "/api/health"
ORIGINAL = f"http://127.0.0.1:80{ROUTE}"
KUBERNETES = f"https://{HOST}:18083{ROUTE}"


def probe(origin):
    command = ["curl", "--silent", "--show-error", "--max-time", "6",
               "--noproxy", "*", "--write-out", "\n%{http_code}"]
    if origin == "kubernetes":
        command += ["--resolve", f"{HOST}:18083:127.0.0.1",
                    "--cacert", str(STATE / "ca.crt"),
                    "--netrc-file", str(STATE / "auth.netrc")]
    response = subprocess.check_output(command + [KUBERNETES if origin == "kubernetes" else ORIGINAL])
    body, status = response.rsplit(b"\n", 1)
    return int(status), body


class ProbeProxy(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != ROUTE:
            self.send_error(404)
            return
        slots = self.server.slots
        origin = "kubernetes" if self.server.request_index % 4 < slots else "original"
        self.server.request_index += 1
        try:
            status, body = self.server.probe_origin(origin)
        except subprocess.CalledProcessError:
            status, body = 502, b'{"status":"upstream_error"}'
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Lab-Origin", origin)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass


def check_health(status, body):
    assert status == 200 and json.loads(body)["status"] == "ok"


def main():
    original_status, original_before = probe("original")
    check_health(original_status, original_before)
    check_health(*probe("kubernetes"))
    with HTTPServer(("127.0.0.1", 0), ProbeProxy) as proxy:
        proxy.probe_origin = probe
        port = proxy.server_port
        server = Thread(target=proxy.serve_forever)
        server.start()
        print(f"Entrada temporal http://127.0.0.1:{port}{ROUTE}")
        try:
            for label, slots in [("base", 0), ("25%", 1), ("50%", 2), ("100%", 4), ("rollback", 0)]:
                proxy.slots = slots
                proxy.request_index = 0
                origins = Counter()
                for _ in range(4):
                    connection = HTTPConnection("127.0.0.1", port, timeout=8)
                    try:
                        connection.request("GET", ROUTE)
                        response = connection.getresponse()
                        check_health(response.status, response.read())
                        origins[response.getheader("X-Lab-Origin")] += 1
                    finally:
                        connection.close()
                assert origins == Counter(original=4 - slots, kubernetes=slots)
                print(f"{label}: original={origins['original']} kubernetes={origins['kubernetes']} HTTP 200=4")
        finally:
            proxy.shutdown()
            server.join()
    original_status, original_after = probe("original")
    check_health(original_status, original_after)
    assert original_after == original_before
    print(f"Original directo antes/después: HTTP 200, SHA-256 {sha256(original_after).hexdigest()}")
    check_health(*probe("kubernetes"))
    print("Kubernetes directo tras rollback: HTTP 200.")


def simulate_failure():
    healthy = b'{"status":"ok"}'
    with HTTPServer(("127.0.0.1", 0), ProbeProxy) as proxy:
        proxy.probe_origin = lambda origin: (
            (503, b'{"status":"unavailable"}')
            if origin == "kubernetes" and proxy.slots == 2 else (200, healthy)
        )
        thread = Thread(target=proxy.serve_forever)
        thread.start()
        try:
            for slots, expected in (
                (0, Counter({("original", 200): 4})),
                (1, Counter({("original", 200): 3, ("kubernetes", 200): 1})),
                (2, Counter({("original", 200): 2, ("kubernetes", 503): 2})),
                (0, Counter({("original", 200): 4})),
            ):
                proxy.slots = slots
                proxy.request_index = 0
                observed = Counter()
                for _ in range(4):
                    connection = HTTPConnection("127.0.0.1", proxy.server_port, timeout=2)
                    try:
                        connection.request("GET", ROUTE)
                        response = connection.getresponse()
                        observed[response.getheader("X-Lab-Origin"), response.status] += 1
                        if response.status == 200:
                            check_health(response.status, response.read())
                        else:
                            response.read()
                    finally:
                        connection.close()
                assert observed == expected, observed
                print(f"{slots * 25}% Kubernetes: {dict(observed)}")
            print("Rollback simulado: cuatro respuestas 200 de la ruta original.")
        finally:
            proxy.shutdown()
            thread.join()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--simulate-failure", action="store_true", help="Use only synthetic upstreams")
    if parser.parse_args().simulate_failure:
        simulate_failure()
    else:
        main()
