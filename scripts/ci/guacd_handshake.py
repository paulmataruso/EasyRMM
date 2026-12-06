#!/usr/bin/env python3
"""A guacd handshake against a fake RDP server (scripts/ci/guacd-check.sh).

    python3 -I scripts/ci/guacd_handshake.py <guacd-address> <fake-rdp-address>

Starts a fake RDP server on <fake-rdp-address> (the guacd network's gateway),
asks the guacd at <guacd-address>:4822 for an RDP connection with the
arguments the Hyper-V console uses (security=vmconnect and a pre-connection
blob, ADR-0104), and checks that:
  * guacd lists the arguments, takes them and answers "ready" (so this build
    has vmconnect and preconnection-blob);
  * the fake server receives a connection from guacd's own address, whose
    first bytes hold the blob (the VM's GUID) as UTF-16LE, as MS-RDPEPCB
    wants it.
The fake server says nothing back: it closes the connection.
Python's standard library only.
"""

import socket
import sys
import threading

GUID = "5f3b9a4e-6c1d-4a07-9d62-3e1c8b7f2a10"
PORT = 23389


def encode(*elements):
    return ",".join("%d.%s" % (len(e), e) for e in elements) + ";"


class Reader:
    def __init__(self, sock):
        self.sock = sock
        self.buf = ""

    def instruction(self):
        # opcode,arg,...; each element "<length>.<value>".
        elements = []
        while True:
            while True:
                dot = self.buf.find(".")
                if dot < 0:
                    break
                n = int(self.buf[:dot])
                if len(self.buf) < dot + 1 + n + 1:
                    break
                elements.append(self.buf[dot + 1 : dot + 1 + n])
                end = self.buf[dot + 1 + n]
                self.buf = self.buf[dot + 2 + n :]
                if end == ";":
                    return elements
            data = self.sock.recv(65536)
            if not data:
                raise SystemExit("guacd closed the connection: " + repr(elements))
            self.buf += data.decode("utf-8")


class FakeRDP(threading.Thread):
    def __init__(self, address):
        super().__init__(daemon=True)
        self.srv = socket.socket()
        self.srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.srv.bind((address, PORT))
        self.srv.listen(1)
        self.srv.settimeout(25)
        self.peer = None
        self.first = b""

    def run(self):
        try:
            conn, self.peer = self.srv.accept()
        except OSError:
            return
        conn.settimeout(10)
        try:
            self.first = conn.recv(4096)
        except OSError:
            pass
        conn.close()


def main():
    guacd, fake = sys.argv[1], sys.argv[2]
    server = FakeRDP(fake)
    server.start()

    s = socket.create_connection((guacd, 4822), timeout=15)
    r = Reader(s)
    s.sendall(encode("select", "rdp").encode())
    args = r.instruction()
    if args[0] != "args":
        raise SystemExit("expected args, got %r" % args[:2])
    names = args[1:]
    for need in ("security", "preconnection-blob", "hostname", "port"):
        if need not in names:
            raise SystemExit("this guacd has no %s argument: %r" % (need, names))

    values = {
        "hostname": fake,
        "port": str(PORT),
        "security": "vmconnect",
        "preconnection-blob": GUID,
        "username": "ci",
        "password": "ci",
        "ignore-cert": "true",
        "disable-audio": "true",
        "resize-method": "display-update",
    }
    s.sendall(encode("size", "1024", "768", "96").encode())
    s.sendall(encode("audio").encode())
    s.sendall(encode("video").encode())
    s.sendall(encode("image", "image/png").encode())
    s.sendall(encode("timezone", "UTC").encode())
    s.sendall(encode("connect", *[values.get(n, "") for n in names]).encode())

    ins = r.instruction()
    if ins[0] != "ready":
        raise SystemExit("expected ready, got %r" % ins)
    print("guacd answered ready: " + ins[1])

    server.join(30)
    if server.peer is None:
        raise SystemExit("guacd never connected to the fake RDP server")
    if server.peer[0] != guacd:
        raise SystemExit("the connection came from %s, not guacd (%s)" % (server.peer[0], guacd))
    if GUID.encode("utf-16-le") not in server.first:
        raise SystemExit("the first bytes hold no pre-connection blob: %r" % server.first[:80])
    print("the fake RDP server got guacd's pre-connection PDU for %s (%d bytes)" % (GUID, len(server.first)))
    s.close()


main()
