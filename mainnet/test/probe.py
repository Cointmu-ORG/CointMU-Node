#!/usr/bin/env python3
"""Network probe for test-p2p-fw.sh, standard library only.

  probe.py serve ADDRESS PORT...              echo server, TCP and UDP; "::" is every IPv4 and IPv6 address
                                              (like geth's *:PORT)
  probe.py session ADDRESS PORT UID           like sshd: root accepts one TCP connection, then echoes as UID
  probe.py tcp|udp HOST PORT [SOURCE]         exit 0 when an echo comes back, 1 when not
  probe.py hold HOST PORT SOURCE GO_FILE      connects, prints "connected", waits for GO_FILE, then
                                              exits 0 when the same connection still echoes, 1 when not
"""
import os
import selectors
import socket
import sys
import time
from pathlib import Path

TIMEOUT_SECONDS = 1.5
MESSAGE = b"ping"


def serve(address: str, ports: list) -> None:
    selector = selectors.DefaultSelector()
    for port in ports:
        for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
            sock = socket.socket(socket.AF_INET6 if ":" in address else socket.AF_INET, kind)
            if address == "::":
                sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind((address, port))
            if kind == socket.SOCK_STREAM:
                sock.listen()
            selector.register(sock, selectors.EVENT_READ, "listen" if kind == socket.SOCK_STREAM else "udp")
    while True:
        for key, _ in selector.select():
            if key.data == "listen":
                selector.register(key.fileobj.accept()[0], selectors.EVENT_READ, "tcp")
            elif key.data == "udp":
                data, sender = key.fileobj.recvfrom(64)
                try:
                    key.fileobj.sendto(data, sender)
                except OSError:
                    pass  # the firewall under test drops the answer: the probe then times out
            else:
                try:
                    data = key.fileobj.recv(64)
                except ConnectionError:
                    data = b""  # a connection that the firewall cut is reset once it is open again
                if data:
                    key.fileobj.send(data)
                else:
                    selector.unregister(key.fileobj)
                    key.fileobj.close()


def session(address: str, port: int, uid: int) -> None:
    listener = socket.create_server((address, port))
    connection = listener.accept()[0]
    os.setuid(uid)
    while data := connection.recv(64):
        connection.send(data)


def open_socket(kind: int, host: str, port: int, source: str | None) -> socket.socket:
    sock = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET, kind)
    sock.settimeout(TIMEOUT_SECONDS)
    if source:
        sock.bind((source, 0))
    sock.connect((host, port))
    return sock


def echoes(sock: socket.socket) -> bool:
    try:
        sock.send(MESSAGE)
        return sock.recv(64) == MESSAGE
    except OSError:
        return False


def main(args: list) -> int:
    if args[0] == "serve":
        serve(args[1], [int(p) for p in args[2:]])
    if args[0] == "session":
        session(args[1], int(args[2]), int(args[3]))
        return 0
    if args[0] == "hold":
        sock = open_socket(socket.SOCK_STREAM, args[1], int(args[2]), args[3])
        print("connected" if echoes(sock) else "no echo", flush=True)
        while not Path(args[4]).exists():
            time.sleep(0.1)
        return 0 if echoes(sock) else 1
    kind = socket.SOCK_STREAM if args[0] == "tcp" else socket.SOCK_DGRAM
    try:
        return 0 if echoes(open_socket(kind, args[1], int(args[2]), args[3] if len(args) > 3 else None)) else 1
    except OSError:
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
