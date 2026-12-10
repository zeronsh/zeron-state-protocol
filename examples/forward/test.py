import hashlib
import os
import random
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
from zspd import ROOT, Device, zspd


class Thread(threading.Thread):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.failed = None

    failures = []

    def run(self):
        try:
            super().run()
        except BaseException as e:
            import traceback

            traceback.print_exc()
            self.failed = e
            Thread.failures.append(e)

    def join(self, timeout=None):
        super().join(timeout)
        if self.failed is not None:
            if self.failed in Thread.failures:
                Thread.failures.remove(self.failed)
            raise self.failed

    @staticmethod
    def check():
        if Thread.failures:
            raise Thread.failures[0]


FORWARD = os.path.join(ROOT, "build", "forward" + (".exe" if os.name == "nt" else ""))


class Server:
    def __init__(self, stalled=False):
        self.stalled, self.stop = stalled, False
        self.sock = socket.create_server(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.held = []
        self.notes = []
        Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while not self.stop:
            try:
                c, _ = self.sock.accept()
            except OSError:
                return
            if self.stalled:
                self.held.append(c)
                continue
            Thread(target=self.echo, args=(c,), daemon=True).start()

    def echo(self, c):
        heard = said = 0
        peer = None
        with c:
            try:
                peer = c.getpeername()
                while data := c.recv(1 << 16):
                    heard += len(data)
                    c.sendall(data)
                    said += len(data)
                c.shutdown(socket.SHUT_WR)
            except OSError as e:
                self.notes.append(f"the echo's connection from {peer} ended with {e!r}, having heard {heard} bytes and said {said}")

    def close(self):
        self.stop = True
        self.sock.close()
        for c in self.held:
            c.close()


def start(log, *args):
    with open(log, "w") as said:
        p = subprocess.Popen([FORWARD, *map(str, args)], stdout=subprocess.PIPE, stderr=said, text=True)
    key = re.match(r"(\w{64}) ready", p.stdout.readline())
    assert key, "forward did not start"
    return p, key[1]


def listening(p, n):
    return [int(re.match(r"listening on 127\.0\.0\.1:(\d+) for ", p.stdout.readline())[1]) for _ in range(n)]


def stop(p):
    p.kill()
    p.wait()


def connect(port):
    return socket.create_connection(("127.0.0.1", port), timeout=20)


def reachable(port, within=30):
    until = time.monotonic() + within
    while time.monotonic() < until:
        try:
            with connect(port) as s:
                s.settimeout(2)
                s.sendall(b"ping")
                if s.recv(4) == b"ping":
                    return
        except OSError:
            pass
        time.sleep(0.2)
    raise AssertionError("the devices never reached each other")


def pattern(n, seed):
    out = bytearray(n)
    x = seed
    for i in range(0, n, 4096):
        x = (x * 6364136223846793005 + 1442695040888963407) % (1 << 64)
        out[i : i + 4096] = x.to_bytes(8, "little") * 512
    return bytes(out[:n])


def bulk(port, size):
    data = pattern(size, size)
    got = bytearray()
    sent = 0
    with connect(port) as s:
        here = s.getsockname()

        def send():
            nonlocal sent
            try:
                while sent < size:
                    sent += s.send(data[sent : sent + (1 << 18)])
                s.shutdown(socket.SHUT_WR)
            except OSError as e:
                raise AssertionError(f"bulk from {here}: sending failed with {e!r}, {sent} of {size} bytes sent and {len(got)} read back") from e

        sender = Thread(target=send)
        sender.start()
        failed = []
        try:
            while chunk := s.recv(1 << 18):
                got += chunk
        except OSError as e:
            failed.append(f"reading back failed with {e!r}, {len(got)} of {size} bytes read back and {sent} sent")
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        try:
            sender.join()
        except AssertionError as e:
            failed.insert(0, str(e).removeprefix(f"bulk from {here}: "))
        if failed:
            raise AssertionError(f"bulk from {here}: " + "; and ".join(failed))
    assert hashlib.sha256(got).digest() == hashlib.sha256(data).digest(), f"{len(got)} of {size} bytes came back as sent"


def half_close(port):
    with connect(port) as s:
        s.sendall(b"one way")
        s.shutdown(socket.SHUT_WR)
        got = b""
        while chunk := s.recv(1024):
            got += chunk
        assert got == b"one way", got


def held_back(port, stalled):
    with connect(port) as s:
        s.settimeout(3)
        block, sent = b"x" * (1 << 16), 0
        try:
            while sent < 256 << 20:
                sent += s.send(block)
        except (TimeoutError, socket.timeout):
            pass
        assert stalled.held, "the stalled server was never reached"
        assert sent < 96 << 20, f"{sent >> 20} MiB went into a connection nobody reads"
        return sent


def unused():
    why = None
    for _ in range(200):
        port = random.randrange(20000, 32000)
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            try:
                s.bind(("127.0.0.1", port))
            except OSError as e:
                why = e
                continue
        return port
    raise RuntimeError(f"no port from 20000 to 32000 could be bound, in 200 tries: the last refused with {why}")


def waits_for_cores(pids):
    waited = {}
    for pid in pids:
        try:
            tids = [str(threading.get_native_id())] if pid == os.getpid() else os.listdir(f"/proc/{pid}/task")
        except OSError:
            continue
        for tid in tids:
            try:
                with open(f"/proc/{pid}/task/{tid}/schedstat") as f:
                    waited[(pid, tid)] = int(f.read().split()[1]) / 1e9
            except (OSError, IndexError, ValueError):
                pass
    return waited


def refused(port, pids):
    before = waits_for_cores(pids)
    started = time.monotonic()
    with connect(port) as s:
        s.settimeout(20)
        try:
            s.sendall(b"anyone?")
            assert s.recv(16) == b""
        except (ConnectionResetError, ConnectionAbortedError, BrokenPipeError):
            pass
    took = time.monotonic() - started
    most = {}
    for (pid, tid), w in waits_for_cores(pids).items():
        most[pid] = max(most.get(pid, 0.0), w - before.get((pid, tid), 0.0))
    waited = sum(most.values())
    assert took - waited < 5, f"a refusal took {took:.1f} s, of which the threads of the devices, the relay and this test waited {waited:.2f} s for a core"


def main(root, direct):
    options = [] if direct else ["--no-udp"]
    relay = Device(os.path.join(root, "relay")).run("serve")
    a, b, c = (Device(os.path.join(root, name)) for name in "abc")
    zspd("create", a.dir)
    zspd("relay", a.dir, relay.name, "ws://" + relay.address)
    zspd("admit", a.dir, b.key, "1")
    zspd("scope", a.dir)
    zspd("admit", a.dir, c.key, "2")
    with open(os.path.join(a.dir, "space")) as f:
        space = f.read().strip()
    zspd("join", b.dir, space, relay.name, "ws://" + relay.address)
    echo, stalled = Server(), Server(stalled=True)
    nothing = unused()
    to = {name: f"127.0.0.1:{port}" for name, port in (("echo", echo.port), ("stalled", stalled.port), ("nothing", nothing), ("unallowed", 1))}
    procs = []
    logs = {"B, which connects to what is called for": os.path.join(root, "b.log"), "A, which accepts and calls": os.path.join(root, "a.log")}
    failed = True
    try:
        served, b_key = start(logs["B, which connects to what is called for"], b.dir, *(f"--allow={to[name]}" for name in ("echo", "stalled", "nothing")), *options)
        procs.append(served)
        targets = [(b_key, to["echo"]), (b_key, to["stalled"]), (b_key, to["nothing"]), (b_key, to["unallowed"]), (c.key[:64], to["echo"])]
        client, _ = start(logs["A, which accepts and calls"], a.dir, *(f"--connect=0/{device}/{where}" for device, where in targets), *options)
        procs.append(client)
        port, port_stalled, port_nothing, port_unallowed, port_c = listening(client, len(targets))

        reachable(port)
        bulk(port, 24 << 20)
        def many():
            if os.environ.get("ZSP_FAIL"):
                raise AssertionError("failing, as ZSP_FAIL asks")
            bulk(port, 2 << 20)

        threads = [Thread(target=many) for _ in range(8)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        half_close(port)
        with connect(port) as s:
            for i in range(200):
                want = b"%d." % i
                s.sendall(want)
                got = b""
                while len(got) < len(want):
                    got += s.recv(64)
                assert got == want, (got, want)
        sent = held_back(port_stalled, stalled)
        pids = (client.pid, served.pid, relay.process.pid, os.getpid())
        refused(port_nothing, pids)
        refused(port_unallowed, pids)
        refused(port_c, pids)
        bulk(port, 1 << 20)
        failed = False
        return sent
    finally:
        for p in procs:
            stop(p)
        relay.stop()
        echo.close()
        stalled.close()
        if failed:
            for name, log in logs.items():
                if os.path.exists(log):
                    with open(log) as f:
                        print(f"--- forward {name} ({'direct' if direct else 'through the relay'}) said:\n{f.read()}", file=sys.stderr)
            print("--- the echo server noted:", *echo.notes, sep="\n", file=sys.stderr)


if __name__ == "__main__":
    for direct in (False, True):
        root = tempfile.mkdtemp(prefix="zsp-forward-")
        try:
            sent = main(root, direct)
            Thread.check()
            print(f"ok   forward, {'direct' if direct else 'through the relay'}: a reader that never reads held {sent >> 20} MiB")
        finally:
            shutil.rmtree(root, ignore_errors=True)
