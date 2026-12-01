"""One guarded HTTP(S) request for niwa's web tools.

Reads a JSON request on stdin: url, the scheme, host and port Emacs
parsed from it, method, headers, data (base64 or null), timeout and
check (resolve and vet only).  The two parses must agree.  Every address
the host resolves to must be public; the connection goes to exactly the
vetted address, TLS verifies the URL's host name, and no proxy or
redirect is followed.

Writes the status line, headers and a blank line, then the raw body, to
stdout and exits 0; a redirect has no body.  Any failure is one line on
stdout with exit 1.
"""

import base64
import http.client
import ipaddress
import json
import socket
import ssl
import sys
from urllib.parse import urlsplit

# Inside 2000::/3, still not ordinary global unicast: IETF protocol
# assignments (Teredo, ORCHID, benchmarking), documentation, 6to4.
V6_UNICAST = ipaddress.ip_network("2000::/3")
V6_SPECIAL = [ipaddress.ip_network(net) for net in
              ("2001::/23", "2001:db8::/32", "2002::/16", "3fff::/20")]

# The largest body WebFetch keeps: its PDF artifact limit.
MAX_BODY = 25 * 1024 * 1024


class Refused(Exception):
    pass


def public(ip):
    """Return True when IP is a public unicast address."""
    # Each flag guards a gap in some Python version's is_global.
    if (not ip.is_global or ip.is_private or ip.is_multicast or ip.is_loopback
            or ip.is_link_local or ip.is_reserved or ip.is_unspecified):
        return False
    if ip.version == 6:
        return (ip in V6_UNICAST and ip.ipv4_mapped is None
                and ip.sixtofour is None and ip.teredo is None
                and not any(ip in net for net in V6_SPECIAL))
    return True


def vetted(host, port):
    """Return (family, sockaddr) to connect to for HOST, or raise Refused."""
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM,
                                   proto=socket.IPPROTO_TCP)
    except socket.gaierror as err:
        raise Refused("Cannot resolve %s: %s" % (host, err))
    if not infos:
        raise Refused("Cannot resolve %s" % host)
    for info in infos:
        ip = ipaddress.ip_address(info[4][0].split("%")[0])
        if not public(ip):
            raise Refused("%s resolves to non-public address %s" % (host, ip))
    return infos[0][0], infos[0][4]


def pinned_socket(family, sockaddr, timeout):
    sock = socket.socket(family, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect(sockaddr)
    except BaseException:
        sock.close()
        raise
    return sock


def connection(scheme, host, port, family, sockaddr, timeout):
    if scheme == "http":
        class Pinned(http.client.HTTPConnection):
            def connect(self):
                self.sock = pinned_socket(family, sockaddr, timeout)
        return Pinned(host, port, timeout=timeout)
    context = ssl.create_default_context()

    class PinnedTLS(http.client.HTTPSConnection):
        def connect(self):
            self.sock = context.wrap_socket(
                pinned_socket(family, sockaddr, timeout), server_hostname=host)
    return PinnedTLS(host, port, timeout=timeout, context=context)


def run(request):
    parts = urlsplit(request["url"])
    scheme, host, port = request["scheme"], request["host"], request["port"]
    if (scheme not in ("http", "https") or not host
            or (parts.scheme.lower(), parts.hostname, parts.port or port)
            != (scheme, host.lower(), port)):
        raise Refused("Unsupported URL: %s" % request["url"])
    family, sockaddr = vetted(host, port)
    if request.get("check"):
        return
    timeout = float(request.get("timeout") or 30)
    path = (parts.path or "/") + ("?" + parts.query if parts.query else "")
    data = request.get("data")
    conn = connection(scheme, host, port, family, sockaddr, timeout)
    try:
        conn.request(request.get("method") or "GET", path,
                     body=base64.b64decode(data) if data is not None else None,
                     headers=dict(request.get("headers") or []))
        response = conn.getresponse()
        redirect = 300 <= response.status < 400 and response.getheader("Location")
        body = b"" if redirect else response.read(MAX_BODY + 1)
        if len(body) > MAX_BODY:
            raise Refused("Response body exceeds %d bytes" % MAX_BODY)
    finally:
        conn.close()
    out = sys.stdout.buffer
    # http.client decoded the head as latin-1; this restores its bytes.
    out.write(("HTTP/1.1 %d %s\n" % (response.status, response.reason))
              .encode("latin-1"))
    for name, value in response.getheaders():
        out.write(("%s: %s\n" % (name, " ".join(value.split())))
                  .encode("latin-1"))
    out.write(b"\n")
    out.write(body)


def main():
    if sys.argv[1:] == ["--self-check"]:
        # Confirm imports and initialization without reading a request or using the network.
        sys.stdout.write("niwa-web-guard ready\n")
        return
    try:
        run(json.loads(sys.stdin.buffer.read().decode("utf-8")))
    except Exception as err:
        sys.stdout.write(str(err) or type(err).__name__)
        sys.exit(1)


if __name__ == "__main__":
    main()
