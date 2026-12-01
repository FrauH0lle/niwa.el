"""A loopback HTTPS forge serving a bare repo via Git's dumb HTTP protocol."""

import functools
import http.server
import pathlib
import ssl
import subprocess
import sys


class Forge(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        # A public clone must never send an Authorization header.
        if self.headers.get("Authorization"):
            self.send_error(400)
        elif self.path.startswith("/owner/private.git/"):
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="fake forge"')
            self.send_header("Content-Length", "0")
            self.end_headers()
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
