"""What a call's round trip costs, by the way it goes: python3 bench/calls.py [options], run by ./x bench calls.

Each a call made and answered whole: its first message (--sizes bytes, 16 and 4 KiB) sent, said back by whoever answers,
and both ends ended; one after another, each timed, --calls of them (10,000) once 1,000 have warmed the way; and as many
again, --window (32) under way at once. Real processes on real sockets, where there are processes:

  inproc   two clients of one host in one process, of its local space, through the host's in-memory pipes
           (zc.local_space, zc.serve, zc.request); and a client calling the host itself (host.host_serve)
  socket   a client in another process, over zspd's local WebSocket: calling zspd's own "echo", and another client of it
  relay    two zspd on this machine, with no direct link (--no-udp), calling each other's "echo" through a relay on this
           machine: zspd serve, the relay README.md and bench stalls are measured with; or, --relay workerd, the relay on
           Durable Objects under workerd (relay/dev.mjs), as tests/end_to_end.py runs it. From A's host itself
           (ZSP_CALLS, zspd/bench.odin), and from a client of A, as README.md's figure was had
  floor    the least a round trip between two processes can be here: a blocking ping-pong on a Unix socket and on
           loopback TCP, with nothing else in the way; and what reading the clock costs, by core:time and by the C library

--cpus 2,3,4,5 pins each process to a core of its own with taskset: the one calling to the first, zspd (or A) to the
second, the relay to the third, B to the fourth. zspd and bench-calls are built with -o:speed by ./x bench calls.

--perf says where each call's time went, for one row at a time (--row, its name), its calls made one after
another (--window 0): for each process, perf stat's CPU time, context switches and system calls a call, and perf
record's busiest symbols. It runs perf through sudo (PERF names it, if not on the PATH).
"""

import argparse, json, os, re, shutil, signal, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXE = ".exe" if os.name == "nt" else ""
ZSPD = os.environ.get("ZSPD", os.path.join(ROOT, "build", "zspd-bench" + EXE))
CALLS = os.environ.get("BENCH_CALLS", os.path.join(ROOT, "build", "bench-calls" + EXE))

# The user's targets for a call's round trip, in µs: (least, most).
TARGETS = {"inproc": (1, 10), "socket": (10, 50), "relay": (100, 150)}

procs = []
PERF = os.environ.get("PERF", "perf")


class Perf:
    """With --perf: perf stat and perf record attached to each process of the row measured, from its start to its end."""

    def __init__(self):
        self.on, self.runs = False, []

    def attach(self, name, pid):
        if not self.on:
            return
        out = os.path.join(self.root, name)
        events = "task-clock,context-switches,cpu-migrations,raw_syscalls:sys_enter"
        stat = subprocess.Popen(["sudo", "-n", PERF, "stat", "-x,", "-o", out + ".stat", "-e", events, "-p", str(pid)], stderr=subprocess.DEVNULL)
        record = subprocess.Popen(["sudo", "-n", PERF, "record", "-q", "-F", "4999", "-o", out + ".data", "-p", str(pid)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.runs.append((name, out, stat, record))
        time.sleep(0.3)  # attached before anything is asked of it

    def report(self, calls):
        """Once every process has ended, which ends what is attached to it."""
        for name, out, stat, record in self.runs:
            stat.wait(60)
            record.wait(60)
            counts = {}
            with open(out + ".stat") as f:
                for line in f:
                    parts = line.strip().split(",")
                    if len(parts) > 2 and parts[0] and parts[0][0].isdigit():
                        counts[parts[2]] = float(parts[0])
            cpu = counts.get("task-clock", 0) * 1e3 / calls  # ms to µs
            print(
                f"\n  {name}: {cpu:.2f} µs of CPU a call, {counts.get('context-switches', 0) / calls:.2f} context switches, "
                f"{counts.get('raw_syscalls:sys_enter', 0) / calls:.2f} system calls"
            )
            p = subprocess.run(
                ["sudo", "-n", PERF, "report", "-i", out + ".data", "--no-children", "--sort", "dso,sym", "--percent-limit", "0.8", "--stdio"],
                capture_output=True, text=True,
            )
            for line in [l for l in p.stdout.splitlines() if re.match(r"^\s+\d+\.\d+%", l)][:30]:
                print("    " + line.strip()[:110])
        self.runs.clear()


perf = Perf()


def pinned(cmd, cpu):
    return (["taskset", "-c", cpu] if cpu else []) + cmd


def zspd(*args):
    p = subprocess.run([ZSPD, *args], capture_output=True, text=True)
    if p.returncode:
        raise SystemExit(f"zspd {args}: {p.stderr}")
    return p.stdout.strip()


class Node:
    def __init__(self, root, name, mode, *options, env=None, cpu=None):
        self.dir, self.log_path = os.path.join(root, name), os.path.join(root, name + ".log")
        self.name, self.mode, self.options, self.env, self.cpu = name, mode, list(options), env or {}, cpu

    def start(self):
        self.log = open(self.log_path, "a")
        self.p = subprocess.Popen(
            pinned([ZSPD, self.mode, self.dir, "--listen=127.0.0.1:0", *self.options], self.cpu),
            stdout=subprocess.PIPE, stderr=self.log, text=True, env={**os.environ, **self.env},
        )
        procs.append(self.p)
        said = self.p.stdout.readline()
        m = re.match(r"(\w{64}) listening on ws://(\S+)", said)
        if not m:
            raise SystemExit(f"zspd {self.mode} did not start: it said {said!r}; see {self.log_path}")
        self.key, self.address = m.groups()
        perf.attach(self.name, self.p.pid)
        return self

    def token(self):
        return os.path.join(self.dir, "token")

    def said(self):
        with open(self.log_path) as f:
            return f.read()


class Workerd:
    """The relay on Durable Objects, under workerd, as tests/end_to_end.py's Cloud runs it."""

    def __init__(self, root, cpu=None):
        self.root, self.cpu = root, cpu

    def start(self):
        kept = tempfile.mkdtemp(prefix="relay-", dir=self.root)
        self.p = subprocess.Popen(
            pinned(["node", os.path.join(ROOT, "relay", "dev.mjs")], self.cpu), stdout=subprocess.PIPE, text=True,
            env={**os.environ, "TMPDIR": kept, "TMP": kept, "TEMP": kept},
            stderr=open(os.path.join(self.root, "workerd.log"), "a"), start_new_session=True,
        )
        self.p.group = True
        procs.append(self.p)
        said = self.p.stdout.readline()
        m = re.match(r"(\w{64}) listening on ws://(\S+)", said)
        if not m:
            raise SystemExit(f"the relay under workerd did not start: it said {said!r}")
        self.key, self.address = m.groups()
        return self


def end(p):
    if p.poll() is None:
        if getattr(p, "group", False):
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        else:
            p.kill()
    p.wait()


def calls(*args, cpu=None, row=""):
    """Runs bench-calls, and gives back the rows it says: only the one named `row`, if one is."""
    p = subprocess.Popen(pinned([CALLS, *args], cpu), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env={**os.environ, "BENCH_CALLS_ONLY": row})
    perf.attach("caller", p.pid)
    out, err = p.communicate(timeout=900)
    if p.returncode:
        raise SystemExit(f"bench-calls {args[0]}: {err.strip()}")
    return [json.loads(l) for l in out.splitlines() if l.startswith("{")]


def inproc(args):
    return calls("inproc", str(args.calls), str(args.window), args.sizes, cpu=args.cpu[0], row=args.row)


def socket_(args, root):
    os.makedirs(root, exist_ok=True)
    a = Node(root, "s", "run", "--no-udp", cpu=args.cpu[1])
    zspd("create", a.dir)
    a.start()
    return calls("socket", a.address, a.token(), str(args.calls), str(args.window), args.sizes, cpu=args.cpu[0], row=args.row)


def relay(args, root, kind):
    os.makedirs(root, exist_ok=True)
    if kind == "workerd":
        r = Workerd(root, cpu=args.cpu[2]).start()
    else:
        r = Node(root, "r", "serve", "--no-udp", cpu=args.cpu[2]).start()
    url = "ws://127.0.0.1:" + r.address.split(":")[-1]
    a_dir, b_dir = os.path.join(root, "a"), os.path.join(root, "b")
    sid = zspd("create", a_dir)
    zspd("relay", a_dir, r.key, url)
    zspd("admit", a_dir, zspd("key", b_dir), "1")
    zspd("join", b_dir, sid, r.key, url)
    b_key = zspd("key", b_dir)[:64]
    b = Node(root, "b", "run", "--no-udp", cpu=args.cpu[3]).start()
    own = not args.row or args.row == f"relay ({kind}) A host>B host"
    env = {"ZSP_CALLS": f"{b_key},{args.calls},{args.window},{args.sizes}"} if own else {}
    a = Node(root, "a", "run", "--no-udp", env=env, cpu=args.cpu[1]).start()
    deadline = time.monotonic() + 600
    while own and "bench: calls over" not in a.said():
        if time.monotonic() > deadline or a.p.poll() is not None:
            raise SystemExit(f"A's calls through the relay never finished: see {a.log_path}")
        time.sleep(0.2)
    rows = []
    for line in a.said().splitlines() if own else []:
        if line.startswith("bench calls "):
            row = json.loads(line[len("bench calls "):])
            row["row"] = f"relay ({kind}) A host>B host"
            rows.append(row)
    name = f"relay ({kind}) client>A>B host"
    if not args.row or args.row == name:
        rows += calls("socket", a.address, a.token(), str(args.calls), str(args.window), args.sizes, b_key, name, cpu=args.cpu[0])
    return rows


def floor(args, root):
    rows = []
    for kind in ("unix", "tcp"):
        at = os.path.join(root, "floor.sock") if kind == "unix" else str(free_port())
        server = subprocess.Popen(pinned([CALLS, "floor-serve", kind, at], args.cpu[1]), stdout=subprocess.PIPE, text=True)
        procs.append(server)
        server.stdout.readline()
        rows += calls("floor", kind, at, str(args.calls), args.sizes, cpu=args.cpu[0])
        end(server)
    return rows


def free_port():
    import socket

    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def target_of(row):
    name = row["row"]
    for k, t in TARGETS.items():
        if name.startswith(k):
            return t
    return None


def table(rows):
    print(f"\n  {'transport':<34} {'bytes':>5} {'p50 µs':>8} {'p90':>8} {'p99':>8} {'max':>9} {'calls/s':>8} {'piped/s':>8}  target")
    for r in rows:
        t = target_of(r)
        verdict = ""
        if t:
            verdict = f"{t[0]}–{t[1]} µs " + ("met" if r["p50"] <= t[1] else f"over, {r['p50'] / t[1]:.2f}×")
        piped = f"{r['pipe_per_s']:>8.0f}" if r.get("pipe_per_s") else f"{'-':>8}"
        faults = f"  ({r['faults']} faults)" if r.get("faults") else ""
        print(
            f"  {r['row']:<34} {r['size']:>5} {r['p50']:>8.1f} {r['p90']:>8.1f} {r['p99']:>8.1f} {r['max']:>9.1f} {r['seq_per_s']:>8.0f} {piped}  {verdict}{faults}"
        )
    print(f"\n  each the round trip of a whole call, of {rows[0]['n'] if rows else 0} after 1,000 to warm; piped/s with {rows[0].get('window', 0) if rows else 0} under way at once")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--calls", type=int, default=10000)
    ap.add_argument("--window", type=int, default=32)
    ap.add_argument("--sizes", default="16+4096")
    ap.add_argument("--cpus", default="", help="cores to pin to, one for each process: caller, zspd/A, relay, B")
    ap.add_argument("--relay", default="zspd", choices=["zspd", "workerd", "both"])
    ap.add_argument("--only", default="inproc,socket,relay,floor")
    ap.add_argument("--json", help="also write the rows here")
    ap.add_argument("--row", default="", help="only the row of this name, as the table says it")
    ap.add_argument("--perf", action="store_true", help="where each call's time went, for one --row, with --window 0")
    ap.add_argument("--dir", default=None, help="where the temporary directories go")
    args = ap.parse_args()
    cpus = [c for c in args.cpus.split(",") if c]
    args.cpu = (cpus + [None] * 4)[:4] if cpus else [None] * 4
    if cpus and len(cpus) < 4:
        args.cpu = [cpus[i % len(cpus)] for i in range(4)]
    only = set(args.only.split(","))
    root = tempfile.mkdtemp(prefix="zsp-calls-", dir=args.dir)
    if args.perf:
        if not args.row or args.window != 0 or "+" in args.sizes:
            raise SystemExit("--perf is for one --row, one size, and --window 0")
        perf.on, perf.root = True, root
        only &= {args.row.split()[0]}
    rows = []
    try:
        if "inproc" in only:
            rows += inproc(args)
        if "socket" in only:
            rows += socket_(args, os.path.join(root, "socket"))
        if "relay" in only:
            for kind in (["zspd", "workerd"] if args.relay == "both" else [args.relay]):
                rows += relay(args, os.path.join(root, "relay-" + kind), kind)
                for p in procs:
                    end(p)
                procs.clear()
        if "floor" in only:
            rows += floor(args, root)
            clock = calls("clock", cpu=args.cpu[0])[0]
        for p in procs:
            end(p)
        if args.perf:
            table(rows)
            # Each process made or passed on every call: its own, the warming 1,000, and the one or two that find the way.
            perf.report(args.calls + 1001)
            return
    finally:
        for p in procs:
            end(p)
        subprocess.run(["sudo", "-n", "rm", "-rf", root] if args.perf else ["rm", "-rf", root])
    table(rows)
    if "floor" in only:
        print(f"  reading the clock: core:time's {clock['core_time_ns']:.0f} ns, the C library's {clock['libc_ns']:.0f} ns")
    if args.json:
        with open(args.json, "w") as f:
            json.dump(rows, f, indent=1)


if __name__ == "__main__":
    main()
