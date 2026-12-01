"""TCP forwarding built on calls, outside the host (examples/forward): python3 examples/forward/test.py

A relay and two devices: B serves "forward" to a TCP server here, and A listens, each connection a call to B. Through
the relay, then over a direct link: bytes both ways, whole and in order; a half-close; a reader that never reads holding
the writer back, rather than everything piling up between; a refusal; and what the roster does not allow.
"""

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
from zspd import ROOT, Device, zspd  # noqa: E402


class Thread(threading.Thread):
    """A thread whose failure is the test's: raised again where it is joined, rather than only printed, as Python does
    with what a thread raises, letting the test pass."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.failed = None

    failures = []  # of threads not yet joined: what the test fails of at its end, though it never joins them

    def run(self):
        try:
            super().run()
        except BaseException as e:
            import traceback

            traceback.print_exc()  # said at once, as Python says it of any thread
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
        """Raises what any thread raised that was never joined, as the end of a test that ran it."""
        if Thread.failures:
            raise Thread.failures[0]


FORWARD = os.path.join(ROOT, "build", "forward" + (".exe" if os.name == "nt" else ""))


class Server:
    """A TCP server on a thread: echoes each connection, or with `stalled`, never reads it. How each echoed connection
    ended, if not as it should, it notes, to be said should the test fail."""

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
                self.held.append(c)  # read never, closed at the end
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
                c.shutdown(socket.SHUT_WR)  # said all, once the other has
            except OSError as e:
                # Reset: as a probe that gave up waiting may be, as reachable's first may; noted all the same.
                self.notes.append(f"the echo's connection from {peer} ended with {e!r}, having heard {heard} bytes and said {said}")

    def close(self):
        self.stop = True
        self.sock.close()
        for c in self.held:
            c.close()


def start(log, *args):
    """A forward, what it says on stderr (why it reset or refused anything) kept in `log`, to be said should the test
    fail."""
    with open(log, "w") as said:
        p = subprocess.Popen([FORWARD, *map(str, args)], stdout=subprocess.PIPE, stderr=said, text=True)
    key = re.match(r"(\w{64}) ready", p.stdout.readline())
    assert key, "forward did not start"
    return p, key[1]


def listening(p, n):
    """The ports a forward listens at, as it says them, in the order of its --connect."""
    return [int(re.match(r"listening on 127\.0\.0\.1:(\d+) for ", p.stdout.readline())[1]) for _ in range(n)]


def stop(p):
    p.kill()
    p.wait()


def connect(port):
    return socket.create_connection(("127.0.0.1", port), timeout=20)


def reachable(port, within=30):
    """Waits until a connection through the forward is echoed: the devices have found each other."""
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
    """Sends `size` bytes and reads them back at once, each way on its own thread: whole, in order. What fails says
    which way it failed, and how far each way had got."""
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
                s.shutdown(socket.SHUT_RDWR)  # what the sender waits on ends, so that it is joined
            except OSError:
                pass
        # Joined whichever way reading went: what the sender met is said too, and is often what came first.
        try:
            sender.join()
        except AssertionError as e:
            failed.insert(0, str(e).removeprefix(f"bulk from {here}: "))
        if failed:
            raise AssertionError(f"bulk from {here}: " + "; and ".join(failed))
    assert hashlib.sha256(got).digest() == hashlib.sha256(data).digest(), f"{len(got)} of {size} bytes came back as sent"


def half_close(port):
    """Said all, the other side still answers, then says all itself."""
    with connect(port) as s:
        s.sendall(b"one way")
        s.shutdown(socket.SHUT_WR)
        got = b""
        while chunk := s.recv(1024):
            got += chunk
        assert got == b"one way", got


def held_back(port, stalled):
    """A reader that never reads: what the writer gets away with is bounded by windows and buffers, not by the size of
    what it would send."""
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
    """A port nothing listens at, and that no socket asking for any port is given meanwhile, as the forward's own
    listeners are: one below where every system's ephemeral ports begin (32768 on Linux, 49152 on macOS and Windows)."""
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


class Control:
    """Sleeps 2 ms at a time beside a timed check, keeping how late it woke at worst on a busy machine."""

    NAP = 0.002

    def __init__(self):
        self.late = []
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)

    def __enter__(self):
        self.began = time.monotonic()
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        self.thread.join()

    def run(self):
        last = self.began
        while True:
            time.sleep(self.NAP)
            now = time.monotonic()
            self.late.append(max(now - last - self.NAP, 0))
            last = now
            if self.stop.is_set():
                return

    def worst(self):
        return max(self.late)


def refused(port):
    """Nothing listens there, or it is not allowed, or the roster does not let the call be made: the connection here is
    closed or reset, at once, and nothing comes back."""
    with Control() as control:
        started = time.monotonic()
        with connect(port) as s:
            s.settimeout(20)
            try:
                s.sendall(b"anyone?")
                assert s.recv(16) == b""
            except (ConnectionResetError, ConnectionAbortedError, BrokenPipeError):
                pass
        took = time.monotonic() - started
    assert took - control.worst() < 5, f"a refusal took {took:.1f} s (control {control.worst():.1f} s at worst)"


def main(root, direct):
    options = [] if direct else ["--no-udp"]
    relay = Device(os.path.join(root, "relay")).run("serve")
    a, b, c = (Device(os.path.join(root, name)) for name in "abc")
    zspd("create", a.dir)  # scope 1
    zspd("relay", a.dir, relay.name, "ws://" + relay.address)
    zspd("admit", a.dir, b.key, "1")
    zspd("scope", a.dir)  # 2, and C's only: in scope 1 it may not be called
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
            if os.environ.get("ZSP_FAIL"):  # as `./x selftest` sets it: a thread's failure is the test's
                raise AssertionError("failing, as ZSP_FAIL asks")
            bulk(port, 2 << 20)

        threads = [Thread(target=many) for _ in range(8)]  # many calls at once
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        half_close(port)
        # Many small round trips, as something interactive makes: each answered, in order.
        with connect(port) as s:
            for i in range(200):
                want = b"%d." % i
                s.sendall(want)
                got = b""
                while len(got) < len(want):
                    got += s.recv(64)
                assert got == want, (got, want)
        sent = held_back(port_stalled, stalled)
        refused(port_nothing)
        refused(port_unallowed)
        refused(port_c)
        # And all the while, the others go on.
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
            # What each forward said of what it reset or refused, and how the echo's connections ended: the cause of a
            # connection here reset, named, whichever hop it was.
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
            Thread.check()  # what the servers' threads raised, which nothing joins
            print(f"ok   forward, {'direct' if direct else 'through the relay'}: a reader that never reads held {sent >> 20} MiB")
        finally:
            shutil.rmtree(root, ignore_errors=True)
