import itertools
import os
import struct
import sys

if os.environ.get("ZSP_FAIL"):
    sys.exit("failing, as ZSP_FAIL asks")

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "clients", "python"))
import zsp


def stamp(ms, salt):
    return struct.pack(">IHH", 27466, ms, 0) + salt * 8


row = struct.pack(">II", 1, 1) + b"R" * 8
same, early = stamp(9, b"s"), stamp(4, b"b")
heard = [
    (17, zsp.PIECE, stamp(5, b"a"), b"p" * 8 + b"\1\0\0\2hi"),
    (17, zsp.PIECE, same, b"q" * 8 + b"\1\0\0\2yo"),
    (17, zsp.VALUE, same, b"two"),
    (16, zsp.VALUE, same, b"second"),
    (18, zsp.PIECE, early, b"r" * 8 + b"\1\0\0\2go"),
    (18, zsp.PIECE, same, b"t" * 8 + b"\1\0\0\2up"),
    (18, zsp.BUNDLE, same, struct.pack(">I", 1) + early + early + b"r" * 8 + b"\6\1\0\0\2go"),
]
want = None
orders = 0
for order in itertools.permutations(heard):
    c = zsp.Client.__new__(zsp.Client)
    c.rows, c.clock = {}, 0
    for slot, kind, at, body in order:
        c.merge(row, slot, kind, at, body)
    got = sorted(c.rows[row].items())
    want = want or got
    assert got == want, f"cells with one stamp settle the same whatever came first:\n  {want}\n  {got}"
    orders += 1
assert orders == 5040
assert [k for k, _ in want] == [(16, zsp.VALUE, same), (17, zsp.VALUE, same), (18, zsp.BUNDLE, same)], f"a value is kept over the pieces of its stamp and before, and a bundle over the piece of its stamp: {want}"
print("ok")
