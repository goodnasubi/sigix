"""Exercise the same static authorization contract on both Sigil runtimes."""

import http.client
import http.server
import json
from pathlib import Path
import queue
import socket
import subprocess
import sys
import tempfile
import threading
import time


class Auth(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.requests.put((self.path, dict(self.headers), body))
        response = b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n1"
        mode = self.server.mode
        if mode == "deny":
            response = b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"
        elif mode == "timeout":
            time.sleep(2)
        elif mode == "malformed":
            response = b"HTTP/1.1 200 OK\r\nBroken header\r\nContent-Length: 1\r\n\r\n1"
        elif mode == "truncated":
            response = response[:-1]
        elif mode == "redirect":
            response = (
                b"HTTP/1.1 302 Found\r\nContent-Length: 0\r\nLocation: "
                + self.server.redirect.encode()
                + b"\r\n\r\n"
            )
        self.connection.sendall(response)

    def log_message(self, *args):
        pass


def unused_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def check(command):
    with (
        tempfile.TemporaryDirectory() as directory,
        http.server.ThreadingHTTPServer(("127.0.0.1", 0), Auth) as auth,
        http.server.ThreadingHTTPServer(("127.0.0.1", 0), Auth) as distractor,
    ):
        root = Path(directory)
        protected = root / "protected"
        protected.mkdir()
        (protected / "private-person.css").write_text("body {}")
        (protected / "index.html").write_text("index")
        public_root = root / "public"
        public_root.mkdir()
        (public_root / "index.html").write_text("index")
        auth.requests = queue.Queue()
        distractor.requests = queue.Queue()
        distractor.mode = "allow"
        target = f"127.0.0.1:{auth.server_port}"
        untrusted = f"127.0.0.1:{distractor.server_port}"
        auth.redirect = f"http://{untrusted}/elsewhere"
        auth.mode = "allow"
        auth_thread = threading.Thread(target=auth.serve_forever, daemon=True)
        auth_thread.start()
        distractor_thread = threading.Thread(target=distractor.serve_forever, daemon=True)
        distractor_thread.start()
        port = unused_port()
        config = root / "config.json"
        config.write_text(json.dumps({
            "listen": f"127.0.0.1:{port}",
            "connect_timeout_ms": 250,
            "read_timeout_ms": 250,
            "routes": [
                {"prefix": "/assets/", "type": "static", "root": str(protected), "static_auth": target},
                {"prefix": "/public/", "type": "static", "root": str(public_root), "cache_control": "max-age=60"},
            ],
        }))
        log_path = root / "server.log"
        with log_path.open("wb") as log:
            proc = subprocess.Popen(
                [*command, f"[--config={config}]"], stdout=log, stderr=subprocess.STDOUT
            )
            try:
                for _ in range(200):
                    try:
                        socket.create_connection(("127.0.0.1", port), timeout=0.1).close()
                        break
                    except OSError:
                        assert proc.poll() is None, log_path.read_text()
                        time.sleep(0.05)
                else:
                    raise AssertionError(f"sigix did not start\n{log_path.read_text()}")

                def request(path, method="GET", **headers):
                    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                    try:
                        conn.request(method, path, headers=headers)
                        reply = conn.getresponse()
                        return reply.status, dict(reply.getheaders()), reply.read()
                    finally:
                        conn.close()

                path = "/assets/private-person.css"
                missing = "/assets/private-missing.css"
                status, headers, body = request(
                    "/assets/%70rivate-person.css?client-query",
                    Host=untrusted, Cookie="client-cookie", Authorization="Bearer client-secret",
                    **{"X-Forwarded-For": "203.0.113.99", "X-Auth-Backend": untrusted},
                )
                assert (status, body) == (200, b"body {}")
                assert headers["cache-control"] == "no-store"
                assert headers["content-type"].startswith("text/css")
                endpoint, sent, payload = auth.requests.get(timeout=1)
                assert endpoint == "/static-auth"
                assert sent == {
                    "Host": target, "Content-Type": "text/plain; charset=utf-8",
                    "Connection": "close", "Content-Length": str(len(path)),
                }, sent
                assert payload == path.encode(), payload
                assert request(path, "HEAD")[::2] == (200, b"")
                conditional = request(path, **{"If-None-Match": headers["etag"]})
                assert conditional[0] == 304 and conditional[1]["cache-control"] == "no-store"
                assert request("/assets/")[::2] == (200, b"index")
                assert [auth.requests.get(timeout=1)[2] for _ in range(3)] == [
                    path.encode(), path.encode(), b"/assets/index.html",
                ]

                assert request("/assets/%2Fprivate-person.css")[::2] == (404, b"Not Found\n")
                assert request(path, "POST", **{"Content-Length": "0"})[::2] == (404, b"Not Found\n")
                allowed_missing = request(missing)
                assert auth.requests.get(timeout=1)[2] == missing.encode()

                for mode in ("deny", "malformed", "truncated", "redirect", "timeout", "stopped"):
                    auth.mode = mode
                    if mode == "stopped":
                        auth.shutdown()
                        auth.server_close()
                    present = request(path, **{"If-None-Match": headers["etag"]})
                    absent = request(missing)
                    assert present == absent == allowed_missing, (mode, present, absent, allowed_missing)
                    assert present[::2] == (404, b"Not Found\n"), (mode, present)
                    assert present[1]["cache-control"] == "no-store"
                    assert "etag" not in present[1] and "last-modified" not in present[1]
                    assert request(path, "HEAD")[::2] == (404, b"")
                    if mode != "stopped":
                        assert [auth.requests.get(timeout=1)[2] for _ in range(3)] == [
                            path.encode(), missing.encode(), path.encode(),
                        ]

                public = request("/public/index.html")
                assert public[::2] == (200, b"index")
                assert public[1]["cache-control"] == "max-age=60"
                assert distractor.requests.empty()
                output = log_path.read_text()
                assert " static-auth 200" in output and " static-auth 404" in output, output
                for secret in ("private-person", "private-missing", "client-query", "client-cookie",
                               "client-secret", "203.0.113.99", target, untrusted):
                    assert secret not in output, (secret, output)
            finally:
                proc.terminate()
                proc.wait(timeout=5)
                auth.shutdown()
                distractor.shutdown()
                auth_thread.join(timeout=5)
                distractor_thread.join(timeout=5)


if __name__ == "__main__":
    check(sys.argv[1:])
    print("Static authorization integration tests passed")
