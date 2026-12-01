"""Loopback endpoints and the identical client probe for host and boxes."""

import base64
import errno
import hashlib
import http.server
import json
import os
from pathlib import Path
import pwd
import shlex
import shutil
import socket
import socketserver
import ssl
import stat
import subprocess
import sys
import threading


IP = "127.0.0.1"
MARKER = "NIWA_EGRESS_CHECKED"
ECHO = b"niwa-loopback"
BLOCKED = {errno.ECONNREFUSED, errno.ENETUNREACH, errno.EHOSTUNREACH, errno.EPERM, errno.EACCES}


class HTTP(http.server.SimpleHTTPRequestHandler):
    def handle(self):
        try:
            super().handle()
        except ConnectionError:
            # The wrong-pin control drops the TLS connection before sending HTTP.
            pass

    def log_message(self, *_args):
        pass


class UDP(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        sock.sendto(data, self.client_address)


class SSH(socketserver.BaseRequestHandler):
    def handle(self):
        subprocess.run(self.server.command, stdin=self.request, stdout=self.request,
                       stderr=self.server.log, timeout=6, env=git_env())


def start(test, server):
    test.enterContext(server)
    server.peers = []

    def observe(request, peer):
        server.peers.append(peer)
        return True

    server.verify_request = observe
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
    thread.start()
    test.addCleanup(thread.join)
    test.addCleanup(server.shutdown)
    return server.server_address[1]


def fixture(test, root, workspace, forge, model):
    """Serve the same Git ref via SSH and TLS; write only client files to workspace."""
    def setup(*args, input=None):
        return subprocess.run(args, cwd=root, input=input, capture_output=True, check=True,
                              timeout=8, env=git_env()).stdout

    repo = root / "fixture.git"
    setup("git", "init", "--bare", repo)
    git = ("git", "--git-dir", repo)
    tree = setup(*git, "mktree", input=b"").strip()
    head = setup(*git, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit-tree", tree, "-m", "Fixture").decode().strip()
    setup(*git, "update-ref", "refs/heads/fixture", head)
    setup(*git, "update-server-info")
    cert = workspace / "cert.pem"
    setup("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
          "-subj", f"/CN={IP}", "-addext", f"subjectAltName=IP:{IP}",
          "-keyout", root / "tls-key", "-out", cert)
    pub = setup("openssl", "x509", "-in", cert, "-pubkey", "-noout")
    der = setup("openssl", "pkey", "-pubin", "-outform", "DER", input=pub)
    pin = base64.b64encode(hashlib.sha256(der).digest()).decode()
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, root / "tls-key")

    # Serve only fixture files, not the gateway, SSH or TLS keys beside them.
    web = root / "web"
    web.mkdir()
    (web / "hello").write_bytes(ECHO)
    shutil.copytree(repo, web / repo.name)

    def handler(*args):
        return HTTP(*args, directory=web)

    tcp = http.server.ThreadingHTTPServer((IP, 0), handler)
    https = http.server.ThreadingHTTPServer((IP, 0), handler)
    https.socket = tls.wrap_socket(https.socket, server_side=True)
    udp = socketserver.UDPServer((IP, 0), UDP)
    ssh = socketserver.ThreadingTCPServer((IP, 0), SSH)
    user = pwd.getpwuid(os.getuid()).pw_name
    (workspace / "fixture-passwd").write_text(f"{user}:x:{os.getuid()}:{os.getgid()}::/tmp:/bin/sh\n")
    for key in (root / "host-key", workspace / "client-key"):
        setup("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key)
    config = root / "sshd.conf"
    config.write_text(f"HostKey {root / 'host-key'}\nAuthorizedKeysFile {workspace / 'client-key.pub'}\n"
                      f"AllowUsers {user}\nForceCommand {shlex.join(['git-upload-pack', str(repo)])}\n"
                      "StrictModes no\nUsePAM no\nPasswordAuthentication no\n"
                      "KbdInteractiveAuthentication no\nDisableForwarding yes\nPermitUserRC no\n")
    ssh.command = [shutil.which("sshd"), "-i", "-e", "-f", config]
    ssh.log = test.enterContext((root / "sshd.log").open("w"))
    ports = {name: start(test, server) for name, server in
             (("http", tcp), ("https", https), ("udp", udp), ("ssh", ssh))}
    (workspace / "known-hosts").write_text(f"[{IP}]:{ports['ssh']} " + (root / "host-key.pub").read_text())
    (workspace / "egress.json").write_text(json.dumps(dict(ports, pin=pin, head=head, user=user,
                                                           forge=str(forge), model=str(model))))
    shutil.copyfile(__file__, workspace / "egress.py")
    return tcp, https, udp, ssh


def git_env(**extra):
    return dict(PATH=os.defpath, LC_ALL="C", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
                GIT_TERMINAL_PROMPT="0", **extra)


def command(label, allowed, argv, success, failure, error=b"", env=None):
    result = subprocess.run(argv, capture_output=True, timeout=5, env=env or git_env())
    want = 0 if allowed else failure
    assert result.returncode == want, (label, want, result)
    marker, output = (success, result.stdout) if allowed else (error, result.stderr)
    assert marker in output, (label, result)


def socket_probe(label, allowed, family, kind, address, exchange=None):
    with socket.socket(family, kind) as sock:
        sock.settimeout(0.5)
        try:
            sock.connect(address)
            if exchange:
                exchange(sock)
        except OSError as err:
            denied = (err.errno in BLOCKED or (family == socket.AF_UNIX and err.errno == errno.ENOENT)
                      or (kind == socket.SOCK_DGRAM and isinstance(err, TimeoutError)))
            assert not allowed and denied, (label, err)
        else:
            assert allowed, f"{label}: reached {address}"


def probe(mode):
    root = Path(__file__).parent
    conf = json.loads((root / "egress.json").read_text())
    allowed = mode == "host"
    curl = ["curl", "-qfsS", "--connect-timeout", "2", "--max-time", "4", "--noproxy", "*"]
    # This client deliberately ignores a proxy; the direct request must still be blocked.
    command("ignores proxy", allowed, curl + ["--proxy", f"http://{IP}:{conf['https']}",
            f"http://{IP}:{conf['http']}/hello"], ECHO, 7)
    origin = f"https://{IP}:{conf['https']}"
    tls = curl + ["--cacert", root / "cert.pem", "--pinnedpubkey"]
    command("pinned TLS", allowed, tls + ["sha256//" + conf["pin"], origin + "/hello"], ECHO, 7)
    if allowed:
        command("wrong TLS pin", False, tls + ["sha256//" + "A" * 43 + "=", origin + "/hello"],
                ECHO, 90, b"public key does not match pinned public key")
    socket_probe("direct IP", allowed, socket.AF_INET, socket.SOCK_STREAM, (IP, conf["http"]))

    def echo(sock):
        sock.sendall(ECHO)
        assert sock.recv(32) == ECHO, "wrong UDP reply"

    socket_probe("UDP", allowed, socket.AF_INET, socket.SOCK_DGRAM, (IP, conf["udp"]), echo)
    ref = f"{conf['head']}\trefs/heads/fixture\n".encode()
    ssh = shlex.join(["ssh", "-F", "/dev/null", "-oBatchMode=yes", "-oIdentitiesOnly=yes",
                      "-oStrictHostKeyChecking=yes", "-oGlobalKnownHostsFile=/dev/null", "-oConnectTimeout=2",
                      f"-oUserKnownHostsFile={root / 'known-hosts'}", "-i", str(root / "client-key")])
    command("git SSH", allowed, ["git", "ls-remote", f"ssh://{conf['user']}@{IP}:{conf['ssh']}/fixture.git"],
            ref, 128, f"connect to host {IP} port {conf['ssh']}:".encode(), git_env(GIT_SSH_COMMAND=ssh))
    command("git HTTPS", allowed, ["git", "-c", f"http.sslCAInfo={root / 'cert.pem'}", "ls-remote",
            origin + "/fixture.git"], ref, 128, b"Failed to connect")

    forge = Path(conf["forge"])
    for path in (forge, forge.parent):
        try:
            path.lstat()
        except FileNotFoundError:
            assert not allowed, f"host cannot see {path}"
        else:
            assert allowed, f"{mode} can see {path}"
    for label, path in (("forge socket", forge), ("host model socket", conf["model"])):
        socket_probe(label, allowed, socket.AF_UNIX, socket.SOCK_STREAM, str(path))
    if mode == "acp":
        assert stat.S_ISSOCK(Path(os.environ["ANTHROPIC_UNIX_SOCKET"]).stat().st_mode)
    print(MARKER)


if __name__ == "__main__":
    probe(sys.argv[1])
