import json, os, queue, re, shutil, signal, socket, struct, subprocess, sys, tempfile, threading, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "clients", "python"))
import zsp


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


BIN = os.environ.get("ZSPD", os.path.join(ROOT, "build", "zspd.exe" if os.name == "nt" else "zspd"))
TMP = os.path.realpath(tempfile.mkdtemp(prefix="zsp-"))
procs = []
HANDSHAKE_WAIT = 15


def zspd(*args):
    p = subprocess.run([BIN, *args], capture_output=True, text=True)
    if p.returncode:
        raise SystemExit(f"zspd {args}: {p.stderr}")
    return p.stdout.strip()


class Node:
    def __init__(self, name, mode="run", *options):
        self.dir = os.path.join(TMP, name)
        self.name, self.mode, self.options = name, mode, list(options)
        self.listen = "127.0.0.1:0"
        self.p = None

    def start(self):
        out = open(os.path.join(TMP, self.name + ".log"), "a")
        self.p = subprocess.Popen(
            [BIN, self.mode, self.dir, "--listen=" + self.listen, "--verbose", *self.options], stdout=subprocess.PIPE, stderr=out, text=True
        )
        procs.append(self.p)
        line = self.p.stdout.readline()
        self.key, self.address = re.match(r"(\w{64}) listening on ws://(\S+)", line).groups()
        self.listen = self.address
        return self

    def stop(self):
        self.p.kill()
        self.p.wait()

    def client(self):
        with open(os.path.join(self.dir, "token"), "rb") as f:
            return zsp.Client(self.address, f.read())

    def log(self):
        with open(os.path.join(TMP, self.name + ".log")) as f:
            return f.read()


GROUP = {"creationflags": subprocess.CREATE_NEW_PROCESS_GROUP} if os.name == "nt" else {"start_new_session": True}


def end(p):
    if getattr(p, "group", False) and p.poll() is None:
        if os.name == "nt":
            subprocess.run(["taskkill", "/F", "/T", "/PID", str(p.pid)], capture_output=True)
        else:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
    elif p.poll() is None:
        p.kill()
    p.wait()


class Cloud:
    def start(self, **env):
        self.token = env.get("ACCESS_TOKEN", "")
        live = os.environ.get("ZSP_CLOUD")
        if live:
            request = urllib.request.Request(live, headers={"User-Agent": "zsp-test"})
            self.key = urllib.request.urlopen(request).read().decode().strip()
            self.url, self.token, self.p = live.replace("http", "ws", 1), os.environ["ZSP_CLOUD_TOKEN"], None
            return self
        kept = tempfile.mkdtemp(prefix="relay-", dir=TMP)
        self.p = subprocess.Popen(
            ["node", os.path.join(ROOT, "relay", "dev.mjs")], stdout=subprocess.PIPE, text=True,
            env={**os.environ, "TMPDIR": kept, "TMP": kept, "TEMP": kept, **env},
            stderr=open(os.path.join(TMP, "cloud.log"), "a"), **GROUP,
        )
        self.p.group = True
        procs.append(self.p)
        said = self.p.stdout.readline()
        started = re.match(r"(\w{64}) listening on ws://(\S+)", said)
        assert started, f"the relay under workerd did not start: it said {said!r}, and cloud.log says why"
        self.key, self.address = started.groups()
        self.url = "ws://" + self.address
        return self

    def keeps(self, space):
        if self.p is None:
            return True
        url = "http://" + self.address + "/" + space + "?stats"
        return json.loads(urllib.request.urlopen(url).read())["storage"]["rowsWritten"] > 0

    def holds_roster(self, space, serial):
        if self.p is None:
            return True
        url = "http://" + self.address + "/" + space + "?stats"
        return json.loads(urllib.request.urlopen(url).read()).get("node", {}).get("roster", 0) >= serial


def read_kept(path):
    for _ in range(200):
        try:
            with open(path, "rb") as f:
                return f.read()
        except PermissionError:
            time.sleep(0.01)
    with open(path, "rb") as f:
        return f.read()


class Held:
    def __init__(self, f, let_go):
        self.f, self.let_go = f, let_go

    def close(self):
        if not self.f.closed:
            self.let_go(self.f)
            self.f.close()


def hold(path):
    f = open(os.path.join(path, ".lock"), "a+b")
    if os.name == "nt":
        import msvcrt

        def let_go(f):
            os.lseek(f.fileno(), 1 << 30, os.SEEK_SET)
            msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 512)

        os.lseek(f.fileno(), 1 << 30, os.SEEK_SET)
        msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 512)
    elif sys.platform.startswith("linux"):
        import fcntl

        def let_go(f):
            fcntl.fcntl(f, fcntl.F_OFD_SETLK, struct.pack("hhqqi", fcntl.F_UNLCK, os.SEEK_SET, 1 << 30, 512, 0))

        fcntl.fcntl(f, fcntl.F_OFD_SETLK, struct.pack("hhqqi", fcntl.F_WRLCK, os.SEEK_SET, 1 << 30, 512, 0))
    else:
        import fcntl

        def let_go(f):
            fcntl.flock(f, fcntl.LOCK_UN)

        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    return Held(f, let_go)


def eventually(what, f, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if f():
            return
        time.sleep(0.02)
    raise AssertionError("never: " + what)


def roster_serial(node):
    with open(os.path.join(node.dir, zspd_space(node), "roster"), "rb") as f:
        r = zsp.Reader(f.read())
    r.take(38)
    r.bytes()
    return r.varint()


def waits_for_cores(*pids):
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


def waited_since(before, *pids):
    most = {}
    for (pid, tid), w in waits_for_cores(*pids).items():
        most[pid] = max(most.get(pid, 0.0), w - before.get((pid, tid), 0.0))
    return sum(most.values())


def median(xs):
    s = sorted(xs)
    return s[len(s) // 2]


class Control:
    def __init__(self, step=0.002):
        self.step = step
        self.stop = threading.Event()
        self.late = []
        self.thread = None

    def __enter__(self):
        self.thread = Thread(target=self.run)
        self.thread.start()
        return self

    def __exit__(self, *args):
        self.stop.set()
        self.thread.join()

    def run(self):
        while not self.stop.is_set():
            began = time.monotonic()
            time.sleep(self.step)
            over = time.monotonic() - began - self.step
            self.late.append(over if over > 0 else 0.0)

    def worst(self):
        return max(self.late, default=0.0)

    def median(self):
        return median(self.late) if self.late else 0.0


def serve(client, scope, method, handler):
    client.serve(scope, method, handler)
    client.fetch(scope, limit=1)


def space(*names, udp=(), relay=None, options=(), partial={}):
    relay = relay or Node(names[0] + "-relay", "serve", "--no-udp").start()
    devices = [Node(n, "run", *options, *([] if n in udp else ["--no-udp"]), *partial.get(n, ())) for n in names]
    sid = zspd("create", devices[0].dir)
    url = getattr(relay, "url", None) or "ws://localhost:" + relay.address.split(":")[1]
    zspd("relay", devices[0].dir, relay.key, url)
    for d in devices[1:]:
        zspd("admit", devices[0].dir, zspd("key", d.dir), "1")
        zspd("join", d.dir, sid, relay.key, url)
    if isinstance(relay, Cloud):
        devices[0].start()
        eventually("the relay keeps the space", lambda: relay.keeps(sid), timeout=120)
    for d in devices:
        if d.p is None:
            d.start()
    for d in devices:
        eventually("every device hears who belongs", lambda: os.path.exists(os.path.join(d.dir, sid, "roster")))
    return relay, devices


def test_runner_says_what_fails():
    assert not os.environ.get("ZSP_FAIL"), "failing, as ZSP_FAIL asks"


def whole(rows, n, slot=16):
    return len(rows) == n and all(slot in values for _, _, values in rows)


def test_sync_through_relay():
    relay, (a, b) = space("a", "b")
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "chat")
    cb.until(lambda: 1 in cb.windows)
    rows = [ca.put(1, "chat", i, [b"message %d" % i]) for i in range(120)]
    ca.until(lambda: ca.acked == ca.seq)
    cb.until(lambda: whole(cb.list(1, "chat"), 120))
    assert [v[16] for _, _, v in cb.list(1, "chat")] == [b"message %d" % i for i in range(120)]

    late = b.client()
    late.watch(1, 1, "chat", limit=50).__class__
    late.until(lambda: 1 in late.windows)
    w = late.windows[1]
    assert len(late.list(1, "chat")) == 50 and (w["before"], w["after"]) == (70, 0), w
    late.watch(2, 1, "chat", limit=50, hi=w["lo"])
    late.until(lambda: 2 in late.windows)
    assert len(late.list(1, "chat")) == 100 and late.windows[2]["before"] == 20

    cb.write((rows[119], 16, zsp.VALUE, b"edited"))
    ca.watch(1, 1, "chat")
    ca.until(lambda: ca.list(1, "chat")[119][2].get(16) == b"edited")
    ca.write((rows[0], 0, zsp.GRAVE, b""))
    cb.until(lambda: len(cb.list(1, "chat")) == 119)

    ca.live(rows[119], 17, b"pieceone", 0, b"hello ")
    ca.live(rows[119], 17, b"pieceone", 6, b"world")
    cb.until(lambda: len(cb.lives) == 2)
    assert cb.lives[1] == (rows[119], 17, b"pieceone", 6, b"world")


def shown_whole(ca, cb, rounds=24, rows=4, width=5, size=4096):
    cb.watch(9, 1, "ready")
    cb.until(lambda: 9 in cb.windows)
    ca.put(1, "ready", 0, [b"here"])
    cb.until(lambda: len(cb.list(1, "ready")) == 1, 30)
    time.sleep(0.3)
    cb.watch(1, 1, "whole")
    cb.until(lambda: 1 in cb.windows)
    ids = [ca.new_id(1) for _ in range(rows)]
    torn, frames = [], [0]

    def looked():
        listed = cb.list(1, "whole")
        tags = {values.get(16 + j, b"none")[:4] for _, _, values in listed for j in range(width)}
        if listed:
            frames[0] += 1
            if len(listed) != rows or len(tags) != 1:
                torn.append((len(listed), sorted(tags)))
        return listed and tags == {b"%04d" % (rounds - 1)}

    for r in range(rounds):
        cells = []
        for i, row in enumerate(ids):
            if r == 0:
                cells.append((row, 1, zsp.PLACE, ca.tag(1, "whole") + struct.pack(">Q", i)))
            cells += [(row, 16 + j, zsp.VALUE, b"%04d" % r + os.urandom(size - 4)) for j in range(width)]
        ca.write(*cells)
    cb.until(looked, 60)
    ca.until(lambda: ca.acked == ca.seq, 30)
    assert not torn, f"of {frames[0]} looks at b's window, {len(torn)} showed part of a commit: {torn[:5]}"


def test_commits_shown_whole_through_relay():
    _, (a, b) = space("wa", "wb")
    shown_whole(a.client(), b.client())


def test_commits_shown_whole_over_a_direct_link():
    relay, (a, b) = space("wd", "we", udp=("wd", "we"))
    eventually("wd links to we", lambda: "linked directly" in a.log() and "linked directly" in b.log())
    ca, cb = a.client(), b.client()
    cb.watch(8, 1, "linked")
    cb.until(lambda: 8 in cb.windows)
    time.sleep(0.3)
    relay.stop()
    shown_whole(ca, cb)


def test_commits_shown_whole_through_durable_object():
    cloud = Cloud().start()
    _, (a, b) = space("wo", "wp", relay=cloud)
    shown_whole(a.client(), b.client())


def test_dial_by_name():
    relay = Node("x-relay", "serve", "--no-udp").start()
    for i in range(12):
        n = Node("x%d" % i, "run", "--no-udp")
        sid = zspd("create", n.dir)
        zspd("relay", n.dir, relay.key, "ws://localhost:" + relay.address.split(":")[1])
        n.start()
        eventually("the relay hears from it", lambda: os.path.exists(os.path.join(relay.dir, sid, "roster")))
        n.stop()


def test_offline_and_crash():
    relay, (a, b) = space("c", "d")
    ca = a.client()
    row = ca.put(1, "notes", 1, [b"one"])
    ca.until(lambda: ca.acked == ca.seq)
    a.stop()
    a.start()
    ca = a.client()
    ca.watch(1, 1, "notes")
    ca.until(lambda: 1 in ca.windows)
    assert ca.list(1, "notes")[0][2][16] == b"one"

    relay.stop()
    ca.put(1, "notes", 2, [b"two"])
    ca.until(lambda: ca.acked == ca.seq)
    cb = b.client()
    cb.watch(1, 1, "notes")
    cb.drain(0.2)
    cb.put(1, "notes", 3, [b"three"])
    relay.start()
    cb.until(lambda: [v[16] for _, _, v in cb.list(1, "notes")] == [b"one", b"two", b"three"], 15)
    ca.until(lambda: len(ca.list(1, "notes")) == 3)
    assert row


def test_direct_links():
    relay, (a, b) = space("e", "f", udp=("e", "f"))
    eventually("e links to f", lambda: "linked directly" in a.log() and "linked directly" in b.log())
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "x")
    cb.until(lambda: 1 in cb.windows)
    time.sleep(0.3)
    relay.stop()
    for i in range(50):
        ca.put(1, "x", i, [os.urandom(2000)])
    cb.until(lambda: len(cb.list(1, "x")) == 50)
    ca.live(ca.list(1, "x")[0][1], 17, b"piecetwo", 0, b"direct")
    cb.until(lambda: cb.lives and cb.lives[0][4] == b"direct")


def test_lan_without_relay():
    a, b = Node("g"), Node("h")
    sid = zspd("create", a.dir)
    zspd("admit", a.dir, zspd("key", b.dir), "1")
    zspd("peer", b.dir, os.path.join(a.dir, sid, "roster"))
    a.start(), b.start()
    eventually("beacons meet", lambda: "linked directly" in a.log() and "linked directly" in b.log())
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "x")
    cb.until(lambda: 1 in cb.windows)
    ca.put(1, "x", 1, [b"no servers"])
    cb.until(lambda: len(cb.list(1, "x")) == 1)
    serve(cb, 1, "wait", lambda device, body: None)
    ca.until(lambda: len(ca.devices) == 2)
    threading.Timer(0.7, b.stop).start()
    called = ca.call(ca.devices[1][0], 1, "wait", timeout=30)
    assert called["fault"] == 4, called


def refused(*args):
    return subprocess.run([BIN, *args], capture_output=True).returncode != 0


def test_permissions():
    relay, (a, b, c) = space("i", "j", "k")
    ca = a.client()
    ca.put(1, "x", 1, [b"before"])
    ca.until(lambda: ca.acked == ca.seq)
    cc = c.client()
    cc.watch(1, 1, "x")
    cc.until(lambda: len(cc.list(1, "x")) == 1)
    held = Thread(target=pause, args=(c.p, 1.5))
    held.start()
    time.sleep(0.05)
    zspd("revoke", a.dir, zspd("key", c.dir))
    ca.put(1, "x", 2, [b"after"])
    cb = b.client()
    cb.watch(1, 1, "x")
    cb.until(lambda: len(cb.list(1, "x")) == 2)
    cc.until(lambda: cc.windows.get(1, {}).get("denied") and 1 not in cc.scopes)
    held.join()
    assert len(cc.rows) == 1

    two = int(zspd("scope", a.dir, "signed"))
    zspd("admit", a.dir, zspd("key", b.dir), str(two), "read")
    cb.until(lambda: two in cb.scopes)
    ca.until(lambda: two in ca.scopes)
    assert cb.scopes[two][0] == zsp.READ | zsp.SAYS_WHOSE and ca.scopes[two][0] & zsp.WRITE
    cb.watch(2, two, "news")
    ca.put(two, "news", 1, [b"signed"])
    cb.until(lambda: len(cb.list(two, "news")) == 1)
    try:
        cb.put(two, "news", 2, [b"forged"])
        cb.drain(1)
        raise SystemExit("a reader wrote")
    except PermissionError:
        pass

    roster = lambda d: read_kept(os.path.join(d.dir, zspd_space(a), "roster"))
    zspd("admin", a.dir, zspd("key", b.dir))
    cb = b.client()
    cb.until(lambda: cb.scopes.get(two, [0])[0] & zsp.WRITE)
    three = int(zspd("scope", b.dir))
    zspd("admit", b.dir, zspd("key", a.dir), str(three))
    ca.until(lambda: three in ca.scopes)
    eventually("a hears of it", lambda: roster(b) == roster(a))
    assert refused("admin", b.dir, zspd("key", c.dir)) and refused("revoke", b.dir, zspd("key", a.dir))
    zspd("admin", a.dir, zspd("key", b.dir), "off")
    eventually("b hears of it", lambda: roster(b) == roster(a))
    assert refused("scope", b.dir)

    for attempt in (lambda: zsp.Client(a.address, b"wrong"),):
        try:
            attempt()
            raise SystemExit("admitted")
        except (PermissionError, ConnectionError):
            pass
    s = socket.create_connection(a.address.split(":"))
    s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\nOrigin: https://evil.example\r\nSec-WebSocket-Key: x\r\n\r\n")
    s.settimeout(2)
    assert s.recv(100) == b""


def test_partial():
    relay, (a, b, c) = space("l", "m", "l-probe", partial={"m": ["--partial"]})
    ca, cb, probe = a.client(), b.client(), c.client()
    probe.watch(1, 1, "feed")
    for i in range(300):
        ca.put(1, "feed", i, [b"x" * 100])
    ca.until(lambda: ca.acked == ca.seq)
    probe.until(lambda: len(probe.list(1, "feed")) == 300, 60)
    cb.watch(1, 1, "feed", limit=40)
    cb.until(lambda: cb.windows.get(1, {}).get("settled"))
    got = cb.list(1, "feed")
    assert [o for o, _, _ in got] == list(range(260, 300)), got[:3]
    cb.put(1, "feed", 1000, [b"mine"])
    ca.watch(1, 1, "feed", limit=1)
    ca.until(lambda: any(v.get(16) == b"mine" for _, _, v in ca.list(1, "feed")))


def test_partial_keeps():
    relay, (a, b, c) = space("pk", "pl", "pk-probe", partial={"pl": ["--partial", "--keep=0.00002"]})
    ca, probe = a.client(), c.client()
    probe.watch(1, 1, "old")
    for i in range(50):
        ca.put(1, "old", i, [b"x" * 100])
    ca.until(lambda: ca.acked == ca.seq)
    probe.until(lambda: len(probe.list(1, "old")) == 50, 60)
    cb = b.client()
    cb.watch(1, 1, "old")
    cb.until(lambda: cb.windows.get(1, {}).get("settled") and len(cb.list(1, "old")) == 50)
    forgot = b.log().count("cells no longer watched")
    pids = (b.p.pid, os.getpid())
    before = waits_for_cores(*pids)
    closed = time.monotonic()
    cb.sock.close()
    relay.stop()
    eventually("b forgets what it no longer watches", lambda: b.log().count("cells no longer watched") > forgot, timeout=60)
    took = time.monotonic() - closed
    waited = waited_since(before, *pids)
    assert took - waited < 3, f"forgotten {took:.2f} s after it was last watched, of which b's threads and this one waited {waited:.2f} s for a core"
    cc = b.client()
    cc.watch(1, 1, "old")
    cc.until(lambda: 1 in cc.windows)
    assert len(cc.list(1, "old")) == 0 and not cc.windows[1]["settled"], (len(cc.list(1, "old")), cc.windows[1])
    relay.start()
    cc.until(lambda: cc.windows[1]["settled"] and len(cc.list(1, "old")) == 50, 30)


def test_calls():
    relay, (a, b) = space("n", "o")
    ca, cb = a.client(), b.client()
    serve(cb, 1, "add", lambda device, body: str(sum(map(int, body.split()))).encode())
    stop = threading.Event()

    def answer():
        while not stop.is_set():
            cb.drain(0.05)

    t = Thread(target=answer)
    t.start()
    try:
        ca.until(lambda: len(ca.devices) == 2)
        device = ca.devices[1][0]
        assert device.hex() == b.key
        first = ca.call(device, 1, "add", b"2 3")
        assert first["data"] == [b"5"], first
        pids = (a.p.pid, relay.p.pid, b.p.pid, os.getpid())
        with Control() as control:
            took, waited = [], []
            for i in range(200):
                before = waits_for_cores(*pids)
                began = time.monotonic()
                assert ca.call(device, 1, "add", b"%d 1" % i)["data"] == [b"%d" % (i + 1)]
                took.append(time.monotonic() - began)
                waited.append(waited_since(before, *pids))
        each = median([t - w for t, w in zip(took, waited)])
        assert each - 8 * control.median() < 0.02, (median(took), median(waited), control.median())
        print(f"     a relayed call takes {median(took) * 1e6:.0f} µs, {each * 1e6:.0f} µs once its processes' waits for a core are taken off (control {control.median() * 1e6:.0f} µs)")
        assert ca.call(device, 1, "subtract")["fault"] == 3
        for urgency in range(8):
            assert ca.call(device, 1, "add", b"%d 1" % urgency, urgency=urgency)["data"] == [b"%d" % (urgency + 1)]
        try:
            ca.open(device, 1, "add", b"1 1", urgency=8)
            raise AssertionError("an urgency of 8")
        except ValueError:
            pass
    finally:
        stop.set()
        t.join()


def test_luau():
    _, (a, b) = space("v", "w")
    signed = zspd("scope", a.dir, "signed")
    assert signed == "2"
    zspd("admit", a.dir, zspd("key", b.dir), signed, "vouch")
    zspd("subject", a.dir, zspd("key", a.dir), "ann")
    zspd("subject", a.dir, zspd("key", b.dir), "bob")
    try:
        p = subprocess.run(["lune", "run", os.path.join(ROOT, "luau", "tests", "live.luau"), *luau_args(a, b)], capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired as e:
        raise timed_out(e) from None
    sys.stdout.write(p.stdout.replace("ok\n", ""))
    assert p.returncode == 0 and p.stdout.endswith("ok\n"), p.stderr


def test_luau_fails_at_once():
    _, (a, b) = space("lf", "lg")
    env = dict(os.environ, ZSP_FAIL_CONNECTED="1")
    began = time.monotonic()
    try:
        p = subprocess.run(["lune", "run", os.path.join(ROOT, "luau", "tests", "live.luau"), *luau_args(a, b)], capture_output=True, text=True, timeout=60, env=env)
    except subprocess.TimeoutExpired as e:
        raise timed_out(e) from None
    took = time.monotonic() - began
    assert p.returncode == 1, (p.returncode, p.stdout, p.stderr)
    assert re.search(r"live:\d+: failing once connected, as ZSP_FAIL_CONNECTED asks", p.stderr), p.stderr
    print(f"     a Luau test that failed ended {took:.1f} s after it began")


def luau_args(a, b):
    args = []
    for d in (a, b):
        with open(os.path.join(d.dir, "token")) as f:
            args += [d.address, f.read()]
    return args


def test_luau_refused():
    _, (a, b) = space("lr", "ls")
    signed = zspd("scope", a.dir, "signed")
    key = zspd("key", b.dir)
    zspd("admit", a.dir, key, signed)
    with open(os.path.join(b.dir, "token")) as f:
        token = f.read()
    try:
        p = subprocess.run(["lune", "run", os.path.join(ROOT, "luau", "tests", "refused.luau"), b.address, token, BIN, a.dir, key, signed], capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired as e:
        raise timed_out(e) from None
    sys.stdout.write(p.stdout.replace("ok\n", ""))
    assert p.returncode == 0 and p.stdout.endswith("ok\n"), p.stdout[-2000:] + p.stderr


ODIN_CLIENT = os.path.join(ROOT, "build", "odin-client.exe" if os.name == "nt" else "odin-client")


def test_odin():
    _, (a, b) = space("ov", "ow")
    signed = zspd("scope", a.dir, "signed")
    assert signed == "2"
    zspd("admit", a.dir, zspd("key", b.dir), signed, "vouch")
    zspd("subject", a.dir, zspd("key", a.dir), "ann")
    zspd("subject", a.dir, zspd("key", b.dir), "bob")
    try:
        p = subprocess.run([ODIN_CLIENT, "live", *luau_args(a, b)], capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired as e:
        raise timed_out(e) from None
    sys.stdout.write(p.stdout.replace("ok\n", ""))
    assert p.returncode == 0 and p.stdout.endswith("ok\n"), p.stdout[-2000:] + p.stderr[-4000:]


def test_odin_durable():
    data = os.path.join(TMP, "odin-durable")
    p = subprocess.Popen([ODIN_CLIENT, "write", data, "2000"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        said = p.stdout.readline().strip()
        assert said == "durable", (said, p.stderr.read() if p.poll() is not None else "")
    finally:
        p.kill()
        p.wait()
        p.stdout.close()
        p.stderr.close()
    got = subprocess.run([ODIN_CLIENT, "read", data], capture_output=True, text=True, timeout=60)
    assert got.returncode == 0 and got.stdout.strip() == "read 2000", got.stdout + got.stderr


def timed_out(e):
    said = []
    for out in (e.stdout, e.stderr):
        if out:
            said.append(out.decode(errors="replace") if isinstance(out, bytes) else out)
    return AssertionError("timed out, having said:\n" + "\n".join(said)[-4000:])


def test_mirror():
    _, (a, b) = space("ma", "mb")
    try:
        p = subprocess.run(["lune", "run", os.path.join(ROOT, "luau", "tests", "mirror.luau"), *luau_args(a, b)], capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired as e:
        raise timed_out(e) from None
    sys.stdout.write(p.stdout.replace("ok\n", ""))
    assert p.returncode == 0 and p.stdout.endswith("ok\n"), p.stdout[-2000:] + p.stderr


def knock(address, path):
    host, port = address.split(":")
    k = socket.create_connection((host, int(port)))
    k.sendall(
        f"GET {path} HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n".encode()
    )
    assert b" 101 " in k.recv(500)
    return k


def test_questions():
    relay, (a, b) = space("ba", "bb")
    ca, cb = a.client(), b.client()
    name, age, text = zsp.column(zsp.FOLD, 16), zsp.column(zsp.NUMBER, 17), zsp.column(zsp.WORDS, 20)
    friend = zsp.column(zsp.ID, 19)

    def person(c, n, years, says, knows=None):
        row = c.new_id(1)
        cells = [(row, 1, zsp.PLACE, c.tag(1, "people") + struct.pack(">Q", 0)), (row, 16, zsp.VALUE, n.encode())]
        cells += [(row, 17, zsp.VALUE, struct.pack(">d", years)), (row, 20, zsp.VALUE, says.encode())]
        c.write(*cells, *([(row, 19, zsp.VALUE, knows)] if knows else []))
        return row

    ann = person(ca, "Ann", 30, "the quick brown fox")
    bob = person(ca, "bob", 41, "jumps over the lazy dog", ann)
    cat = person(ca, "Cat", 25, "a quick answer, over and out", bob)
    cb.ask(1, 1, zsp.matches(text, "quick"), [zsp.by(age)])
    cb.answer(1)
    cb.until(lambda: cb.answers[1].get("rows") == [cat, ann])
    assert cb.answers[1]["total"] == 2 and cb.answers[1]["settled"]
    assert any(body == b"Ann" for body in cb.rows[ann].values())
    ca.write((ann, 20, zsp.VALUE, b"slow"))
    cb.until(lambda: cb.answers[1]["rows"] == [cat])
    ca.write((bob, 20, zsp.VALUE, b"QUICK!"), (bob, 17, zsp.VALUE, struct.pack(">d", 7)))
    cb.until(lambda: cb.answers[1]["rows"] == [bob, cat])
    cb.ask(2, 1, zsp.every(zsp.no(zsp.equals(name, "CAT")), zsp.between(age, 5, 35)), totals=[(zsp.SUM, age, 0), (zsp.FACET, name, 5)])
    assert set(cb.answer(2)["rows"]) == {ann, bob} and cb.answers[2]["totals"][0][0] == 37
    assert sorted(cb.answers[2]["totals"][1][1]) == [(1, b"ann"), (1, b"bob")]
    cb.ask(3, 1, zsp.refers(friend, 1, zsp.equals(name, "ann")))
    assert cb.answer(3)["rows"] == [bob]
    cb.ask(4, 1, zsp.referred(friend, 1, zsp.ALL))
    assert set(cb.answer(4)["rows"]) == {ann, bob}
    cb.ask(5, 1, zsp.matches(text, "anwser", edits=1))
    assert cb.answer(5)["rows"] == [cat]
    ca.write((cat, 0, zsp.GRAVE, b""))
    cb.until(lambda: cb.answers[1]["rows"] == [bob] and cb.answers[5]["rows"] == [])
    cb.ask(6, 9)
    cb.until(lambda: cb.answers.get(6, {}).get("denied"))
    cb.send(zsp.ASK, b"\7nonsense")
    cb.until(lambda: cb.answers.get(7, {}).get("faulty"))
    for damage in (False, True):
        cb.write((cb.new_id(1), 30, zsp.VALUE, b"mark"))
        cb.until(lambda: cb.acked == cb.seq)
        b.stop()
        if damage:
            with open(os.path.join(b.dir, zspd_space(a), "find"), "wb") as f:
                f.write(os.urandom(50000))
        person(ca, "Dee", 50, "quick quick quick")
        b.start()
        cb = b.client()
        cb.ask(1, 1, zsp.matches(text, "quick"), [zsp.by(age)], totals=[(zsp.COUNT, age, 0)])
        cb.until(lambda: cb.answers.get(1, {}).get("total") == (3 if damage else 2))
        assert cb.answers[1]["rows"][0] == bob


def test_questions_passed_on():
    for names, udp in ((("bc", "bd"), ()), (("be", "bf"), ("be", "bf"))):
        relay, (a, b) = space(*names, udp=udp, partial={names[1]: ["--partial"]})
        ca, cb = a.client(), b.client()
        rows = [ca.put(1, "people", i, [b"person %d" % i]) for i in range(300)]
        ca.until(lambda: ca.acked == ca.seq)
        name = zsp.column(zsp.FOLD, 16)
        cb.ask(1, 1, zsp.begins(name, "person 2"), [zsp.by(name)], limit=20, totals=[(zsp.FACET, name, 3)])
        cb.until(lambda: cb.answers.get(1, {}).get("settled") and cb.answers[1]["total"] == 111)
        assert cb.answers[1]["rows"][0] == rows[2] and len(cb.answers[1]["rows"]) == 20 and len(cb.answers[1]["totals"][0][1]) == 3
        assert all(b"person 2" in b"".join(cb.rows[r].values()) for r in cb.answers[1]["rows"])
        assert rows[100] not in cb.rows
        start = time.monotonic()
        ca.write((rows[0], 16, zsp.VALUE, b"person 2"))
        cb.until(lambda: cb.answers[1]["total"] == 112 and set(cb.answers[1]["rows"][:2]) == {rows[0], rows[2]})
        print(f"     a change over there shows in an answer here in {1000 * (time.monotonic() - start):.1f} ms")
        cb.write((rows[2], 16, zsp.VALUE, b"nobody"))
        cb.until(lambda: cb.answers[1]["total"] == 111 and cb.answers[1]["rows"][0] == rows[0])
        once = cb.fetch(1, zsp.begins(name, "person 1"), [zsp.by(name)], limit=5)
        assert once["settled"] and once["total"] == 111 and len(once["cells"]) == 5
        assert all(b"person 1" in b"".join(c.values()) for c in once["cells"].values())
        a.stop()
        cb.until(lambda: not cb.answers[1].get("settled", True) and cb.answers[1]["total"] >= 20, 40)
        assert not cb.fetch(1, zsp.equals(name, "person 2"))["settled"]
        cb.ask(2, 1, zsp.equals(name, "person 2"))
        assert cb.answer(2)["rows"] == [rows[0]] and not cb.answers[2]["settled"]
        a.start()
        cb.until(lambda: cb.answers[1].get("settled") and cb.answers[1]["total"] == 111, 20)
        cb.until(lambda: cb.answers[2].get("settled"))
        cb.unask(1), cb.unask(2)


def test_questions_fallen_behind():
    relay, (a, b) = space("bg", "bh")
    ca, cb = a.client(), b.client()
    rows = [ca.put(1, "people", i, [b"person %d" % i]) for i in range(20)]
    name = zsp.column(zsp.FOLD, 16)
    cb.ask(1, 1, zsp.begins(name, "p"), [zsp.by(name)], limit=50)
    cb.until(lambda: cb.answers.get(1, {}).get("total") == 20)
    for i in range(1500):
        ca.write(*((r, 17, zsp.VALUE, b"%d" % i + b"x" * 1000) for r in rows))
    ca.write((rows[0], 16, zsp.VALUE, b"person last"))
    ca.until(lambda: ca.acked == ca.seq, 60)
    time.sleep(1.5)
    cb.until(lambda: len(cb.rows) == 20 and all(b"1499" + b"x" * 1000 in r.values() for r in cb.rows.values()), 20)
    cb.until(lambda: cb.answers[1]["rows"][-1] == rows[0])
    for n in range(5):
        ca.write(*((r, 17 + i, zsp.VALUE, b"at once %d" % n) for r in rows for i in range(1, 30)))
        cb.until(lambda: all(list(r.values()).count(b"at once %d" % n) == 29 for r in cb.rows.values()), 5)
        time.sleep(0.2)


def test_knocking_leaves_no_trace():
    relay = Node("y-relay", "serve", "--no-udp").start()
    ks = [knock(relay.address, "/" + os.urandom(32).hex()) for _ in range(5)]
    time.sleep(0.2)
    left = [d for d in os.listdir(relay.dir) if len(d) == 64]
    assert not left, left
    for k in ks:
        k.close()


def test_strangers_are_let_go():
    allowed = os.urandom(32).hex()
    relay = Node("strangers-relay", "serve", "--no-udp", "--allow=" + allowed).start()
    k = knock(relay.address, "/" + allowed)
    k.close()
    host, port = relay.address.split(":")
    other = socket.create_connection((host, int(port)))
    other.sendall(
        f"GET /{os.urandom(32).hex()} HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n".encode()
    )
    other.settimeout(10)
    assert other.recv(500) == b"", "a space not served was answered"
    other.close()
    idle = Node("idle-relay", "serve", "--no-udp").start()
    k = knock(idle.address, "/" + os.urandom(32).hex())
    k.settimeout(60)
    pids = (idle.p.pid, os.getpid())
    before = waits_for_cores(*pids)
    start = time.monotonic()
    assert k.recv(500) == b"", "said something"
    took = time.monotonic() - start
    waited = waited_since(before, *pids)
    assert 10 < took, took
    assert took - HANDSHAKE_WAIT - waited < 10, f"let go of after {took:.1f} s, of which the relay's threads and this one waited {waited:.2f} s for a core"
    k.close()


def test_flood_leaves_room():
    if os.name == "nt":
        return
    import resource

    d = os.path.join(TMP, "flood-relay")
    log = open(os.path.join(TMP, "flood-relay.log"), "w")
    limit = lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (96, 96))
    p = subprocess.Popen([BIN, "serve", d, "--listen=127.0.0.1:0", "--no-udp"], stdout=subprocess.PIPE, stderr=log, text=True, preexec_fn=limit)
    procs.append(p)
    port = int(re.match(r"\w{64} listening on ws://\S+:(\d+)", p.stdout.readline()).group(1))
    many = sys.platform.startswith("linux")
    flood = []
    try:
        for i in range(400):
            k = socket.socket()
            if many:
                k.bind(("127.0.%d.%d" % (1 + i // 200, 2 + i % 200), 0))
            elif i >= 200:
                break
            k.connect(("127.0.0.1", port))
            flood.append(k)
        if many:
            for _ in range(200):
                flood.append(socket.create_connection(("127.0.0.1", port)))
        time.sleep(1)
        pids = (p.pid, os.getpid())
        before = waits_for_cores(*pids)
        start = time.monotonic()
        k = knock("127.0.0.1:%d" % port, "/" + os.urandom(32).hex())
        took = time.monotonic() - start
        waited = waited_since(before, *pids)
        k.close()
        assert took - waited < 2, "a legitimate upgrade answered %.1f s on, of which the relay's threads and this one waited %.2f s for a core" % (took, waited)
        with open("/proc/%d/stat" % p.pid) if os.path.exists("/proc") else open(os.devnull) as f:
            fields = f.read().split()
        if fields:
            ticks = int(fields[13]) + int(fields[14])
            assert ticks < 200, "%d CPU ticks while flooded" % ticks
    finally:
        for k in flood:
            k.close()
    log.close()
    assert os.path.getsize(os.path.join(TMP, "flood-relay.log")) < 64 << 10, "the log filled while flooded"


def test_proxied_clients_all_let_in():
    relay = Node("proxied-relay", "serve", "--no-udp").start()
    host, port = relay.address.split(":")
    request = (
        "GET /%s HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    )
    clients = [socket.create_connection((host, int(port))) for _ in range(200)]
    try:
        for k in clients:
            k.sendall((request % os.urandom(32).hex()).encode())
        answered = 0
        for k in clients:
            k.settimeout(10)
            try:
                answered += b" 101 " in k.recv(500)
            except OSError:
                pass
        assert answered == 200, "%d of 200 from one address answered" % answered
    finally:
        for k in clients:
            k.close()


def test_arguments_out_of_range_refused():
    for args in (["serve", "--allow="], ["serve", "--allow"], ["run", "--udp=99999"], ["run", "--udp=-1"]):
        d = os.path.join(TMP, "args-" + str(len(os.listdir(TMP))))
        try:
            p = subprocess.run([BIN, args[0], d, "--listen=127.0.0.1:0", *args[1:]], capture_output=True, timeout=10)
        except subprocess.TimeoutExpired:
            raise AssertionError("%s was taken, and the node ran" % " ".join(args))
        assert p.returncode == 2, (args, p.returncode)


def test_appointed_keep_their_rights():
    d, other = Node("appointing").dir, Node("appointed").dir
    zspd("create", d)
    key = zspd("key", other)
    zspd("admit", d, key, "1", "vouch")
    for appoint in (["admin", d, key], ["owner", d, key]):
        zspd(*appoint)
        line = next(l for l in zspd("members", d).splitlines() if l.startswith(key))
        assert " 1:rwcv " in line, (appoint[0], line)


def test_unkept_address_stops_the_node():
    n = Node("unkept")
    zspd("create", n.dir)
    os.mkdir(os.path.join(n.dir, "address"))
    p = subprocess.run([BIN, "run", n.dir, "--listen=127.0.0.1:0", "--no-udp"], capture_output=True, text=True, timeout=30)
    assert p.returncode == 1 and "could not keep" in p.stderr, (p.returncode, p.stderr)


def test_scopes_by_number():
    d, other = Node("numbering").dir, Node("numbered").dir
    zspd("create", d)
    key = zspd("key", other)
    zspd("admit", d, key, "1")
    for bad in ("4294967297", "0", "7", "x"):
        assert refused("admit", d, key, bad), bad
    for bad in ("4294967296", "4294967297", "0", "7"):
        assert refused("revoke", d, key, bad), bad
    line = next(l for l in zspd("members", d).splitlines() if l.startswith(key))
    assert " 1:rwc" in line, line


def test_stops_when_told():
    if os.name == "nt":
        return
    relay, (a,) = space("st")
    ca = a.client()
    ca.put(1, "x", 1, [b"kept"])
    ca.until(lambda: ca.acked == ca.seq)
    for sig in (signal.SIGTERM, signal.SIGINT):
        a.p.send_signal(sig)
        assert a.p.wait(timeout=20) == 0, (sig, a.p.returncode)
        a.start()
        c = a.client()
        c.watch(1, 1, "x")
        c.until(lambda: len(c.list(1, "x")) == 1)


def test_limits():
    relay, (a, b) = space("aa", "ab")
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "x")
    ca.put(1, "x", 1, [b"first"])
    cb.until(lambda: len(cb.list(1, "x")) == 1)
    ca.put(1, "x", 2, [os.urandom((1 << 20) - 192)])
    cb.until(lambda: len(cb.list(1, "x")) == 2)
    try:
        ca.put(1, "x", 3, [bytes(1 << 20)])
        ca.drain(1)
        raise SystemExit("accepted")
    except (PermissionError, ConnectionError):
        pass
    ca = a.client()
    ca.put(1, "x", 4, [b"after"])
    cb.until(lambda: len(cb.list(1, "x")) == 3)
    for target in (a,):
        c = target.client()
        c.seq += 1
        graves = b"".join(bytes([zsp.GRAVE]) + c.new_id(1) + b"\0" + c.stamp() + b"\0" for _ in range(100000))
        c.send(zsp.CELLS, zsp.varint(c.seq) + graves[: (1 << 22) - 100])
        try:
            c.until(lambda: c.acked >= c.seq, timeout=120)
        except (PermissionError, ConnectionError):
            pass
    assert a.p.poll() is None
    c = a.client()
    c.watch(1, 1, "x")
    c.send(zsp.WATCH, b"\xff")
    time.sleep(0.5)
    try:
        c.drain(5)
        raise SystemExit("not told")
    except PermissionError as e:
        assert str(e) == "fault 1", e
    c = a.client()
    body = zsp.frame(zsp.UNWATCH, zsp.varint(1)) + zsp.frame(zsp.WATCH, zsp.varint(7) + b"\1" + zsp.put_key(c.tag(1, "x").ljust(40, b"\0")) + zsp.put_key(zsp.key_after(c.tag(1, "x"))) + b"\0")
    for i, part in enumerate((body[:3], body[3:9], body[9:])):
        op = (2 if i == 0 else 0) | (0x80 if i == 2 else 0)
        c.sock.sendall(bytes([op, 0x80 | len(part)]) + bytes(4) + part)
    c.until(lambda: 7 in c.windows)


def test_durable_object():
    cloud = Cloud().start(ACCESS_TOKEN="sesame")
    _, (a, b) = space("p", "q", relay=cloud, options=["--credential=" + cloud.token])
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "chat")
    cb.until(lambda: 1 in cb.windows)
    for i in range(300):
        ca.put(1, "chat", i, [b"message %d" % i])
    cb.until(lambda: len(cb.list(1, "chat")) == 300)
    row = cb.list(1, "chat")[-1][1]
    ca.live(row, 17, b"pieceone", 0, b"hello")
    cb.until(lambda: cb.lives)
    serve(cb, 1, "add", lambda device, body: body + b"!")
    stop = threading.Event()

    def answer():
        while not stop.is_set():
            cb.drain(0.05)

    answering = Thread(target=answer)
    answering.start()
    held = None
    try:
        ca.until(lambda: len(ca.devices) == 2)
        held = Thread(target=pause, args=(b.p, 1.5))
        held.start()
        time.sleep(0.1)
        ca.send(zsp.CALL, zsp.varint(9) + ca.devices[1][0] + zsp.varint(1) + zsp.varint(3) + b"add\0" + bytes([zsp.URGENCY]) + b"hi")
        ca.calls[9] = {"data": [], "ended": False, "fault": None}
        ca.until(lambda: ca.calls[9]["data"] == [b"hi!"])
    finally:
        if held:
            held.join()
        stop.set()
        answering.join()

    a.stop(), b.stop()
    c = Node("r", "run", "--no-udp", "--credential=" + cloud.token)
    zspd("admit", a.dir, zspd("key", c.dir), "1")
    zspd("join", c.dir, zspd_space(a), cloud.key, cloud.url)
    d = Node("s", "run", "--no-udp")
    zspd("join", d.dir, zspd_space(a), cloud.key, cloud.url)
    d.start()
    a.start()
    serial = roster_serial(a)
    eventually("the relay holds the roster that admits r", lambda: cloud.holds_roster(zspd_space(a), serial), timeout=60)
    a.stop()
    c.start()
    cc = c.client()
    cc.until(lambda: cc.scopes)
    cc.watch(1, 1, "chat")
    cc.until(lambda: len(cc.list(1, "chat")) == 300)
    assert not os.path.exists(os.path.join(d.dir, zspd_space(a), "roster"))


HAND_LEAST = 128 << 10
HAND_MOST = 8 << 20
FLOOR = HAND_LEAST + (64 << 10)
MAX_ROSTER = (4 << 20) - 64
MAX_OPEN = (1 << 20) - 192


def stopped_reader_flooded(relay, url, a, b, peaks):
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "chat")
    cb.until(lambda: 1 in cb.windows)
    ca.put(1, "chat", 1, [b"slow"])
    cb.until(lambda: len(cb.list(1, "chat")) == 1, 30)
    row = cb.list(1, "chat")[0][1]
    ca.live(row, 17, b"pieceone", 0, b"first")
    cb.until(lambda: cb.lives)
    flooder = os.path.join(TMP, b.name + "-flood")
    zspd("admit", a.dir, zspd("key", flooder), "1")
    zspd("join", flooder, zspd_space(a), relay.key, url)
    to = zspd("key", b.dir)
    held = Thread(target=pause, args=(b.p, 12))
    held.start()
    try:
        time.sleep(0.2)
        for i in range(1024):
            ca.live(row, 17, b"pieceone", 0, b"%04d" % i * 4096)
        p = subprocess.run([ODIN_CLIENT, "flood", flooder, to, str(16 << 20)], capture_output=True, text=True, timeout=90)
        assert p.returncode == 0, p.stdout[-2000:] + p.stderr[-4000:]
        time.sleep(1)
        took = peaks()
    finally:
        held.join()
    began = time.monotonic()
    while not any(l[4] == b"after" for l in cb.lives):
        assert time.monotonic() - began < 30, "the device stopped was never given live text again"
        ca.live(row, 17, b"pieceone", 0, b"after")
        cb.drain(0.5)
    handed, waiting, allowed = took["handed"], took["waiting"], took["allowed"]
    assert HAND_LEAST <= allowed <= HAND_MOST and handed <= allowed + (64 << 10), ("what the relay hands a stopped device is held to its allowance", took)
    assert waiting <= 1 << 20, ("what waits for it is held too", took)
    print(f"     at most {handed} bytes handed a stopped device, allowed {allowed}, {waiting} waiting for it, of 16 MiB of signals and 4 MiB of live text sent its way", flush=True)


def readers_held_to_a_budget(relay, url, a, readers, peaks, budget):
    floods = []
    for r in readers:
        f = os.path.join(TMP, r.name + "-flood")
        zspd("admit", a.dir, zspd("key", f), "1")
        zspd("join", f, zspd_space(a), relay.key, url)
        out = open(os.path.join(TMP, r.name + "-flood.log"), "w")
        floods.append(subprocess.Popen([ODIN_CLIENT, "flood", f, zspd("key", r.dir), str(1 << 40), "16"], stdout=out, stderr=out))
    time.sleep(5)
    held = [Thread(target=pause, args=(r.p, 8)) for r in readers]
    for h in held:
        h.start()
    for h in held:
        h.join()
    for p in floods:
        assert p.wait(timeout=90) == 0, "a flood failed"
    took = peaks()
    sessions = 2 + 3 * len(readers)
    bound = budget + (FLOOR + (64 << 10)) * sessions
    assert took["allowed"] > HAND_LEAST, ("no allowance grew while the devices read", took)
    assert took["held"] <= bound, ("the relay held more than its budget and a floor a session", took, bound)
    print(f"     at most {took['held']} bytes held at once, of a bound of {bound}: a budget of {budget} and {FLOOR + (64 << 10)} for each of {sessions} sessions; allowances grew to {took['allowed']}", flush=True)


def long_frames_pass(relay, url, a, b):
    sid = zspd_space(a)
    ca, cb = a.client(), b.client()
    ca.until(lambda: ca.scopes)
    cb.until(lambda: cb.scopes)
    for i in range(34):
        key = zspd("key", os.path.join(TMP, f"{a.name}-member-{i}"))
        zspd("admit", a.dir, key, "1")
        zspd("subject", a.dir, key, "x" * 120_000)
    mine = os.path.join(a.dir, sid, "roster")
    size = os.path.getsize(mine)
    assert size > MAX_ROSTER - (256 << 10), size
    theirs = os.path.join(b.dir, sid, "roster")
    eventually("the device far off gets a roster near the most there may be", lambda: os.path.getsize(theirs) == size, timeout=120)
    writer = os.path.join(TMP, a.name + "-big")
    zspd("admit", a.dir, zspd("key", writer), "1")
    zspd("join", writer, sid, relay.key, url)
    place = ca.tag(1, "big") + struct.pack(">Q", 1)
    p = subprocess.run([ODIN_CLIENT, "big", writer, place.hex(), str(MAX_OPEN)], capture_output=True, text=True, timeout=120)
    assert p.returncode == 0, p.stdout[-2000:] + p.stderr[-4000:]
    cb.watch(1, 1, "big")
    cb.until(lambda: whole(cb.list(1, "big"), 1), 60)
    value = cb.list(1, "big")[0][2][16]
    assert len(value) == MAX_OPEN and value == bytes(i * 7 & 255 for i in range(MAX_OPEN)), len(value)
    print(f"     a roster of {size} bytes and a cell of {MAX_OPEN} passed the relay in parts", flush=True)


class Delay:
    def __init__(self, port, delay):
        self.port, self.delay = port, delay
        self.server = socket.socket()
        self.server.bind(("127.0.0.1", 0))
        self.server.listen(16)
        self.url = "ws://127.0.0.1:%d" % self.server.getsockname()[1]
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            try:
                near, _ = self.server.accept()
            except OSError:
                return
            try:
                far = socket.create_connection(("127.0.0.1", self.port))
            except OSError:
                near.close()
                continue
            for x in (near, far):
                x.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            for a, b in ((near, far), (far, near)):
                q = queue.Queue()
                threading.Thread(target=self.take, args=(a, q), daemon=True).start()
                threading.Thread(target=self.give, args=(b, q), daemon=True).start()

    def take(self, a, q):
        while True:
            try:
                data = a.recv(1 << 16)
            except OSError:
                data = b""
            q.put((time.monotonic() + self.delay, data))
            if not data:
                return

    def give(self, b, q):
        while True:
            due, data = q.get()
            if due > time.monotonic():
                time.sleep(due - time.monotonic())
            try:
                if not data:
                    b.shutdown(socket.SHUT_WR)
                    return
                b.sendall(data)
            except OSError:
                return

    def close(self):
        self.server.close()


def synced_far_off(relay, url, port, name, rows=256, size=60_000, delay=0.05):
    a = Node(name + "-near", "run", "--no-udp")
    sid = zspd("create", a.dir)
    zspd("relay", a.dir, relay.key, url)
    a.start()
    if isinstance(relay, Cloud):
        eventually("the relay keeps the space", lambda: relay.keeps(sid), timeout=120)
    ca = a.client()
    ca.until(lambda: ca.scopes)
    for i in range(rows):
        ca.put(1, "bulk", i, [os.urandom(size)])
    ca.until(lambda: ca.acked == ca.seq, 60)
    far = Delay(port, delay)
    b = Node(name + "-far", "run", "--no-udp")
    zspd("admit", a.dir, zspd("key", b.dir), "1")
    zspd("join", b.dir, sid, relay.key, far.url)
    b.start()
    cb = b.client()
    cb.until(lambda: cb.scopes, 60)
    began = time.monotonic()
    cb.watch(1, 1, "bulk")
    cb.until(lambda: whole(cb.list(1, "bulk"), rows), 600)
    took = time.monotonic() - began
    b.stop()
    a.stop()
    far.close()
    return rows * size / took / (1 << 20)


def grows_far_off(start, url_of, port_of, name):
    pinned = start(HAND_MOST=str(HAND_LEAST))
    slow = synced_far_off(pinned, url_of(pinned), port_of(pinned), name + "-pinned")
    grown = start()
    fast = synced_far_off(grown, url_of(grown), port_of(grown), name + "-grown")
    print(f"     15 MiB to a device 100 ms from the relay: {slow:.2f} MiB/s held to {HAND_LEAST >> 10} KiB a round trip, {fast:.2f} MiB/s as its allowance grows", flush=True)
    assert fast > 3 * slow, ("an allowance that grows hands a far device more than one held to the least", slow, fast)


def test_durable_object_holds_a_slow_reader():
    cloud = Cloud().start()
    _, (a, b) = space("sa", "sb", relay=cloud)
    url = cloud.url.replace("ws", "http", 1) + "/" + zspd_space(a) + "?stats"

    def peaks():
        st = json.loads(urllib.request.urlopen(url).read())
        sockets = st["sockets"]
        return {"handed": max(x["most_handed"] for x in sockets), "waiting": max(x["most_waiting"] for x in sockets), "allowed": st["most_allowed"], "held": st["most_held"]}

    stopped_reader_flooded(cloud, cloud.url, a, b, peaks)


def test_durable_object_holds_its_budget():
    budget = 1 << 20
    cloud = Cloud().start(HAND_BUDGET=str(budget))
    _, (a, b, c) = space("ba", "bb", "bc", relay=cloud)
    url = cloud.url.replace("ws", "http", 1) + "/" + zspd_space(a) + "?stats"

    def peaks():
        st = json.loads(urllib.request.urlopen(url).read())
        return {"held": st["most_held"], "allowed": st["most_allowed"]}

    readers_held_to_a_budget(cloud, cloud.url, a, [b, c], peaks, budget)


def test_durable_object_hands_long_frames_in_parts():
    cloud = Cloud().start()
    _, (a, b) = space("la", "lb", relay=cloud)
    long_frames_pass(cloud, cloud.url, a, b)


def test_durable_object_grows_what_it_hands_a_far_device():
    grows_far_off(lambda **env: Cloud().start(**env), lambda c: c.url, lambda c: int(c.address.split(":")[1]), "far")


def test_busy_node_takes_change():
    d = Node("busy").dir
    sid = zspd("create", d)
    held = hold(d)
    server = socket.socket()
    server.bind(("127.0.0.1", 0))
    server.listen(4)
    with open(os.path.join(d, "address"), "w") as f:
        f.write("127.0.0.1:%d" % server.getsockname()[1])
    with open(os.path.join(d, "token"), "w") as f:
        f.write("t")
    hung_up, heard, said = [], [], []
    began = time.monotonic()
    at = lambda: round(time.monotonic() - began, 3)

    def whole(said):
        if b"\r\n\r\n" not in said:
            return False
        data = said[said.index(b"\r\n\r\n") + 4 :]
        if len(data) < 2:
            return False
        n, at = data[1] & 127, 2
        if n == 126:
            n, at = (int.from_bytes(data[2:4], "big") if len(data) >= 4 else 1 << 30), 4
        elif n == 127:
            n, at = (int.from_bytes(data[2:10], "big") if len(data) >= 10 else 1 << 30), 10
        return len(data) >= at + 4 + n

    def busy():
        server.settimeout(30)
        while True:
            try:
                conn, _ = server.accept()
            except OSError:
                return
            Thread(target=serve, args=(conn,), daemon=True).start()

    def serve(conn):
        waited = waits_for_cores(os.getpid())
        told = {"accepted": at()}
        said.append(told)
        got = b""
        conn.settimeout(30)
        try:
            while not whole(got):
                more = conn.recv(4096)
                if not more:
                    break
                got += more
        except OSError as e:
            told["could not hear"] = (at(), str(e))
        if not whole(got):
            told["left before it asked"] = (at(), got[:40])
            conn.close()
            return
        told["asked"] = at()
        heard.append(got)
        time.sleep(3)
        for kind, body in frames(got):
            if kind == 2:
                with open(os.path.join(d, sid, "roster"), "wb") as f:
                    f.write(body)
        conn.setblocking(False)
        try:
            hung_up.append(conn.recv(1, socket.MSG_PEEK) == b"")
        except BlockingIOError:
            hung_up.append(False)
        conn.setblocking(True)
        answer = bytes([9, 2]) + (1).to_bytes(8, "big")
        try:
            conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n" + bytes([0x82, len(answer)]) + answer)
            told["answered"] = at()
        except OSError as e:
            told["could not answer"] = (at(), str(e))
        conn.close()
        told["waited for a core"] = round(waited_since(waited, os.getpid()), 3)

    def frames(said):
        data = said[said.index(b"\r\n\r\n") + 4 :]
        n, at = data[1] & 127, 2
        if n == 126:
            n, at = int.from_bytes(data[2:4], "big"), 4
        elif n == 127:
            n, at = int.from_bytes(data[2:10], "big"), 10
        mask, at = data[at : at + 4], at + 4
        body = bytes(b ^ mask[i % 4] for i, b in enumerate(data[at : at + n]))
        said, r = [], 0
        while r < len(body):
            size, shift = 0, 0
            while True:
                byte = body[r]
                r += 1
                size |= (byte & 127) << shift
                shift += 7
                if byte < 128:
                    break
            said.append((body[r], body[r + 1 : r + size]))
            r += size
        return said

    t = Thread(target=busy, daemon=True)
    t.start()
    stranger = socket.create_connection(server.getsockname())
    stranger.sendall(b"HEAD / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    with Control() as control:
        p = subprocess.Popen([BIN, "scope", d], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        before, zspd_waited = waits_for_cores(p.pid), 0.0
        while p.poll() is None and time.monotonic() - began < 60:
            zspd_waited = max(zspd_waited, waited_since(before, p.pid))
            time.sleep(0.05)
        if p.poll() is None:
            p.kill()
        out, err = p.communicate()
        ran = at()
    stranger.close()
    server.close()
    held.close()
    told = f"{err.strip()}; zspd scope ran {ran} s and waited for a core {zspd_waited:.3f} s; the busy node, answering each connection 3 s after it asked: {said}; a thread sleeping meanwhile woke {control.median():.4f} s late at the median, {control.worst():.3f} s at worst"
    assert p.returncode == 0, told
    assert len(hung_up) == 2 and not any(hung_up), (hung_up, told)
    kinds = [[kind for kind, _ in frames(h)] for h in heard]
    assert kinds == [[1], [1, 2]], (kinds, told)


def test_roster_kept_beside_a_running_node():
    n = Node("beside", "run", "--no-udp")
    sid = zspd("create", n.dir)
    kept = lambda name: read_kept(os.path.join(n.dir, sid, name))
    first = kept("roster")
    n.start()
    zspd("scope", n.dir)
    second = kept("roster")
    assert second != first and kept("roster.old") == first
    zspd("scope", n.dir)
    assert kept("roster.old") == second
    zspd("scope", n.dir)
    with open(os.path.join(n.dir, sid, "roster"), "wb") as f:
        f.write(second)
    p = subprocess.run([BIN, "scope", n.dir], capture_output=True, text=True)
    assert p.returncode != 0 and "would not take it" in p.stderr, (p.returncode, p.stderr)
    assert kept("roster") == second, "a roster the node would not take was kept"
    n.stop()
    os.remove(os.path.join(n.dir, "address"))
    zspd("scope", n.dir)
    assert kept("roster.old") == second and kept("roster") != second


def test_one_node_to_a_store():
    n = Node("held", "run", "--no-udp")
    sid = zspd("create", n.dir)
    roster = os.path.join(TMP, "held-roster")
    shutil.copy(os.path.join(n.dir, sid, "roster"), roster)
    n.start()
    address = read_kept(os.path.join(n.dir, "address"))
    c = n.client()
    for i in range(50):
        c.put(1, "chat", i, [b"%d" % i])
    c.until(lambda: c.acked == c.seq)
    for mode in ("run", "serve"):
        p = subprocess.run([BIN, mode, n.dir, "--listen=127.0.0.1:0", "--no-udp"], capture_output=True, text=True, timeout=30)
        assert p.returncode == 1 and "in use by another process" in p.stderr, (mode, p.returncode, p.stderr)
    for args in (["create"], ["join", sid, "00" * 32, "ws://localhost:1"], ["peer", roster]):
        p = subprocess.run([BIN, args[0], n.dir, *args[1:]], capture_output=True, text=True, timeout=30)
        assert p.returncode == 1 and "in use by another process" in p.stderr, (args[0], p.returncode, p.stderr)
    assert read_kept(os.path.join(n.dir, "address")) == address, "where the node listens was said to be elsewhere"
    assert zspd_space(n) == sid
    other = Node("held-other")
    zspd("admit", n.dir, zspd("key", other.dir), "1")
    assert zspd("key", n.dir) and len(zspd("members", n.dir).splitlines()) == 2

    n.stop()
    n.start()
    c = n.client()
    c.watch(1, 1, "chat")
    c.until(lambda: 1 in c.windows and len(c.list(1, "chat")) == 50)


def starting(path):
    f = open(os.path.join(path, "start.lock"), "a+b")
    if os.name == "nt":
        import msvcrt

        def let_go(f):
            os.lseek(f.fileno(), 0, os.SEEK_SET)
            msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)

        os.lseek(f.fileno(), 0, os.SEEK_SET)
        msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
    else:
        import fcntl

        def let_go(f):
            fcntl.flock(f, fcntl.LOCK_UN)

        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    return Held(f, let_go)


def waits(args, until):
    p = subprocess.Popen([BIN, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        p.wait(timeout=1)
        return False, p.communicate()
    except subprocess.TimeoutExpired:
        until()
        return True, p.communicate(timeout=30)


def made(name):
    d = os.path.join(TMP, name)
    return d, zspd("create", d)


def test_key_made_once():
    d = os.path.join(TMP, "key-once")
    os.makedirs(d)
    s, lock = starting(d), hold(d)
    key = os.urandom(32)

    def made():
        with open(os.path.join(d, "device.key"), "wb") as f:
            f.write(key)
        lock.close()
        s.close()

    waited, (out, err) = waits(["key", d], made)
    assert waited, "a key was made while another was being made: " + out + err
    assert out.strip() == zspd("key", d)

    d = os.path.join(TMP, "key-started")
    os.makedirs(d)
    s, lock = starting(d), hold(d)

    def started():
        with open(os.path.join(d, "device.key"), "wb") as f:
            f.write(key)
        s.close()

    waited, (out, err) = waits(["key", d], started)
    held = zspd("key", d)
    lock.close()
    assert waited and out.strip() == held, (waited, out, err)


def test_space_made_once():
    d = os.path.join(TMP, "space-once")
    os.makedirs(d)
    s = starting(d)
    waited, (out, err) = waits(["create", d], s.close)
    assert waited, "a space was made while another was being made: " + out + err
    assert out.strip() == zspd_space(Node("space-once"))
    assert refused("create", d)


def test_change_with_no_node():
    d, sid = made("no-node")
    squatter = socket.socket()
    squatter.bind(("127.0.0.1", 0))
    squatter.listen(4)
    squatter.settimeout(0.2)
    with open(os.path.join(d, "address"), "w") as f:
        f.write("127.0.0.1:%d" % squatter.getsockname()[1])
    with open(os.path.join(d, "token"), "w") as f:
        f.write("t")
    stranger = socket.create_connection(squatter.getsockname())
    stranger.sendall(b"HEAD / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    p = subprocess.run([BIN, "scope", d], capture_output=True, text=True, timeout=30)
    stranger.close()
    spoken = []
    while True:
        try:
            conn, _ = squatter.accept()
        except socket.timeout:
            break
        conn.settimeout(0.2)
        got = b""
        try:
            while more := conn.recv(4096):
                got += more
        except socket.timeout:
            pass
        conn.close()
        spoken.append(got[:40])
    squatter.close()
    assert p.returncode == 0 and not [got for got in spoken if got.startswith(b"GET ")], (p.returncode, p.stderr, spoken)
    assert " 2:rwc" in zspd("members", d)
    assert not os.path.exists(os.path.join(d, sid, "tree")), "a store was made for a command that only looks"


def test_peer_keeps_no_older_roster():
    d, sid = made("peer-older")
    roster = os.path.join(TMP, "peer-older-roster")
    shutil.copy(os.path.join(d, sid, "roster"), roster)
    zspd("scope", d)
    p = subprocess.run([BIN, "peer", d, roster], capture_output=True, text=True, timeout=30)
    assert p.returncode == 1 and "later roster" in p.stderr, (p.returncode, p.stderr)
    assert " 2:rwc" in zspd("members", d)


def test_change_waits_for_a_starting_node():
    d, sid = made("starting-node")
    s, lock = starting(d), hold(d)
    before = read_kept(os.path.join(d, sid, "roster"))
    waited, (out, err) = waits(["scope", d], s.close)
    lock.close()
    assert waited, "a change was made while a node was starting: " + out + err
    assert "did not answer" in err and read_kept(os.path.join(d, sid, "roster")) == before, err
    assert out == "", "a change that was not made was said to be: " + out
    assert not os.path.exists(os.path.join(d, sid, "tree")), "a running node's store was opened beside it"


def test_change_waits_for_the_space():
    d = os.path.join(TMP, "space-changing")
    os.makedirs(d)
    s = starting(d)
    waited, (out, err) = waits(["scope", d], s.close)
    assert waited, "a change did not wait for a space being made: " + out + err

    d, first = made("space-joining")
    other, second = made("space-joined")
    zspd("admit", other, zspd("key", d), "1")
    zspd("admin", other, zspd("key", d))
    before = read_kept(os.path.join(d, first, "roster"))
    s = starting(d)

    def joined():
        os.makedirs(os.path.join(d, second))
        shutil.copy(os.path.join(other, second, "roster"), os.path.join(d, second, "roster"))
        with open(os.path.join(d, "space"), "w") as f:
            f.write(second)
        s.close()

    waited, (out, err) = waits(["scope", d], joined)
    assert waited, out + err
    assert read_kept(os.path.join(d, first, "roster")) == before, "the space the directory was of before was changed"
    assert out.strip() == "2" and " 2:rwc" in zspd("members", d), (out, err)


def test_node_waits_for_a_command():
    d, _ = made("waits-node")
    s, lock = starting(d), hold(d)
    n = Node("waits-node", "run", "--no-udp")
    started = Thread(target=n.start)
    started.start()
    deadline = time.monotonic() + 30
    while "waiting while another node starts here" not in (n.log() if os.path.exists(os.path.join(TMP, "waits-node.log")) else ""):
        assert time.monotonic() < deadline, "a node starting while a command kept what is here never said it waits"
        assert n.p is None or n.p.poll() is None, "a node starting while a command kept what is here was refused"
        time.sleep(0.02)
    while n.p is None:
        assert time.monotonic() < deadline, "a node starting while a command kept what is here was never started"
        time.sleep(0.01)
    assert n.p.poll() is None, "a node starting while a command kept what is here was refused"
    lock.close()
    s.close()
    started.join()
    n.stop()


def test_stopped_node_says_nowhere():
    d, _ = made("stopped-node")
    nt = os.name == "nt"
    p = subprocess.Popen(
        [BIN, "run", d, "--listen=127.0.0.1:0", "--no-udp"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        creationflags=subprocess.CREATE_NEW_PROCESS_GROUP if nt else 0,
    )
    procs.append(p)
    assert "listening" in p.stdout.readline() and os.path.exists(os.path.join(d, "address"))
    if nt:
        os.kill(p.pid, signal.CTRL_BREAK_EVENT)
    else:
        p.terminate()
    assert p.wait(timeout=20) == 0, p.returncode
    assert not os.path.exists(os.path.join(d, "address")), "a node that stopped still says where it listens"


def test_relay_full():
    cloud = Cloud().start(ACCESS_TOKEN="sesame", STORAGE_LIMIT="1500000", FULL_WAIT="3000", NO_R2="1")
    _, (a, b) = space("fa", "fb", relay=cloud, options=["--credential=" + cloud.token])
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "big")
    cb.until(lambda: 1 in cb.windows)
    sent = {}
    for i in range(80):
        sent[i] = bytes([i]) * 65536
        ca.put(1, "big", i, [sent[i]])
    host, port = cloud.address.split(":")

    def knock():
        k = socket.create_connection((host, int(port)))
        k.sendall(
            f"GET /{zspd_space(a)} HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n".encode()
        )
        status = k.recv(200).split(b" ")[1]
        k.close()
        return status

    eventually("the relay says it is full", lambda: knock() == b"507", timeout=30)
    assert cloud.p.poll() is None, "and is still there"
    cb.drain(0.5)
    got = {order: values[16] for order, _, values in cb.list(1, "big")}
    assert 0 < len(got) < 80, len(got)
    assert all(got[o] == sent[o] for o in got), "nothing garbled"
    ca.drain(0.5)
    assert len(ca.list(1, "big")) == 80, "nothing lost"
    eventually("it lets devices in again", lambda: knock() == b"101", timeout=15)


def test_relay_unbounded():
    cloud = Cloud().start(ACCESS_TOKEN="sesame", STORAGE_LIMIT="3000000", CACHE_BYTES="400000", PAGES_KEPT="64", BLOCKS_KEPT="4")
    _, (a, b) = space("ua", "ub", relay=cloud, options=["--credential=" + cloud.token])
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "big")
    cb.until(lambda: 1 in cb.windows)
    sent = {}
    for i in range(240):
        sent[i] = bytes([i]) * 65536
        ca.put(1, "big", i, [sent[i]])
    cb.until(lambda: whole(cb.list(1, "big"), 240), timeout=120)
    got = {order: values[16] for order, _, values in cb.list(1, "big")}
    assert all(got[o] == sent[o] for o in sent), "nothing garbled"
    url = cloud.url.replace("ws", "http", 1) + "/" + zspd_space(a) + "?stats"
    stats = json.loads(urllib.request.urlopen(url).read())
    assert stats["sqlite"] < 3000000, stats
    assert stats["node"]["extents"] >= 10 and stats["node"]["checkpoints"] > 0, stats

    def r2(st):
        return [st["storage"][k] for k in ("gets", "puts", "deletes")] + [st["node"][k] for k in ("checkpoints", "extents", "uploaded")]

    seen = []
    deadline = time.monotonic() + 60
    while True:
        s0 = json.loads(urllib.request.urlopen(url).read())
        time.sleep(1)
        stats = json.loads(urllib.request.urlopen(url).read())
        seen.append(r2(stats))
        if r2(s0) == r2(stats):
            break
        assert time.monotonic() < deadline, ("the relay never stops reaching R2", seen[-5:])
    before, got = stats["storage"]["gets"], stats["storage"]["got"]
    c = Node("uc", "run", "--credential=" + cloud.token, "--no-udp")
    zspd("admit", a.dir, zspd("key", c.dir), "1")
    zspd("join", c.dir, zspd_space(a), cloud.key, cloud.url)
    c.start()
    eventually("it hears who belongs", lambda: os.path.exists(os.path.join(c.dir, zspd_space(a), "roster")))
    cc = c.client()
    cc.watch(1, 1, "big")
    cc.until(lambda: whole(cc.list(1, "big"), 240), timeout=120)
    assert all(values[16] == sent[order] for order, _, values in cc.list(1, "big")), "nothing garbled"
    stats = json.loads(urllib.request.urlopen(cloud.url.replace("ws", "http", 1) + "/" + zspd_space(a) + "?stats").read())
    extents, log = stats["node"]["extents"], stats["node"]["tail"]
    assert stats["storage"]["got"] - got <= log * 1.25, ("fetched more than once", stats)
    assert 0 < stats["storage"]["gets"] - before <= 4 * extents, ("fetched a little at a time", stats)


def slow_hibernation():
    cloud = Cloud().start()
    _, (a, b) = space("t", "u", relay=cloud, options=["--credential=" + cloud.token])
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "chat", limit=50)
    ca.put(1, "chat", 1, [b"before"])
    cb.until(lambda: len(cb.list(1, "chat")) == 1)
    time.sleep(40 if cloud.p is None else 15)
    ca.put(1, "chat", 2, [b"after"])
    cb.until(lambda: len(cb.list(1, "chat")) == 2)
    ca.live(cb.list(1, "chat")[0][1], 17, b"pieceone", 0, b"still live")
    cb.until(lambda: cb.lives)
    if cloud.p is None:
        return
    cloud.p.terminate()
    assert "woke with 2 sockets" in cloud.p.stdout.read() + open(os.path.join(TMP, "cloud.log")).read()


def test_call_outlasts_a_pause():
    relay, (a, b) = space("pa", "pb")
    ca, cb = a.client(), b.client()
    serve(cb, 1, "echo", lambda device, body: body)
    stop = threading.Event()

    def answer():
        while not stop.is_set():
            cb.drain(0.05)

    t = Thread(target=answer)
    t.start()
    try:
        ca.until(lambda: len(ca.devices) == 2)
        device = ca.devices[1][0]
        assert ca.call(device, 1, "echo", b"hi")["data"] == [b"hi"]
        held = ca.open(device, 1, "echo", b"held")
        assert held.read() == b"held"
        time.sleep(1.5)
        pause(relay.p, 2)
        assert ca.call(device, 1, "echo", b"still", timeout=20)["data"] == [b"still"]
        ca.drain(0.2)
        assert held["fault"] is None, f"the call under way was lost: {held['fault']}"
        held.end()
    finally:
        stop.set()
        t.join()


def pause(p, seconds):
    if os.name == "nt":
        import ctypes

        kernel, nt = ctypes.windll.kernel32, ctypes.windll.ntdll
        kernel.OpenProcess.restype = ctypes.c_void_p
        nt.NtSuspendProcess.argtypes = nt.NtResumeProcess.argtypes = kernel.CloseHandle.argtypes = [ctypes.c_void_p]
        handle = kernel.OpenProcess(0x0800, False, p.pid)
        assert handle, "cannot stop it"
        nt.NtSuspendProcess(handle)
        try:
            time.sleep(seconds)
        finally:
            nt.NtResumeProcess(handle)
            kernel.CloseHandle(handle)
    else:
        os.kill(p.pid, signal.SIGSTOP)
        try:
            time.sleep(seconds)
        finally:
            os.kill(p.pid, signal.SIGCONT)


def zspd_space(node):
    with open(os.path.join(node.dir, "space")) as f:
        return f.read().strip()


def local_space(node):
    with open(os.path.join(node.dir, "local", "roster"), "rb") as f:
        return f.read()[6:38].hex()


def turned_away(address, path):
    host, port = address.split(":")
    k = socket.create_connection((host, int(port)), timeout=10)
    k.sendall(
        f"GET {path} HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n".encode()
    )
    try:
        return k.recv(500) == b""
    finally:
        k.close()


def test_local_space_never_leaves():
    relay, (a, b) = space("la", "lb", udp=("la", "lb"))
    sid = zspd_space(a)
    mine = {local_space(a), local_space(b)}
    assert len(mine) == 2 and sid not in mine, (sid, mine)
    ca, cb = a.client(), b.client()
    la, lb = ca.local(), cb.local()
    assert la.scopes.keys() == lb.scopes.keys() == {1}
    for c, said in ((la, b"a's panels"), (lb, b"b's panels")):
        for i in range(20):
            c.put(1, "ui", i, [said + b" %d" % i])
        c.until(lambda: c.acked == c.seq)
    eventually("a links to b", lambda: "linked directly" in a.log() and "linked directly" in b.log())
    ca.put(1, "ui", 100, [b"shared"])
    ca.until(lambda: ca.acked == ca.seq)
    cb.watch(1, 1, "ui")
    cb.until(lambda: len(cb.list(1, "ui")) == 1)
    cb.drain(1.0)
    assert [v[16] for _, _, v in cb.list(1, "ui")] == [b"shared"], cb.list(1, "ui")
    for c, said in ((la, b"a's panels"), (lb, b"b's panels")):
        c.watch(1, 1, "ui")
        c.until(lambda: len(c.list(1, "ui")) == 20)
        assert [v[16] for _, _, v in c.list(1, "ui")] == [said + b" %d" % i for i in range(20)]
    for n in (relay, a, b):
        kept = sorted(x for x in os.listdir(n.dir) if len(x) == 64)
        assert kept == [sid], (n.name, kept)
    for n in (relay, a, b):
        said = n.log()
        assert not any(m in said for m in mine), n.name
    for n in (a, b):
        assert turned_away(n.address, "/" + local_space(n)), n.name
    assert not any(os.path.exists(os.path.join(n.dir, "local", "relay")) for n in (a, b))


def test_local_space_kept():
    n = Node("lk", "run", "--no-udp")
    zspd("create", n.dir)
    first = local_space(n)
    shutil.rmtree(os.path.join(n.dir, "local"))
    n.start()
    made = local_space(n)
    assert made != first
    c = n.client().local()
    for i in range(50):
        c.put(1, "drafts", i, [b"draft %d" % i])
    c.until(lambda: c.acked == c.seq)
    for how in ("killed", "stopped"):
        if how == "killed":
            n.stop()
        else:
            n.p.terminate()
            n.p.wait()
        n.start()
        assert local_space(n) == made, how
        c = n.client().local()
        c.watch(1, 1, "drafts")
        c.until(lambda: 1 in c.windows and len(c.list(1, "drafts")) == 50)
        assert [v[16] for _, _, v in c.list(1, "drafts")] == [b"draft %d" % i for i in range(50)], how
    s = n.client()
    s.watch(1, 1, "drafts")
    s.until(lambda: 1 in s.windows)
    assert s.list(1, "drafts") == []


def test_local_space_refused_alone():
    def files(at):
        kept = {}
        for where, _, names in os.walk(at):
            for name in names:
                with open(os.path.join(where, name), "rb") as f:
                    kept[os.path.relpath(os.path.join(where, name), at)] = f.read()
        return kept

    for case in ("not_sound", "another_key"):
        n = Node("lr-" + case, "run", "--no-udp")
        zspd("create", n.dir)
        at = os.path.join(n.dir, "local")
        if case == "not_sound":
            with open(os.path.join(at, "roster"), "wb") as f:
                f.write(b"not a roster")
        else:
            before = os.path.join(TMP, "lr-before")
            zspd("create", before)
            shutil.rmtree(at)
            shutil.move(os.path.join(before, "local"), at)
        kept = files(at)
        n.start()
        c = n.client()
        for i in range(10):
            c.put(1, "notes", i, [b"note %d" % i])
        c.until(lambda: c.acked == c.seq)
        try:
            n.client().local()
            refused = False
        except (ConnectionError, OSError):
            refused = True
        assert refused, case
        said = n.log()
        assert "local space in " + at in said and "remove " + at in said, case
        n.stop()
        n.start()
        c = n.client()
        c.watch(1, 1, "notes")
        c.until(lambda: 1 in c.windows and len(c.list(1, "notes")) == 10)
        n.stop()
        assert files(at) == kept, case


def test_local_space_never_a_device():
    dev = os.path.join(TMP, "lnd")
    zspd("create", dev)
    at = os.path.join(dev, "local")
    assert os.path.exists(os.path.join(at, "local-space")), "zspd made a local space it did not mark"
    kept = sorted(os.listdir(at))
    for args in (["run", at, "--no-udp", "--listen=127.0.0.1:0"], ["create", at], ["key", at], ["join", at, "00" * 32, "00" * 32, "ws://localhost:1"]):
        p = subprocess.run([BIN, *args], capture_output=True, text=True, timeout=30)
        assert p.returncode != 0 and "is a device's local space" in p.stderr, (args, p.returncode, p.stderr)
    assert sorted(os.listdir(at)) == kept
    zspd("create", os.path.join(TMP, "lnd-none", "local"))


def one(name, tests, file):
    start = time.monotonic()
    try:
        tests[name]()
        Thread.check()
        print(f"ok   {name} {time.monotonic() - start:.2f}s")
        return 0
    except BaseException as e:
        import traceback

        where = [f.lineno for f in traceback.extract_tb(e.__traceback__) if f.filename == file]
        print(f"FAIL {name}: {type(e).__name__} {e} at {where}" + (f"\nlogs in {TMP}" if KEEP else ""))
        for log in sorted(f for f in os.listdir(TMP) if f.endswith(".log")):
            with open(os.path.join(TMP, log), errors="replace") as f:
                print("".join(f"     {log}: {line}" for line in f.readlines()[-40:]), end="")
        return 1
    finally:
        for p in procs:
            end(p)


KEEP = os.environ.get("ZSP_KEEP") == "1"


def forget(path):
    for _ in range(50):
        try:
            shutil.rmtree(path)
            return
        except FileNotFoundError:
            return
        except OSError:
            time.sleep(0.1)
    shutil.rmtree(path, ignore_errors=True)


def main(tests=globals(), file=__file__):
    names = sys.argv[1:] or [n for n in tests if n.startswith("test_")]
    if len(names) == 1:
        code = one(names[0], tests, file)
        if code == 0 or not KEEP:
            forget(TMP)
        sys.stdout.flush()
        sys.stderr.flush()
        os._exit(code)
    os.rmdir(TMP)
    runs = [subprocess.Popen([sys.executable, file, n], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) for n in names]
    for r in runs:
        sys.stdout.write(r.communicate()[0])
    sys.exit(any(r.returncode for r in runs))


if __name__ == "__main__":
    main()
