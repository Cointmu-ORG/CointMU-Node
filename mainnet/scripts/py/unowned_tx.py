"""Prints one signed raw transaction that nobody can own, standard library only.

check-readonly.sh sends it to prove that sends are refused. No private key exists at any time: r and
s are random numbers, and a signature made that way is valid for some random address whose key
nobody knows. So nothing can be written to disk or leak, and no account holds funds for it.
"""
import secrets
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ethcodec import rlp_encode, unhex

CHAIN_ID = 1912
GAS_LIMIT = 21000
GAS_PRICE_WEI = 10**9
RECIPIENT = "0x000000000000000000000000000000000000dEaD"
EIP155_OFFSET = 35
# secp256k1: field prime and group order.
FIELD = 2**256 - 2**32 - 977
ORDER = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141


def random_curve_x() -> int:
    """The x coordinate of a random curve point: x**3 + 7 is a square for about half of all x."""
    while True:
        x = secrets.randbelow(ORDER - 1) + 1
        if pow(x**3 + 7, (FIELD - 1) // 2, FIELD) == 1:
            return x


def unowned_transaction() -> bytes:
    r, s = random_curve_x(), secrets.randbelow(ORDER // 2) + 1
    v = CHAIN_ID * 2 + EIP155_OFFSET
    return rlp_encode([0, GAS_PRICE_WEI, GAS_LIMIT, unhex(RECIPIENT), 0, b"", v, r, s])


if __name__ == "__main__":
    print("0x" + unowned_transaction().hex())
