# The Python client against what vectors/main.odin says must be refused: varints beyond 2^64 - 1, and keys of more than 40
# bytes. Run as python3 tests/vectors.py vectors/vectors.json.
import json
import os
import sys

# `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
if os.environ.get("ZSP_FAIL"):
    sys.exit("failing, as ZSP_FAIL asks")

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "clients", "python"))
import zsp  # noqa: E402

v = json.load(open(sys.argv[1]))
for w in v["varints_refused"]:
    try:
        zsp.Reader(bytes.fromhex(w)).varint()
    except ValueError:
        continue
    sys.exit(f"the varint {w} was taken")
assert zsp.Reader(bytes.fromhex("ffffffffffffffffff01")).varint() == 2**64 - 1, "the largest varint"
for w in v["keys_refused"]:
    try:
        zsp.Reader(bytes.fromhex(w)).key()
    except ValueError:
        continue
    sys.exit(f"the key {w} was taken")
print("ok")
