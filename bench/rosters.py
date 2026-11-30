"""Loop stalls of roster changes on a running device: python3 rosters.py <zspd, built with -define:ZSP_BENCH=true
-define:ZSP_TICKS=true> <repo> <mode> <n> [dir]. A client writes 4 KiB rows at 1 MiB/s throughout. mode: single (n
`zspd scope`, 200 ms apart), admit (n devices admitted back to back), revoke (the n admitted, then revoked back to back).
Prints, as JSON: the ticks in which the node took a roster (each change is one), what they took all told, the longest,
and how many were over 2/5/10/20 ms; the share of each burst the loop was held by them; the loop's long ticks and the
longest. See bench/relay_rosters.py for a relay serving many spaces."""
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
nt = os.name == "nt"  # where a node is stopped politely by Ctrl+Break, to its own process group
p = subprocess.Popen([BIN, "run", d, "--listen=127.0.0.1:0", "--no-udp"], stdout=subprocess.PIPE, stderr=log, text=True,
                     creationflags=subprocess.CREATE_NEW_PROCESS_GROUP if nt else 0)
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
if nt:
    os.kill(p.pid, signal.CTRL_BREAK_EVENT)
else:
    p.send_signal(signal.SIGTERM)
p.wait(60); log.close()
lines = open(os.path.join(tmp, "a.log")).read().splitlines()
bench = [l for l in lines if l.startswith("bench ")]
shutil.rmtree(tmp, ignore_errors=True)
if not bench or json.loads(bench[-1][6:])["loop"] is None:
    sys.exit("no ticks were said: build zspd with -define:ZSP_BENCH=true -define:ZSP_TICKS=true")
loop = json.loads(bench[-1][6:])["loop"]
r = loop["rosters"]
out = {"mode": MODE, "n": N, "roster_ticks": r["ticks"], "roster_mean_ms": round(r["busy_ms"] / max(r["ticks"], 1), 3),
       "roster_most_ms": r["most_ms"], "roster_long": r["long"], "long": loop["long"], "worst_ms": [w["ms"] for w in loop["worst"][:3]],
       "saves_ms": {k: loop["disk"].get(k, 0) for k in ("Keys_Save", "Roster_Save")}, **burst}
# The share of each burst the loop spent in its roster changes, each one tick, in order: the burst's are the last N
# (admit), or the N before the last N and the last N (revoke).
each = [ms for _, ms in r["each"]]
if "admit_s" in burst and len(each) >= N * (2 if MODE == "revoke" else 1):
    admits = each[-2 * N:-N] if MODE == "revoke" else each[-N:]
    out["admit_held_ms"] = round(sum(admits), 3)
    out["admit_held_share"] = round(sum(admits) / 1000 / burst["admit_s"], 3)
if "revoke_s" in burst and len(each) >= 2 * N:
    out["revoke_held_ms"] = round(sum(each[-N:]), 3)
    out["revoke_held_share"] = round(sum(each[-N:]) / 1000 / burst["revoke_s"], 3)
print(json.dumps(out))
