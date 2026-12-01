"""Test fixture: run scripts/niwa-web-guard.py with one fake public front.

NIWA_WEB_GUARD_TEST_FRONT is "HOST ADDRESS PORT".  HOST resolves to
ADDRESS, which the helper still vets; a connection to the vetted ADDRESS
goes to local PORT instead.  Every other name resolves normally, and any
other connection fails.
"""

import os
import runpy
import socket

HOST, ADDRESS, PORT = os.environ["NIWA_WEB_GUARD_TEST_FRONT"].split()
real_getaddrinfo = socket.getaddrinfo
real_socket = socket.socket


def getaddrinfo(host, port, *args, **kwargs):
    if host != HOST:
        return real_getaddrinfo(host, port, *args, **kwargs)
    if ":" in ADDRESS:
        return [(socket.AF_INET6, socket.SOCK_STREAM, socket.IPPROTO_TCP, "",
                 (ADDRESS, port, 0, 0))]
    return [(socket.AF_INET, socket.SOCK_STREAM, socket.IPPROTO_TCP, "",
             (ADDRESS, port))]


class FrontSocket(real_socket):
    def __init__(self, family=-1, type=-1, proto=-1, fileno=None):
        # The front listens on IPv4 loopback whatever the vetted family.
        super().__init__(socket.AF_INET if fileno is None else family,
                         type, proto, fileno)

    def connect(self, address):
        if address[0] != ADDRESS:
            raise OSError("Test front refuses %r" % (address,))
        super().connect(("127.0.0.1", int(PORT)))


socket.getaddrinfo = getaddrinfo
socket.socket = FrontSocket
runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                            os.pardir, "scripts", "niwa-web-guard.py"),
               run_name="__main__")
