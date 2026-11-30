"""Loop stalls of roster changes on a running device: python3 rosters.py <zspd, built with ZSP_BENCH, ZSP_TICKS and the
TAKE instrumentation> <repo> <mode> <n> [dir]. A client writes 4 KiB rows at 1 MiB/s throughout. mode: single (n
`zspd scope`, 200 ms apart), admit (n devices admitted back to back), revoke (the n admitted, then revoked back to back).
Prints each change's node_take time (max, mean), the loop's long ticks and the longest, as JSON."""
import json, os, re, signal, shutil, subprocess, sys, tempfile, threading, time
BIN, ROOT, MODE, N = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
where = sys.argv[5] if len(sys.argv) > 5 else None
sys.path.insert(0, os.path.join(ROOT, "clients", "python"))
import zsp
tmp = tempfile.mkdtemp(prefix="zsp-fsync-rosters-", dir=where)
def z(*a):
    r = subprocess.run([BIN, *a], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None
d = os.path.join(tmp, "a")
z("create", d)
keys = []
if MODE in ("admit", "revoke"):
    for i in range(N):
        keys.append(z("key", os.path.join(tmp, f"k{i}")))
log = open(os.path.join(tmp, "a.log"), "w")
p = subprocess.Popen([BIN, "run", d, "--listen=127.0.0.1:0", "--no-udp"], stdout=subprocess.PIPE, stderr=log, text=True)
m = re.match(r"(\w{64}) listening on ws://(\S+)", p.stdout.readline())
c = zsp.Client(m.group(2), open(os.path.join(d, "token"), "rb").read(), timeout=30)
c.until(lambda: 1 in c.scopes, 30)
scope = z("scope", d) if MODE in ("admit", "revoke") else None
done = threading.Event()
burst = {}
def change():
    time.sleep(1)
    if MODE == "single":
        for i in range(N):
            z("scope", d); time.sleep(0.2)
    else:
        t0 = time.monotonic()
        for k in keys:
            z("admit", d, k, scope)
        burst["admit_s"] = time.monotonic() - t0
        if MODE == "revoke":
            time.sleep(0.5)
            t0 = time.monotonic()
            for k in keys:
                z("revoke", d, k)
            burst["revoke_s"] = time.monotonic() - t0
    time.sleep(0.5)
    done.set()
threading.Thread(target=change, daemon=True).start()
value = os.urandom(4096)
nxt = time.monotonic(); n = 0
while not done.is_set():
    if time.monotonic() >= nxt:
        c.put(1, "w", n, [value]); n += 1; nxt += 4.0 / 1024
    c.drain(0.002)
c.until(lambda: c.acked >= c.seq, 30)
if os.name == "nt":
    p.kill()  # no polite stop from here: the loop's ticks are not said, node_take's times are
else:
    p.send_signal(signal.SIGTERM)
p.wait(60); log.close()
lines = open(os.path.join(tmp, "a.log")).read().splitlines()
bench = [l for l in lines if l.startswith("bench ")]
loop = json.loads(bench[-1][6:])["loop"] if bench else {"long": None, "worst": []}
takes = [l for l in lines if l.startswith("TAKE")]
t = re.match(r"TAKE n=(\d+) total_ms=([\d.]+) max_ms=([\d.]+)", takes[-1]) if takes else None
shutil.rmtree(tmp, ignore_errors=True)
print(json.dumps({"mode": MODE, "n": N, "takes": int(t.group(1)) if t else 0, "take_total_ms": float(t.group(2)) if t else 0,
                  "take_max_ms": float(t.group(3)) if t else 0, "long": loop["long"], "worst_ms": [w["ms"] for w in loop["worst"][:3]], **burst}))
