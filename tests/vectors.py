import json
import os
import sys

if os.environ.get("ZSP_FAIL"):
    sys.exit("failing, as ZSP_FAIL asks")

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "clients", "python"))
import zsp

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
