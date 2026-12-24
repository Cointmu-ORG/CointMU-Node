"""Ethereum encodings for the mainnet scripts, standard library only (the hosts have no web3).

keccak256 (the pre-NIST Keccak that Ethereum uses, not hashlib.sha3_256), EIP-55 checksums,
RLP encoding and the 32-byte ABI words the scripts read. Imported by the other py/ tools; it can
also be run: `ethcodec.py keccak <hex>`, `ethcodec.py is-checksum <address>`,
`ethcodec.py checksum <address>`.
"""
import sys

_ROUND_CONSTANTS = [
    0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
    0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
    0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
    0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
    0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
    0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
]
_ROTATIONS = [
    [0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61], [28, 55, 25, 21, 56],
    [27, 20, 39, 8, 14],
]
_MASK64 = (1 << 64) - 1
_RATE_BYTES = 136  # Keccak-256: 1600-bit state, 512-bit capacity


def _rotl(value: int, shift: int) -> int:
    return ((value << shift) | (value >> (64 - shift))) & _MASK64 if shift else value


def _keccak_f(state: list) -> None:
    for constant in _ROUND_CONSTANTS:
        parity = [state[x][0] ^ state[x][1] ^ state[x][2] ^ state[x][3] ^ state[x][4] for x in range(5)]
        for x in range(5):
            d = parity[(x - 1) % 5] ^ _rotl(parity[(x + 1) % 5], 1)
            for y in range(5):
                state[x][y] ^= d
        moved = [[0] * 5 for _ in range(5)]
        for x in range(5):
            for y in range(5):
                moved[y][(2 * x + 3 * y) % 5] = _rotl(state[x][y], _ROTATIONS[x][y])
        for x in range(5):
            for y in range(5):
                state[x][y] = moved[x][y] ^ ((~moved[(x + 1) % 5][y]) & moved[(x + 2) % 5][y])
        state[0][0] ^= constant


def keccak256(data: bytes) -> bytes:
    padded = bytearray(data) + b"\x01"
    padded += b"\x00" * (-len(padded) % _RATE_BYTES)
    padded[-1] |= 0x80
    state = [[0] * 5 for _ in range(5)]
    for block in range(0, len(padded), _RATE_BYTES):
        for i in range(_RATE_BYTES // 8):
            lane = int.from_bytes(padded[block + 8 * i:block + 8 * i + 8], "little")
            state[i % 5][i // 5] ^= lane
        _keccak_f(state)
    out = b"".join(state[i % 5][i // 5].to_bytes(8, "little") for i in range(4))
    return out


def unhex(value: str) -> bytes:
    text = value[2:] if value.startswith(("0x", "0X")) else value
    return bytes.fromhex(text)


def to_checksum(address: str) -> str:
    plain = address.lower().removeprefix("0x")
    if len(plain) != 40 or any(c not in "0123456789abcdef" for c in plain):
        raise ValueError(f"not a 20-byte hex address: {address}")
    digest = keccak256(plain.encode()).hex()
    return "0x" + "".join(c.upper() if int(digest[i], 16) >= 8 else c for i, c in enumerate(plain))


def is_checksummed_nonzero(address: str) -> bool:
    """True for a valid EIP-55 address that is not the zero address (plan rule R24)."""
    try:
        good = to_checksum(address)
    except ValueError:
        return False
    return address == good and int(address, 16) != 0


def _rlp_length(length: int, offset: int) -> bytes:
    if length < 56:
        return bytes([offset + length])
    raw = length.to_bytes((length.bit_length() + 7) // 8, "big")
    return bytes([offset + 55 + len(raw)]) + raw


def rlp_encode(item) -> bytes:
    if isinstance(item, int):
        item = item.to_bytes((item.bit_length() + 7) // 8, "big") if item else b""
    if isinstance(item, bytes):
        if len(item) == 1 and item[0] < 0x80:
            return item
        return _rlp_length(len(item), 0x80) + item
    body = b"".join(rlp_encode(x) for x in item)
    return _rlp_length(len(body), 0xC0) + body


def legacy_tx_from_eip_json(tx: dict) -> bytes:
    """The raw bytes of a legacy transaction given as the EIP texts print it (to: null = create)."""
    fields = [
        int(tx["nonce"], 16), int(tx["gasPrice"], 16), int(tx["gas"], 16),
        unhex(tx["to"]) if tx["to"] else b"", int(tx["value"], 16), unhex(tx["input"]),
        int(tx["v"], 16), int(tx["r"], 16), int(tx["s"], 16),
    ]
    return rlp_encode(fields)


def abi_word_uint(data: bytes, index: int) -> int:
    return int.from_bytes(data[32 * index:32 * index + 32], "big")


def abi_dynamic_bytes(data: bytes, index: int) -> bytes:
    """The `bytes` value whose head offset is word <index> of the ABI-encoded data."""
    start = abi_word_uint(data, index)
    length = abi_word_uint(data[start:], 0)
    return data[start + 32:start + 32 + length]


def main(argv: list) -> int:
    if len(argv) == 3 and argv[1] == "keccak":
        print("0x" + keccak256(unhex(argv[2])).hex())
        return 0
    if len(argv) == 3 and argv[1] == "is-checksum":
        return 0 if is_checksummed_nonzero(argv[2]) else 1
    if len(argv) == 3 and argv[1] == "checksum":
        print(to_checksum(argv[2]))
        return 0
    print("usage: ethcodec.py keccak <hex> | is-checksum <address> | checksum <address>", file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv))
