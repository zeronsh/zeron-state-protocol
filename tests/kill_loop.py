"""A node killed outright, again and again, as it writes, rolls segments and checkpoints: after each start, every write it
acknowledged is there, in its space and in its local one alike, and the stores open. Run by ./x test against a zspd
with small segments (ZSPD_SMALL), so that rolls and checkpoints come many times a second: python3 tests/kill_loop.py
[rounds]

Killed, not stopped: SIGKILL, or TerminateProcess on Windows, mid-whatever. What was acknowledged is kept; what was
not may be lost, a stretch from the end of what was written, as zspd hands its log's writes to a thread of its own (see
SPEC.md, Durable). A row whose put was lost is forgotten, and put again as a new row. This holds the order of what a
node does to what a crash of it alone may leave; tests in zsp (power_test.odin) hold it to what power lost leaves."""

import os, random, re, shutil, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "clients", "python"))
import zsp

BIN = os.environ.get("ZSPD_SMALL", os.path.join(ROOT, "build", "zspd-small.exe" if os.name == "nt" else "zspd-small"))
ROUNDS = int(sys.argv[1]) if len(sys.argv) > 1 else 16
ROWS = 300  # rows written and written again, so that segments fill with the dead and are evacuated


def zspd(*args):
    p = subprocess.run([BIN, *args], capture_output=True, text=True)
    if p.returncode:
        raise SystemExit(f"zspd {args}: {p.stderr}")
    return p.stdout.strip()


def start(d, log):
    """The node, and a client of its space and one of its local space, which never leaves the device: each is held to
    the same."""
    p = subprocess.Popen([BIN, "run", d, "--listen=127.0.0.1:0", "--no-udp"], stdout=subprocess.PIPE, stderr=log, text=True)
    line = p.stdout.readline()
    m = re.match(r"(\w{64}) listening on ws://(\S+)", line)
    if not m:
        p.kill()
        p.wait()
        raise AssertionError("the node did not start again: " + line)
    with open(os.path.join(d, "token"), "rb") as f:
        token = f.read()
    return p, {where: zsp.Client(m.group(2), token, timeout=30, local=where == "local") for where in WHERE}


WHERE = ("space", "local")


def main():
    # As ./x selftest asks, that ./x crash says a kill loop's seed that fails.
    if os.environ.get("ZSP_SWEEP_FAIL", "") == os.environ.get("ZSP_SEED"):
        raise SystemExit("seed %s failing, as ZSP_SWEEP_FAIL asks" % os.environ["ZSP_SEED"])
    random.seed(int(os.environ.get("ZSP_SEED", "0")) or None)
    tmp = tempfile.mkdtemp(prefix="zsp-kill-")
    d = os.path.join(tmp, "a")
    zspd("create", d)
    log = open(os.path.join(tmp, "a.log"), "a")
    ids = {w: {} for w in WHERE}  # n -> row id
    written = {w: {} for w in WHERE}  # n -> [(seq, value)] in order
    acked_total = 0
    writes_acked = {w: {} for w in WHERE}  # n -> the latest of its writes acknowledged
    try:
        for round in range(ROUNDS):
            p, cs = start(d, log)
            for where, c in cs.items():
                c.until(lambda: 1 in c.scopes, 30)
                # What it holds is what was acknowledged before, or later: each row's value the last acknowledged or one
                # written after it.
                c.watch(1, 1, "k")
                c.until(lambda: 1 in c.windows, 60)
                held = {}
                for _, row, values in c.list(1, "k"):
                    held[row] = values.get(16)
                for n, writes in written[where].items():
                    acked = [i for i, (seq, _) in enumerate(writes) if seq <= writes_acked[where][n]] if n in writes_acked[where] else []
                    if not acked:
                        continue
                    later = {v for _, v in writes[acked[-1]:]}
                    got = held.get(ids[where][n])
                    assert got in later, f"round {round}: {where} row {n} holds {got and got[:12]!r}, which is none of what was written since its acknowledged {writes[acked[-1]][1][:12]!r}"
                # Writes from now on are this start's: what earlier ones left is held, and nothing acknowledged since. A
                # row not there was never acknowledged (else the check above failed): its put was lost, and with it the
                # row, so that a write of its slot now would go to a row that does not exist, and is never listed.
                for n in list(written[where]):
                    got = held.get(ids[where][n])
                    if got is None:
                        del ids[where][n]
                        del written[where][n]
                    else:
                        written[where][n] = [(0, got)]
                writes_acked[where] = {n: 0 for n in written[where] if written[where][n]}
            seqs = {w: {} for w in WHERE}  # seq -> n
            until = time.monotonic() + random.uniform(0.3, 1.2)
            while time.monotonic() < until:
                where = random.choice(WHERE)
                c = cs[where]
                n = random.randrange(ROWS)
                value = os.urandom(random.choice((200, 2000, 6000)))
                if n in ids[where]:
                    c.write((ids[where][n], 16, zsp.VALUE, value))
                else:
                    ids[where][n] = c.put(1, "k", n, [value])
                written[where].setdefault(n, []).append((c.seq, value))
                seqs[where][c.seq] = n
                if c.seq - c.acked > 64:
                    c.until(lambda: c.seq - c.acked <= 32, 30)
            for c in cs.values():
                c.drain(random.uniform(0, 0.08))  # perhaps mid-sync, perhaps just after
            p.kill()
            p.wait()
            for where, c in cs.items():
                for seq, n in seqs[where].items():
                    if seq <= c.acked:
                        writes_acked[where][n] = max(writes_acked[where].get(n, 0), seq)
                acked_total += sum(1 for seq in seqs[where] if seq <= c.acked)
                c.sock.close()
        p, cs = start(d, log)
        for c in cs.values():
            c.until(lambda: 1 in c.scopes, 30)
        p.kill()
        p.wait()
        print(f"ok   killed {ROUNDS} times as it wrote, in its space and its local one, {acked_total} writes acknowledged, every one kept")
    finally:
        log.close()
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    # `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
    if os.environ.get("ZSP_FAIL"):
        sys.exit("failing, as ZSP_FAIL asks")
    main()
