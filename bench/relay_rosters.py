import json, os, re, signal, shutil, subprocess, sys, tempfile, threading, time

BIN, ROOT = sys.argv[1], sys.argv[2]
SPACES = int(sys.argv[3]) if len(sys.argv) > 3 else 4
ROUNDS = int(sys.argv[4]) if len(sys.argv) > 4 else 10
where = sys.argv[5] if len(sys.argv) > 5 else None
sys.path.insert(0, os.path.join(ROOT, "clients", "python"))
import zsp

NT = os.name == "nt"
tmp = tempfile.mkdtemp(prefix="zsp-relay-rosters-", dir=where)
procs = []


def z(*a):
    r = subprocess.run([BIN, *a], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def start(mode, d, name):
    log = open(os.path.join(tmp, name + ".log"), "w")
    p = subprocess.Popen([BIN, mode, d, "--listen=127.0.0.1:0", "--no-udp"], stdout=subprocess.PIPE, stderr=log, text=True,
                         creationflags=subprocess.CREATE_NEW_PROCESS_GROUP if NT else 0)
    procs.append((p, log))
    m = re.match(r"(\w{64}) listening on ws://(\S+)", p.stdout.readline())
    return p, m.group(1), m.group(2)


def stop(p):
    if p.poll() is None:
        if NT:
            os.kill(p.pid, signal.CTRL_BREAK_EVENT)
        else:
            p.send_signal(signal.SIGTERM)
    p.wait(60)


def read(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return None


def until(what, ok, timeout=60):
    deadline = time.monotonic() + timeout
    while not ok():
        if time.monotonic() > deadline:
            sys.exit("timed out: " + what)
        time.sleep(0.01)


try:
    relay_dir = os.path.join(tmp, "relay")
    os.makedirs(relay_dir)
    relay, relay_key, relay_at = start("serve", relay_dir, "relay")
    devices, sids, first_at = [], [], None
    for i in range(SPACES):
        d = os.path.join(tmp, f"d{i}")
        sid = z("create", d)
        z("relay", d, relay_key, "ws://" + relay_at)
        _, _, at = start("run", d, f"d{i}")
        first_at = first_at or at
        devices.append(d)
        sids.append(sid)
    for d, sid in zip(devices, sids):
        until("the relay keeps " + sid, lambda: read(os.path.join(relay_dir, sid, "roster")) == read(os.path.join(d, sid, "roster")))

    c = zsp.Client(first_at, open(os.path.join(devices[0], "token"), "rb").read(), timeout=30)
    c.until(lambda: 1 in c.scopes, 30)
    done = threading.Event()
    rounds = []

    def change():
        time.sleep(1)
        for _ in range(ROUNDS):
            go = threading.Barrier(SPACES)
            def one(d):
                go.wait()
                z("scope", d)
            t0 = time.monotonic()
            ts = [threading.Thread(target=one, args=(d,)) for d in devices]
            for t in ts:
                t.start()
            for t in ts:
                t.join()
            for d, sid in zip(devices, sids):
                until("the relay keeps the change in " + sid, lambda: read(os.path.join(relay_dir, sid, "roster")) == read(os.path.join(d, sid, "roster")))
            rounds.append(time.monotonic() - t0)
            time.sleep(0.5)
        done.set()

    threading.Thread(target=change, daemon=True).start()
    value = os.urandom(4096)
    nxt = time.monotonic()
    n = 0
    while not done.is_set():
        if time.monotonic() >= nxt:
            c.put(1, "w", n, [value])
            n += 1
            nxt += 4.0 / 1024
        c.drain(0.002)
    c.until(lambda: c.acked >= c.seq, 30)
    stop(relay)
    lines = open(os.path.join(tmp, "relay.log")).read().splitlines()
finally:
    for p, log in procs:
        stop(p)
        log.close()
    shutil.rmtree(tmp, ignore_errors=True)

bench = [l for l in lines if l.startswith("bench ")]
if not bench or json.loads(bench[-1][6:])["loop"] is None:
    sys.exit("no ticks were said: build zspd with -define:ZSP_BENCH=true -define:ZSP_TICKS=true")
loop = json.loads(bench[-1][6:])["loop"]
r = loop["rosters"]
groups, last = [], None
for at, ms in r["each"]:
    start_s = at - ms / 1000
    if last is None or start_s - last > 0.25:
        groups.append([])
    groups[-1].append((start_s, at, ms))
    last = at
groups = groups[-ROUNDS:]
per = [{"ticks": len(g), "held_ms": round(sum(m for _, _, m in g), 3), "span_ms": round((g[-1][1] - g[0][0]) * 1000, 3),
        "most_ms": max(m for _, _, m in g)} for g in groups]
held = sorted(p["held_ms"] for p in per)
print(json.dumps({
    "spaces": SPACES, "rounds": ROUNDS, "round_s": [round(x, 3) for x in rounds],
    "relay_roster_ticks": r["ticks"], "rounds_seen": len(per),
    "held_ms_median": held[len(held) // 2] if held else 0, "held_ms_most": held[-1] if held else 0,
    "span_ms_most": max((p["span_ms"] for p in per), default=0), "tick_most_ms": r["most_ms"], "roster_long": r["long"],
    "long": loop["long"], "worst_ms": [w["ms"] for w in loop["worst"][:3]],
    "saves_ms": {k: loop["disk"].get(k, 0) for k in ("Keys_Save", "Roster_Save")}, "per_round": per,
}))
