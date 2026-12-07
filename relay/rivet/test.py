"""The relay as Rivet actors, against a real engine, with zspd devices: python3 relay/rivet/test.py [names...]

The engine is one started here in docker, on a port of its own, from the image the scripts/engine.sh of the rivet opm
fetched names, and removed at the end; or, with RIVET_ENDPOINT set (and RIVET_TOKEN, RIVET_NAMESPACE as it wants them),
that one, of which each test removes what it made, its pools and its actors. With neither docker nor RIVET_ENDPOINT, this
says it skips. Each test runs relay processes of its own, in a pool of its own, so that no actor of its is served by
another's. The relay is build/zsp-relay-rivet here (ZSP_RIVET_RELAY), zspd ZSP's build/zspd (ZSPD), as for
tests/end_to_end.py, whose devices and harness these are.
"""

import functools, json, os, re, secrets, shutil, socket, base64, struct, subprocess, sys, threading, time, urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "tests"))
import end_to_end as e  # noqa: E402

RELAY = os.environ.get("ZSP_RIVET_RELAY", os.path.join(HERE, "build", "zsp-relay-rivet"))
ENDPOINT = os.environ.get("RIVET_ENDPOINT", "").rstrip("/")
TOKEN = os.environ.get("RIVET_TOKEN", "dev")
NAMESPACE = os.environ.get("RIVET_NAMESPACE", "default")
ENVOY_LOST_MS = 40_000  # rivet's envoy.odin: how long the engine waits on an envoy it hears nothing from


def api(method, path, body=None, token=None):
    request = urllib.request.Request(
        ENDPOINT + path, method=method, data=None if body is None else json.dumps(body).encode(),
        headers={"authorization": "Bearer " + (token or TOKEN), "content-type": "application/json"},
    )
    with urllib.request.urlopen(request, timeout=10) as r:
        return r.read()


def engine_answers():
    try:
        return b"namespaces" in api("GET", "/namespaces")
    except OSError:
        return False


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def start_engine():
    """An engine of this run's own, in docker, as rivet's scripts/engine.sh starts one, but on a free port and under a name
    of its own: never one something else started. Its name, and its endpoint."""
    script = os.path.join(HERE, ".opm", "pkg", "github.com", "zeronsh", "rivet", "scripts", "engine.sh")
    with open(script) as f:
        image = re.search(r"rivetdev/engine:[\w.-]+", f.read()).group(0)
    name, port = f"zsp-test-rivet-{os.getpid()}", free_port()
    env = ["RIVET__AUTH__ADMIN_TOKEN=dev", "RIVET__STORAGE__LOG_DIRECTORY=/var/lib/rivet", "RIVET__STORAGE__AUTO_PROVISION_PARTITIONS=true",
           "RIVET__OBJECT_STORAGE__PRIMARY__FILE_SYSTEM__PATH=/var/lib/rivet/objects", "RIVET__TELEMETRY__ENABLED=false"]
    run = subprocess.run(["docker", "run", "-d", "--name", name, "-p", f"127.0.0.1:{port}:6420", *sum((["-e", v] for v in env), []), image],
                         capture_output=True, text=True)
    if run.returncode != 0:
        raise RuntimeError(f"the engine did not start: {run.stderr}")
    return name, f"http://127.0.0.1:{port}"


def engine_ready():
    deadline = time.monotonic() + 120
    while not engine_answers():
        if time.monotonic() > deadline:
            raise RuntimeError("the engine never answered")
        time.sleep(0.5)
    try:
        api("POST", "/namespaces", {"name": NAMESPACE})
    except urllib.error.HTTPError:
        pass  # there already


class Rivet:
    """A relay process serving actors of a pool of its own, with a front on a port of its own: start() again after stop()
    serves the same actors, under the same key, at the same address, as a relay restarted does. What it made is removed
    from the engine as the test ends."""

    count = 0
    made = []

    def __init__(self, **env):
        Rivet.count += 1
        self.pool = f"zsp-{os.getpid()}-{Rivet.count}"
        self.secret, self.env, self.p = secrets.token_hex(32), env, None
        api("PUT", f"/pools/{self.pool}?namespace={NAMESPACE}", {})
        Rivet.made.append(self)
        self.logged = os.path.join(e.TMP, self.pool + ".log")
        self.host = ENDPOINT.split("://", 1)[1]
        self.front = free_port()

    def start(self):
        self.p = subprocess.Popen(
            [RELAY], stdout=subprocess.PIPE, stderr=open(self.logged, "a"), text=True,
            env={**os.environ, "RIVET_ENDPOINT": ENDPOINT, "RIVET_TOKEN": TOKEN, "RIVET_NAMESPACE": NAMESPACE, "RIVET_POOL": self.pool,
                 "RELAY_SECRET": self.secret, "FRONT": f"127.0.0.1:{self.front}", **self.env},
        )
        e.procs.append(self.p)
        said = self.p.stdout.readline()
        started = re.match(r"(\w{64}) serving", said)
        assert started, f"the relay did not start: it said {said!r}, and {self.logged} says why"
        self.key = started.group(1)
        connected = self.log().count("rivet: connected to")
        e.eventually("the relay is connected to the engine", lambda: self.log().count("rivet: connected to") > connected, timeout=30)
        return self

    def stop(self):
        self.p.kill()  # never politely
        self.p.wait()

    def taken_over(self, began):
        """Waits for the engine to give a killed process's actors to this one. It gives them once it holds the old one
        lost: after the envoy_lost_threshold rivet's envoy tells it (ENVOY_LOST_MS), as nothing tells it sooner that a
        process that was killed is gone."""
        e.eventually("the engine gives the actor to the relay started again",
                     lambda: "rivet: started zsp-relay" in self.log()[began:], timeout=ENVOY_LOST_MS / 1000 + 15)

    def url(self):
        """The relay's address, as spaces are given it: its front, with no token in it. Each device adds its space."""
        return f"ws://127.0.0.1:{self.front}"

    def gateway(self, space, token):
        """A space's address at Rivet's gateway itself, naming the space's actor, with a token in it."""
        return (f"ws://{self.host}/gateway/zsp-relay?rvt-namespace={NAMESPACE}&rvt-method=getOrCreate&rvt-key={space}"
                f"&rvt-runner={self.pool}&rvt-token={token}")

    def actors(self):
        """Its actors, by key, destroyed ones among them."""
        listed = json.loads(api("GET", f"/actors?namespace={NAMESPACE}&name=zsp-relay&include_destroyed=true&limit=100"))["actors"]
        return {a["key"]: a for a in listed if a["pool"] == self.pool}

    def remove(self):
        """What it made in the engine: its actors, and its pool."""
        if self.p and self.p.poll() is None:
            self.stop()
        try:
            for a in self.actors().values():
                if a["destroy_ts"] is None:
                    api("DELETE", f"/actors/{a['actor_id']}?namespace={NAMESPACE}")
            api("DELETE", f"/pools/{self.pool}?namespace={NAMESPACE}")
        except OSError:
            pass  # an engine that is gone has nothing left of it

    def log(self):
        with open(self.logged, errors="replace") as f:
            return f.read()


def gateway_token():
    """A token good only for reaching actors through the gateway, and making them there: as Rivet Cloud's publishable
    ones are. The engine mints one of a day at most (auth.jwt.max_duration)."""
    grants = [{"resource": "actor", "target": "any", "operations": ["create"]},
              {"resource": "actor_gateway", "target": "any", "operations": ["read", "create"]}]
    return json.loads(api("POST", "/auth/tokens", {"namespace": NAMESPACE, "duration": 86400, "grants": grants}))["token"]


def space(relay, *names, options=(), token=None):
    """A space whose relay is this one, and devices of it that share scope 1, each started and knowing who belongs: at the
    relay's front, or with a token at the gateway itself."""
    devices = [e.Node(n, "run", "--no-udp", *options) for n in names]
    sid = e.zspd("create", devices[0].dir)
    url = relay.gateway(sid, token) if token else relay.url()
    e.zspd("relay", devices[0].dir, relay.key, url)
    for d in devices[1:]:
        e.zspd("admit", devices[0].dir, e.zspd("key", d.dir), "1")
        e.zspd("join", d.dir, sid, relay.key, url)
    for d in devices:
        d.start()
    for d in devices:
        e.eventually("every device hears who belongs", lambda: os.path.exists(os.path.join(d.dir, sid, "roster")), timeout=30)
        # Which the relay has kept: a device is admitted once it has.
        e.eventually("every device is admitted by the relay", lambda: "admitted by the relay" in d.log(), timeout=30)
    return sid, devices


def newcomer(relay, owner, sid, name, options=()):
    """A device admitted now, which has nothing of the space but what the relay gives it."""
    n = e.Node(name, "run", "--no-udp", *options)
    e.zspd("admit", owner.dir, e.zspd("key", n.dir), "1")
    e.zspd("join", n.dir, sid, relay.key, relay.url())
    return n


def chat(client):
    """The values of the chat's rows, of those whose value has come as well as their place: a client catching up may
    have one and not yet the other."""
    return [v[16] for _, _, v in client.list(1, "chat") if 16 in v]


def test_sync_and_catch_up():
    """As test_durable_object has it of the relay on Durable Objects: two devices sync through the relay, live frames and a
    call pass, and a device that was away while all happened catches up from the relay alone, with nobody else online;
    one without the credential is told nothing."""
    relay = Rivet(ACCESS_TOKEN="sesame").start()
    sid, (a, b) = space(relay, "p", "q", options=["--credential=sesame"])
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "chat")
    cb.until(lambda: 1 in cb.windows)
    for i in range(300):
        ca.put(1, "chat", i, [b"message %d" % i])
    cb.until(lambda: len(cb.list(1, "chat")) == 300, 30)
    row = cb.list(1, "chat")[-1][1]
    ca.live(row, 17, b"pieceone", 0, b"hello")
    cb.until(lambda: cb.lives)
    e.serve(cb, 1, "add", lambda device, body: body + b"!")
    stop = threading.Event()

    def answer():
        while not stop.is_set():
            cb.drain(0.05)

    answering = e.Thread(target=answer)
    answering.start()
    held = None
    try:
        ca.until(lambda: len(ca.devices) == 2)
        held = e.Thread(target=e.pause, args=(b.p, 1.5))
        held.start()
        time.sleep(0.1)
        ca.send(e.zsp.CALL, e.zsp.varint(9) + ca.devices[1][0] + e.zsp.varint(1) + e.zsp.varint(3) + b"add\0" + bytes([e.zsp.URGENCY]) + b"hi")
        ca.calls[9] = {"data": [], "ended": False, "fault": None}
        ca.until(lambda: ca.calls[9]["data"] == [b"hi!"])
    finally:
        if held:
            held.join()
        stop.set()
        answering.join()

    a.stop(), b.stop()
    c = newcomer(relay, a, sid, "r", ["--credential=sesame"])
    d = e.Node("s", "run", "--no-udp")
    e.zspd("join", d.dir, sid, relay.key, relay.url())
    d.start()
    a.start()
    time.sleep(2)  # long enough to give the relay the roster that admits c, as any device would
    a.stop()
    c.start()
    cc = c.client()
    cc.until(lambda: cc.scopes)
    cc.watch(1, 1, "chat")
    cc.until(lambda: len(cc.list(1, "chat")) == 300, 30)
    assert chat(cc) == [b"message %d" % i for i in range(300)]
    assert not os.path.exists(os.path.join(d.dir, sid, "roster")), "the device without the credential was told nothing"


def test_offline_and_back():
    """A device away while the other writes catches up as it comes back, and what it wrote while away reaches the other.
    Through the gateway itself, with a token in the space's address that is good for nothing but reaching actors there."""
    relay = Rivet().start()
    token = gateway_token()
    try:
        api("GET", f"/actors?namespace={NAMESPACE}&name=zsp-relay", token=token)
        raise AssertionError("the token lists actors")
    except urllib.error.HTTPError as refused:
        assert refused.code == 403, refused.code
    sid, (a, b) = space(relay, "oa", "ob", token=token)
    ca = a.client()
    ca.put(1, "chat", 0, [b"before"])
    ca.until(lambda: ca.acked == ca.seq)
    b.stop()
    for i in range(1, 51):
        ca.put(1, "chat", i, [b"while b was away %d" % i])
    ca.until(lambda: ca.acked == ca.seq)
    b.start()
    cb = b.client()
    cb.watch(1, 1, "chat")
    cb.until(lambda: len(cb.list(1, "chat")) == 51, 30)
    a.stop()
    cb.put(1, "chat", 51, [b"while a was away"])
    cb.until(lambda: cb.acked == cb.seq)
    a.start()
    ca = a.client()
    ca.watch(1, 1, "chat")
    ca.until(lambda: len(ca.list(1, "chat")) == 52, 30)
    assert chat(ca)[-1] == b"while a was away"


def test_relay_killed_loses_nothing_it_passed_on():
    """The relay's process killed while a device writes, again and again: everything another device was given through it
    before it was killed, a device that comes afterwards is given by the relay alone, with neither of them online. What
    the relay passes on, it has kept: it says nothing of what it has not (SPEC: a kill loses only an unacknowledged
    stretch from the end)."""
    relay = Rivet().start()
    sid, (a, b) = space(relay, "ka", "kb")
    seen = set()
    written = 0
    for round in range(3):
        ca, cb = a.client(), b.client()
        cb.watch(1, 1, "chat")
        cb.until(lambda: 1 in cb.windows)
        stop = threading.Event()

        def write():
            nonlocal written
            while not stop.is_set():
                ca.put(1, "chat", written, [b"m%d" % written])
                written += 1
                ca.drain(0.002)

        writer = e.Thread(target=write)
        writer.start()
        time.sleep(0.5 + round * 0.37)
        try:
            cb.until(lambda: len(cb.list(1, "chat")) > len(seen), 30)
            cb.drain(0.05)
        finally:
            relay.stop()  # killed, in the midst of it
            stop.set()
            writer.join()
        cb.drain(0.2)  # whatever was on its way
        now = set(chat(cb))
        assert seen <= now, "b lost nothing it had"
        seen = now
        a.stop(), b.stop()
        began = len(relay.log())
        relay.start()
        a.start(), b.start()
        relay.taken_over(began)
        if round == 2:
            a.stop(), b.stop()
    c = newcomer(relay, a, sid, "kc")
    admitted = a.log().count("admitted by the relay")
    a.start()  # to give the relay the roster that admits c
    e.eventually("a is admitted by the relay again", lambda: a.log().count("admitted by the relay") > admitted, timeout=30)
    time.sleep(1)
    a.stop()
    c.start()
    cc = c.client()
    cc.until(lambda: cc.scopes, 30)
    cc.watch(1, 1, "chat")
    cc.until(lambda: seen <= set(chat(cc)), 30)
    print(f"     {written} written, {len(seen)} passed on before the kills, all of them kept", flush=True)


def test_sleep_and_wake():
    """With nobody connected and nothing due, the actor sleeps, having checkpointed, so that waking replays nothing; and
    woken by a device, it has all it had."""
    relay = Rivet(SLEEP_MS="1000").start()
    sid, (a, b) = space(relay, "sa", "sb")
    ca = a.client()
    for i in range(200):
        ca.put(1, "chat", i, [b"x" * 100])
    cb = b.client()
    cb.watch(1, 1, "chat")
    cb.until(lambda: len(cb.list(1, "chat")) == 200, 30)
    c = newcomer(relay, a, sid, "sc")
    time.sleep(3)  # the roster that admits sc, kept by the relay; and three times SLEEP_MS, with devices connected
    assert "(Sleep)" not in relay.log(), "it stays awake while devices are connected"
    a.stop(), b.stop()
    e.eventually("the actor sleeps", lambda: re.search(r"stopped zsp-relay \S+ \(Sleep\)", relay.log()), timeout=30)
    assert relay.actors()[sid]["destroy_ts"] is None, "a space it holds a roster of, it keeps"
    slept = relay.log()
    began = time.monotonic()
    c.start()
    cc = c.client()
    cc.until(lambda: cc.scopes, 30)
    cc.watch(1, 1, "chat")
    cc.until(lambda: len(cc.list(1, "chat")) == 200, 30)
    took = time.monotonic() - began
    woke = relay.log()[len(slept):]
    opened = re.findall(r"opened in ([\d.]+) ms: (\d+) branches, (\d+) log reads of (\d+) bytes, (\d+) pages read, log from (\d+) to (\d+)", woke)
    assert opened, "it woke, and opened the space again"
    ms, branches, reads, read, pages, start, tail = opened[0]
    assert start == tail, f"it checkpointed as it slept, and so replayed nothing: from {start} to {tail}"
    print(f"     woke and opened the space in {ms} ms ({branches} branches, {pages} pages read); a new device had all 200 rows {took * 1000:.0f} ms after starting", flush=True)


def test_latency():
    """What one small write costs, from a device's client through the relay to another's: said, not bounded."""
    relay = Rivet().start()
    sid, (a, b) = space(relay, "la", "lb")
    ca, cb = a.client(), b.client()
    cb.watch(1, 1, "chat")
    cb.until(lambda: 1 in cb.windows)
    took = []
    for i in range(60):
        t = time.monotonic()
        ca.put(1, "chat", i, [b"x" * 100])
        cb.until(lambda: len(cb.list(1, "chat")) == i + 1, 30)
        took.append(time.monotonic() - t)
    took.sort()
    print(f"     a write to another device's client: median {took[30] * 1000:.1f} ms, 90th {took[54] * 1000:.1f} ms, worst {took[-1] * 1000:.1f} ms", flush=True)


def test_web_devices():
    """Web devices, as browsers have them, with a zspd device through the relay: web/test/live.ts, as web/test/end_to_end.ts
    runs it through zspd's relay and the Durable Object (see web.ts)."""
    wasm = os.path.join(ROOT, "web", "src", "node.wasm")
    assert os.path.exists(wasm), f"no web node at {wasm}: ./x builds it (web_wasm)"
    relay = Rivet().start()
    done = subprocess.run(
        ["node", os.path.join(HERE, "web.ts")], capture_output=True, text=True, timeout=600,
        env={**os.environ, "RELAY_KEY": relay.key, "RELAY_URL": relay.url(), "ZSPD": e.BIN},
    )
    sys.stdout.write("".join("     " + line + "\n" for line in done.stdout.splitlines() if line.startswith("ok ")))
    assert done.returncode == 0, f"web.ts failed ({done.returncode}):\n{done.stdout[-4000:]}{done.stderr[-4000:]}"


class Socket:
    """A WebSocket of its own, as a browser's: to see what the relay says to text and to a path."""

    def __init__(self, url):
        rest = url.split("://", 1)[1]
        hostport, path = rest.split("/", 1)
        host, port = hostport.rsplit(":", 1)
        self.s = socket.create_connection((host, int(port)), timeout=10)
        key = base64.b64encode(os.urandom(16)).decode()
        self.s.sendall(
            f"GET /{path} HTTP/1.1\r\nHost: {hostport}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            f"Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {key}\r\n\r\n".encode()
        )
        self.buf = b""
        while b"\r\n\r\n" not in self.buf:
            chunk = self.s.recv(4096)
            assert chunk, "the upgrade was answered"
            self.buf += chunk
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        assert b" 101 " in head.split(b"\r\n")[0], head

    def send(self, opcode, payload):
        mask = os.urandom(4)
        n = len(payload)
        head = bytes([0x80 | opcode]) + (bytes([0x80 | n]) if n < 126 else bytes([0x80 | 126]) + struct.pack(">H", n))
        self.s.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

    def take(self, n):
        while len(self.buf) < n:
            chunk = self.s.recv(4096)
            if not chunk:
                raise ConnectionError("closed without a close")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def receive(self, timeout=10):
        """(opcode, payload) of the next frame."""
        self.s.settimeout(timeout)
        b0, b1 = self.take(2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack(">H", self.take(2))[0]
        elif n == 127:
            n = struct.unpack(">Q", self.take(8))[0]
        return b0 & 0x0F, self.take(n)


def test_ping_text_and_strangers():
    """The text "ping" is answered "pong" and nothing else in text is taken; a path naming another space than the actor's
    is closed; and a connection that never shakes hands is let go of once HANDSHAKE_MS is up."""
    relay = Rivet(HANDSHAKE_MS="1500").start()
    sid, (a,) = space(relay, "pa")
    front = relay.url() + "/" + sid
    s = Socket(front)
    s.send(0x1, b"ping")
    assert s.receive() == (0x1, b"pong")
    s.send(0x1, b"hello")
    opcode, payload = s.receive()
    assert opcode == 0x8, (opcode, payload)
    wrong = Socket(relay.gateway(sid, TOKEN).replace("?", "/" + "0" * 64 + "?", 1))
    opcode, payload = wrong.receive()
    assert opcode == 0x8 and struct.unpack(">H", payload[:2])[0] == 1008, payload
    stranger = Socket(front)
    began = time.monotonic()
    opcode, payload = stranger.receive(timeout=15)
    waited = time.monotonic() - began
    assert opcode == 0x8 and waited >= 1.4, (opcode, payload, waited)
    print(f"     a stranger let go of after {waited:.2f} s", flush=True)


def test_keys_that_are_no_space():
    """The front says the relay's key, and takes nothing that names no space to the engine; an actor the gateway made for a
    key that is no space's is gone at once; and one made for a space nobody gave a roster or anything else, once nobody is
    connected: neither keeps anything. One that holds a roster stays."""
    relay = Rivet().start()
    with urllib.request.urlopen(relay.url().replace("ws://", "http://") + "/", timeout=10) as r:
        assert r.read().decode().strip() == relay.key
    for path in ("/junk", "/" + "A" * 64, "/" + "0" * 63):
        try:
            Socket(relay.url() + path)
            raise AssertionError(f"the front took {path}")
        except AssertionError as refused:
            assert b" 404 " in str(refused).encode() or "404" in str(refused), refused
    assert relay.actors() == {}, "nothing reached the engine"
    junk = Socket(relay.gateway("junk", TOKEN).replace("?", "/junk?", 1))
    opcode, payload = junk.receive()
    assert opcode == 0x8 and struct.unpack(">H", payload[:2])[0] == 1008, payload
    e.eventually("the actor for a key that is no space's is destroyed", lambda: relay.actors().get("junk", {}).get("destroy_ts") is not None)
    nobody = os.urandom(32).hex()
    s = Socket(relay.url() + "/" + nobody)
    s.send(0x1, b"ping")
    assert s.receive() == (0x1, b"pong")
    s.s.close()
    e.eventually("the actor for a space nobody gave a roster of is destroyed", lambda: relay.actors().get(nobody, {}).get("destroy_ts") is not None)
    sid, (a,) = space(relay, "na")
    a.stop()
    time.sleep(2)
    assert relay.actors()[sid]["destroy_ts"] is None, "a space it holds a roster of, it keeps"


def cleaned(test):
    """A test, which removes from the engine what it made there however it ends."""

    @functools.wraps(test)
    def run():
        try:
            test()
        finally:
            for relay in Rivet.made:
                relay.remove()

    return run


def main():
    global ENDPOINT
    if not os.path.exists(RELAY):
        print(f"skip relay/rivet: no relay built at {RELAY} (opm build src -out:build/zsp-relay-rivet, in relay/rivet)")
        return os.rmdir(e.TMP)  # made as end_to_end was imported, for tests that do not run
    engine = None
    if ENDPOINT:
        if not engine_answers():
            print(f"skip relay/rivet: no Rivet engine answers at RIVET_ENDPOINT {ENDPOINT}")
            return os.rmdir(e.TMP)
    elif shutil.which("docker") is None:
        print("skip relay/rivet: no RIVET_ENDPOINT, and no docker to start an engine with")
        return os.rmdir(e.TMP)
    else:
        try:
            engine, ENDPOINT = start_engine()
            os.environ["RIVET_ENDPOINT"] = ENDPOINT  # the tests', each run in a process of its own
            engine_ready()
        except RuntimeError as failed:
            print(f"FAIL relay/rivet: {failed}")
            if engine:
                subprocess.run(["docker", "rm", "-f", engine], capture_output=True)
            os.rmdir(e.TMP)
            sys.exit(1)
    try:
        if engine:
            # e.main ends a run of one test with os._exit, past any finally: so the tests run in a process of their own,
            # and this one removes the engine whatever they do. It runs none itself, and keeps nothing in e.TMP.
            os.rmdir(e.TMP)
            sys.exit(subprocess.run([sys.executable, __file__, *sys.argv[1:]]).returncode)
        e.main({name: cleaned(test) for name, test in globals().items() if name.startswith("test_")}, __file__)
    finally:
        if engine:
            subprocess.run(["docker", "rm", "-f", engine], capture_output=True)


if __name__ == "__main__":
    main()
