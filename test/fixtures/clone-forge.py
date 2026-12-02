"""A loopback HTTPS forge with anonymous dumb and authenticated smart HTTP."""

import functools
import http.server
import os
import pathlib
import ssl
import subprocess
import sys
import urllib.parse


class Forge(http.server.SimpleHTTPRequestHandler):
    def private(self):
        if self.headers.get("Authorization") != "Basic b3duZXI6Z2xwYXQtZml4dHVyZV90b2tlbg==":
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="fake forge"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        path = urllib.parse.urlsplit(self.path)
        length = self.headers.get("Content-Length", "0")
        env = dict(os.environ, GIT_PROJECT_ROOT=self.directory, GIT_HTTP_EXPORT_ALL="1",
                   REQUEST_METHOD=self.command, PATH_INFO=path.path.replace("/private.git/", "/public.git/", 1),
                   QUERY_STRING=path.query, CONTENT_TYPE=self.headers.get("Content-Type", ""),
                   CONTENT_LENGTH=length, HTTP_GIT_PROTOCOL=self.headers.get("Git-Protocol", ""))
        response = subprocess.run(["git", "http-backend"], env=env,
                                  input=self.rfile.read(int(length)), capture_output=True, check=True).stdout
        headers, body = response.split(b"\r\n\r\n", 1)
        self.send_response(200)
        for header in headers.decode().split("\r\n"):
            key, value = header.split(": ", 1)
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if self.path.startswith("/owner/private.git/"):
            self.private()
        else:
            self.send_error(404)

    def do_GET(self):
        if self.path.startswith("/owner/private.git/"):
            self.private()
        elif self.headers.get("Authorization"):
            self.send_error(400)
        elif self.path.startswith("/owner/redirect.git/"):
            self.send_response(302)
            self.send_header("Location", "https://localhost:%d/owner/public.git/info/refs"
                             % self.server.server_port)
            self.send_header("Content-Length", "0")
            self.end_headers()
        elif self.path.startswith("/owner/public.git/"):
            super().do_GET()
        else:
            self.send_error(404)

    def log_message(self, *_):
        pass


root = pathlib.Path(sys.argv[1])
source = root / "source"
source.mkdir()
def git(*args):
    subprocess.run(["git", "-C", source, "-c", "core.hooksPath=/dev/null", *args],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


git("init", "-b", "main")
(source / "README").write_text("hello from the fixture\n")
git("add", "README")
git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
    "-c", "commit.gpgsign=false", "commit", "-m", "Fixture")
(root / "owner").mkdir()
bare = root / "owner" / "public.git"
git("clone", "--bare", ".", bare)
git("--git-dir", bare, "update-server-info")
cert = root / "cert.pem"
key = root / "key.pem"
subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                "-subj", "/CN=localhost", "-addext",
                "subjectAltName=DNS:localhost,IP:127.0.0.1", "-keyout", key, "-out", cert],
               check=True, stderr=subprocess.PIPE)

with http.server.ThreadingHTTPServer(("127.0.0.1", 0),
                                     functools.partial(Forge, directory=root)) as server:
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, key)
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
