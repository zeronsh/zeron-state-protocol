import os, random, re, shutil, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "clients", "python"))
import zsp

BIN = os.environ.get("ZSPD_SMALL", os.path.join(ROOT, "build", "zspd-small.exe" if os.name == "nt" else "zspd-small"))
ROUNDS = int(sys.argv[1]) if len(sys.argv) > 1 else 16
ROWS = 300


def zspd(*args):
    p = subprocess.run([BIN, *args], capture_output=True, text=True)
    if p.returncode:
        raise SystemExit(f"zspd {args}: {p.stderr}")
    return p.stdout.strip()


def start(d, log):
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
    if os.environ.get("ZSP_SWEEP_FAIL", "") == os.environ.get("ZSP_SEED"):
        raise SystemExit("seed %s failing, as ZSP_SWEEP_FAIL asks" % os.environ["ZSP_SEED"])
    random.seed(int(os.environ.get("ZSP_SEED", "0")) or None)
    tmp = tempfile.mkdtemp(prefix="zsp-kill-")
    d = os.path.join(tmp, "a")
    zspd("create", d)
    log = open(os.path.join(tmp, "a.log"), "a")
    ids = {w: {} for w in WHERE}
    written = {w: {} for w in WHERE}
    acked_total = 0
    writes_acked = {w: {} for w in WHERE}
    try:
        for round in range(ROUNDS):
            p, cs = start(d, log)
            for where, c in cs.items():
                c.until(lambda: 1 in c.scopes, 30)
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
                for n in list(written[where]):
                    got = held.get(ids[where][n])
                    if got is None:
                        del ids[where][n]
                        del written[where][n]
                    else:
                        written[where][n] = [(0, got)]
                writes_acked[where] = {n: 0 for n in written[where] if written[where][n]}
            seqs = {w: {} for w in WHERE}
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
                c.drain(random.uniform(0, 0.08))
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
    if os.environ.get("ZSP_FAIL"):
        sys.exit("failing, as ZSP_FAIL asks")
    main()
