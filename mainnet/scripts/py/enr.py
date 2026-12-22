#!/usr/bin/env python3
"""Reads the ENR of a beacon node identity (EIP-778); standard library only.

enr.py check --ip <IPv4> --port <n>   identity JSON on stdin; exit 1 unless the ENR carries that
                                      address with the port for both TCP and UDP
The signature is not checked: the record comes from our own node over loopback.
"""
import argparse
import base64
import ipaddress
import json
import sys

SHORT_STRING, LONG_STRING, SHORT_LIST, LONG_LIST = 0x80, 0xB8, 0xC0, 0xF8


def _item(data: bytes, pos: int) -> tuple[int, int, bool]:
    """Start and end of the payload of the RLP item at pos, and whether it is a list."""
    head = data[pos]
    if head < SHORT_STRING:
        return pos, pos + 1, False
    is_list = head >= SHORT_LIST
    short, long = (SHORT_LIST, LONG_LIST) if is_list else (SHORT_STRING, LONG_STRING)
    if head < long:
        start, size = pos + 1, head - short
    else:
        width = head - long + 1
        start = pos + 1 + width
        size = int.from_bytes(data[pos + 1:start], "big")
    if start + size > len(data):
        raise ValueError("truncated RLP")
    return start, start + size, is_list


def decode(enr: str) -> dict[str, bytes]:
    """The key/value pairs of an `enr:` record."""
    if not enr.startswith("enr:"):
        raise ValueError("not an ENR")
    text = enr[len("enr:"):]
    raw = base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
    pos, end, is_list = _item(raw, 0)
    if not is_list or end != len(raw):
        raise ValueError("not an ENR record")
    items = []
    while pos < end:
        start, pos, nested = _item(raw, pos)
        items.append(b"" if nested else raw[start:pos])
    pairs = items[2:]  # after the signature and the sequence number
    return {k.decode("ascii"): v for k, v in zip(pairs[::2], pairs[1::2])}


def problems(record: dict[str, bytes], ip: str, port: int) -> list[str]:
    """What differs from the wanted address and port; empty when the record is right."""
    want = {"ip": ipaddress.IPv4Address(ip).packed, "tcp": port, "udp": port}
    have = {"ip": record.get("ip", b""), **{k: int.from_bytes(record.get(k, b""), "big") for k in ("tcp", "udp")}}
    return [f"{k}: {have[k]!r}, want {want[k]!r}" for k in want if have[k] != want[k]]


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    check = sub.add_parser("check")
    check.add_argument("--ip", required=True)
    check.add_argument("--port", type=int, required=True)
    args = parser.parse_args()
    bad = problems(decode(json.load(sys.stdin)["data"]["enr"]), args.ip, args.port)
    for line in bad:
        print(line, file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
