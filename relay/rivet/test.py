"""The relay as Rivet actors, against a real engine, with zspd devices: python3 relay/rivet/test.py [names...]

The engine is one started here in docker, on a port of its own, from the image the scripts/engine.sh of the rivet opm
fetched names, and removed at the end; or, with RIVET_ENDPOINT set (and RIVET_TOKEN, RIVET_NAMESPACE as it wants them),
that one, of which each test removes what it made, its pools and its actors. With neither docker nor RIVET_ENDPOINT, this
says it skips. Each test runs relay processes of its own, in a pool of its own, so that no actor of its is served by
another's. The relay is build/zsp-relay-rivet here (ZSP_RIVET_RELAY), zspd ZSP's build/zspd (ZSPD), as for
tests/end_to_end.py, whose devices and harness these are.
"""

import functools, json, os, re, resource, secrets, shutil, signal, socket, base64, struct, subprocess, sys, threading, time, urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "tests"))
import end_to_end as e  # noqa: E402

RELAY = os.environ.get("ZSP_RIVET_RELAY", os.path.join(HERE, "build", "zsp-relay-rivet"))
ENDPOINT = os.environ.get("RIVET_ENDPOINT", "").rstrip("/")
TOKEN = os.environ.get("RIVET_TOKEN", "dev")
NAMESPACE = os.environ.get("RIVET_NAMESPACE", "default")
TAKEOVER_S = 10  # how long a restarted relay may take to be given back the actors a killed one hosted (RIVET_ENVOY_STATE)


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


def start_engine():
    """An engine of this run's own, in docker, as rivet's scripts/engine.sh starts one, but under a name of its own, on a
    port docker chooses, labelled as this test's and removed as it stops: never one something else started. Its name,
    and its endpoint."""
    script = os.path.join(HERE, ".opm", "pkg", "github.com", "zeronsh", "rivet", "scripts", "engine.sh")
    with open(script) as f:
        image = re.search(r"rivetdev/engine:[\w.-]+", f.read()).group(0)
    name = f"zsp-test-rivet-{os.getpid()}"
    env = ["RIVET__AUTH__ADMIN_TOKEN=dev", "RIVET__STORAGE__LOG_DIRECTORY=/var/lib/rivet", "RIVET__STORAGE__AUTO_PROVISION_PARTITIONS=true",
           "RIVET__OBJECT_STORAGE__PRIMARY__FILE_SYSTEM__PATH=/var/lib/rivet/objects", "RIVET__TELEMETRY__ENABLED=false"]
    run = subprocess.run(["docker", "run", "-d", "--rm", "--name", name, "--label", "zsp-test=relay/rivet/test.py", "-p", "127.0.0.1::6420",
                          *sum((["-e", v] for v in env), []), image], capture_output=True, text=True)
    if run.returncode != 0:
        raise RuntimeError(f"the engine did not start: {run.stderr}")
    port = subprocess.run(["docker", "port", name, "6420/tcp"], capture_output=True, text=True).stdout.split()
    if not port:
        subprocess.run(["docker", "rm", "-f", name], capture_output=True)
        raise RuntimeError("docker said no port for the engine")
    return name, "http://" + port[0]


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
        self.front = 0  # the system's choice, the first time: the same port after
        self.files = None  # (soft, hard) limits on its descriptors, if set

    def start(self):
        # A port that was the front's a moment ago may be another's for a moment (an outgoing connection's): tried again.
        for attempt in range(20):
            limit = self.files
            self.p = subprocess.Popen(
                [RELAY], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=open(self.logged, "a"), text=True,
                env={**os.environ, "RIVET_ENDPOINT": ENDPOINT, "RIVET_TOKEN": TOKEN, "RIVET_NAMESPACE": NAMESPACE, "RIVET_POOL": self.pool,
                     "RELAY_SECRET": self.secret, "FRONT": f"127.0.0.1:{self.front}",
                     "RIVET_ENVOY_STATE": os.path.join(e.TMP, self.pool + ".envoy"), **self.env},
                preexec_fn=(lambda: resource.setrlimit(resource.RLIMIT_NOFILE, limit)) if limit else None,
            )
            e.procs.append(self.p)
            said = self.p.stdout.readline()
            started = re.match(r"(\w{64}) serving .*, devices at ws://127\.0\.0\.1:(\d+)", said)
            if started or self.front == 0 or "cannot listen" not in self.log():
                break
            self.p.wait()
            time.sleep(0.25)
        assert started, f"the relay did not start: it said {said!r}, and {self.logged} says why"
        self.key, self.front = started.group(1), int(started.group(2))
        connected = self.log().count("rivet: connected to")
        e.eventually("the relay is connected to the engine", lambda: self.log().count("rivet: connected to") > connected, timeout=30)
        return self

    def stop(self):
        self.p.kill()  # never politely
        self.p.wait()

    def taken_over(self, began):
        """Waits for the engine to give a killed process's actors to this one, which it does at once: the relay keeps
        its envoy's key and the actors it hosts in its state file (RIVET_ENVOY_STATE), and the process started again
        reports those stopped."""
        e.eventually("the engine gives the actor to the relay started again",
                     lambda: "rivet: started zsp-relay" in self.log()[began:], timeout=TAKEOVER_S)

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
    took = []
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
        restarted = time.monotonic()
        relay.start()
        a.start(), b.start()
        relay.taken_over(began)
        took.append(time.monotonic() - restarted)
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
    print(f"     {written} written, {len(seen)} passed on before the kills, all of them kept; the actor back on the relay "
          f"started again {', '.join(f'{t:.1f}' for t in took)} s after it started", flush=True)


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


def upgrade(path, *headers, host="127.0.0.1", end=b""):
    """A WebSocket upgrade to this path as a device asks for one, with these header lines besides (or instead of those of
    the same name; "-" leaves one out), and these bytes after it."""
    lines = {"Host": host, "Upgrade": "websocket", "Connection": "Upgrade", "Sec-WebSocket-Version": "13",
             "Sec-WebSocket-Key": base64.b64encode(os.urandom(16)).decode()}
    extra = []
    for h in headers:
        name, _, value = h.partition(": ")
        if name in lines:
            lines[name] = value
        else:
            extra.append(h)
    said = [f"{n}: {v}" for n, v in lines.items() if v != "-"] + extra
    return f"GET {path} HTTP/1.1\r\n".encode() + "".join(line + "\r\n" for line in said).encode() + b"\r\n" + end


def connection(relay, source="127.0.0.1", timeout=10):
    """A TCP connection to the front, from this address of the loopback's."""
    s = socket.socket()
    s.settimeout(timeout)
    s.bind((source, 0))
    s.connect(("127.0.0.1", relay.front))
    return s


def until_closed(s):
    """All a connection is sent, to its end."""
    got = b""
    while True:
        try:
            chunk = s.recv(65536)
        except ConnectionResetError:
            break
        if not chunk:
            break
        got += chunk
    s.close()
    return got


def front_answer(relay, raw, source="127.0.0.1"):
    """What the front answers to these bytes, said on a connection of their own: all of it, to the connection's end."""
    s = connection(relay, source)
    s.sendall(raw)
    return until_closed(s)


def status(answer):
    return answer.split(b"\r\n", 1)[0]


def test_front_takes_only_an_upgrade():
    """The front takes to the engine only what the engine will read as one WebSocket upgrade, of a space, and nothing
    after it: anything else is answered, and closed, and reaches no actor."""
    relay = Rivet().start()
    # What the cases make it log, not what it logged as it started: an engine may turn a new envoy away for a moment
    # (1013, retry_after_ms), which the relay logs as a warning and gets past before start() sees it connected.
    began = len(relay.log())
    sid = os.urandom(32).hex()
    path = "/" + sid
    pipelined =b"GET /actors?namespace=default HTTP/1.1\r\nHost: x\r\n\r\n"
    cases = [
        # A head that is no upgrade, and then a request of its own: as the review had it reach the engine.
        (b"GET " + path.encode() + b" HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n\r\n" + pipelined, b"400"),
        (upgrade(path, end=pipelined), b"400"),  # an upgrade, and something after it before it is answered
        (upgrade(path, end=b"\x81\x84"), b"400"),  # even the start of a frame
        (upgrade(path, "Connection: keep-alive"), b"400"),
        (upgrade(path, "Upgrade: h2c"), b"400"),
        (upgrade(path, "Sec-WebSocket-Key: short"), b"400"),
        (upgrade(path, "Sec-WebSocket-Key: -"), b"400"),  # no key
        (upgrade(path, "Sec-WebSocket-Version: 8"), b"426"),
        (upgrade(path, "X-Smuggled: a\rGET /actors HTTP/1.1"), b"400"),  # a bare CR
        (upgrade(path, "X-Nul: a\x00b"), b"400"),
        (upgrade(path).replace(b"\r\nUpgrade", b"\nUpgrade"), b"400"),  # a bare LF
        (upgrade(path, " folded"), b"400"),  # obs-fold
        (upgrade(path).replace(b"Upgrade: websocket", b"Host: y\r\nUpgrade: websocket"), b"400"),  # two hosts
        (upgrade(path, "Content-Length: 4", end=b"abcd"), b"400"),
        (upgrade(path, "Transfer-Encoding: chunked"), b"400"),
        (upgrade(path).replace(b"GET ", b"POST ", 1), b"405"),
        (upgrade(path).replace(b"HTTP/1.1", b"HTTP/1.0", 1), b"505"),
        (upgrade("http://127.0.0.1" + path), b"400"),  # absolute-form
        (upgrade("/x" + path), b"404"),
        (upgrade(path + "/x"), b"404"),
        (upgrade(path + "?rvt-key=other"), b"404"),
        (upgrade(path.upper()), b"404"),
        (upgrade(path, "Upgrade: -", "Connection: -", "Sec-WebSocket-Key: -", "Sec-WebSocket-Version: -"), b"426"),  # no upgrade at all
    ]
    for raw, code in cases:
        said = status(front_answer(relay, raw))
        assert said.startswith(b"HTTP/1.1 " + code + b" "), (raw, said)
    time.sleep(1)
    assert relay.actors() == {}, "nothing reached the engine"
    logged = relay.log()[began:]
    assert "[WARN" not in logged and "[ERROR" not in logged, logged
    # And what is one is taken: the device's own subprotocol goes with it, the engine's token never does.
    s = connection(relay)
    s.sendall(upgrade(path, "Sec-WebSocket-Protocol: rivet_token.stolen, zsp"))
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = s.recv(4096)
        assert chunk, head
        head += chunk
    assert status(head) == b"HTTP/1.1 101 Switching Protocols", head
    s.close()
    e.eventually("the actor is made", lambda: sid in relay.actors())


def test_front_bounds():
    """The front holds at most FRONT_MOST connections at once, and FRONT_PER_CLIENT from one address; one over is closed
    as it comes, and one let go of makes room."""
    relay = Rivet(FRONT_MOST="5", FRONT_PER_CLIENT="3").start()
    held = [connection(relay, "127.0.0.1") for _ in range(3)]

    def turned_away(source):
        s = connection(relay, source, timeout=3)
        try:
            return s.recv(1) == b""  # closed with nothing said
        except socket.timeout:
            return False  # held, waiting for a head
        except ConnectionResetError:
            return True
        finally:
            s.close()

    def open_still(s):
        s.settimeout(0.3)
        try:
            return s.recv(1) != b""
        except socket.timeout:
            return True
        except ConnectionResetError:
            return False

    assert turned_away("127.0.0.1"), "a fourth from one address is turned away"
    held += [connection(relay, "127.0.0.2") for _ in range(2)]
    assert turned_away("127.0.0.3"), "a sixth in all is turned away"
    assert all(open_still(s) for s in held), "those it took, it holds"
    held.pop().close()
    e.eventually("one let go of makes room", lambda: status(front_answer(relay, b"GET / HTTP/1.1\r\nHost: x\r\n\r\n", "127.0.0.3")) == b"HTTP/1.1 200 OK", timeout=3)
    for s in held:
        s.close()


def test_front_holds_new_spaces_per_address():
    """Each key a device names is an actor the engine keeps a record of: one client connects to at most
    FRONT_SPACES_PER_MINUTE distinct spaces within a minute, again to those as often as it likes, and others are told to
    come back later; and all of them to at most FRONT_ALL_SPACES_PER_MINUTE."""
    relay = Rivet(FRONT_SPACES_PER_MINUTE="3", FRONT_ALL_SPACES_PER_MINUTE="5").start()
    keys = [os.urandom(32).hex() for _ in range(7)]

    def answer(key, source="127.0.0.1"):
        s = connection(relay, source)
        s.sendall(upgrade("/" + key))
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = s.recv(4096)
            if not chunk:
                break
            head += chunk
        s.close()
        return head

    switched = b"HTTP/1.1 101 Switching Protocols"
    for key in keys[:3]:
        assert status(answer(key)) == switched, key
    refused = answer(keys[3])
    assert status(refused) == b"HTTP/1.1 429 Too Many Requests", refused
    assert b"\r\nRetry-After: 60\r\n" in refused
    assert status(answer(keys[0])) == switched, "one it connected to, it may again"
    assert status(answer(keys[3], "127.0.0.2")) == switched, "another address has its own"
    assert status(answer(keys[4], "127.0.0.2")) == switched
    # Five spaces in all, the most.
    refused = answer(keys[5], "127.0.0.3")
    assert status(refused) == b"HTTP/1.1 503 Service Unavailable", refused
    assert b"\r\nRetry-After: 60\r\n" in refused
    assert status(answer(keys[1], "127.0.0.3")) == switched, "a space connected to already is no new one"
    log = relay.log()
    assert log.count("as many as it may (FRONT_SPACES_PER_MINUTE)") == 1, log
    assert log.count("as many as they may (FRONT_ALL_SPACES_PER_MINUTE)") == 1, log
    assert "spaces connected to within a minute, at most: 3 from one client, 24 from an IPv6 /48 (FRONT_SPACES_PER_MINUTE), 5 in all" in log, log


def test_front_waits_for_a_head_only_so_long():
    """A connection that says nothing, or its head a byte at a time, is let go of once 5 s are up."""
    relay = Rivet().start()
    quiet, slow = connection(relay), connection(relay)
    began = time.monotonic()
    ended = {}

    def trickle():
        for c in b"GET / HTTP/1.1\r\nHost: x\r\nX-Slow: " + b"a" * 100:
            try:
                slow.send(bytes([c]))
            except OSError:
                break
            time.sleep(0.25)

    t = threading.Thread(target=trickle, daemon=True)
    t.start()
    for name, s in (("quiet", quiet), ("slow", slow)):
        s.settimeout(15)
        got = until_closed(s)
        ended[name] = time.monotonic() - began
        assert got == b"", (name, got)
    for name, took in ended.items():
        assert 4.5 <= took < 7, f"{name} let go of after {took:.2f} s"
    print(f"     let go of after {ended['quiet']:.2f} s (saying nothing) and {ended['slow']:.2f} s (a byte at a time)", flush=True)


def test_front_behind_a_proxy():
    """A trusted proxy's connections (FRONT_TRUSTED) begin with the PROXY protocol's header, and are counted by the
    client it names: devices behind one proxy are not one client. Anyone else's are counted by their own address, and a
    PROXY header from them is no request."""
    relay = Rivet(FRONT_TRUSTED="127.0.0.2/32", FRONT_PER_CLIENT="2").start()
    key = b"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    v1 = lambda client: f"PROXY TCP4 {client} 127.0.0.1 40000 80\r\n".encode()
    assert status(front_answer(relay, v1("203.0.113.9") + key, "127.0.0.2")) == b"HTTP/1.1 200 OK"
    v2 = b"\r\n\r\n\x00\r\nQUIT\n" + bytes([0x21, 0x11, 0, 12]) + bytes([203, 0, 113, 9, 127, 0, 0, 1, 0x9c, 0x40, 0, 80])
    assert status(front_answer(relay, v2 + key, "127.0.0.2")) == b"HTTP/1.1 200 OK"
    assert status(front_answer(relay, v1("203.0.113.9") + key, "127.0.0.1")) == b"HTTP/1.1 400 Bad Request", "untrusted"
    assert front_answer(relay, key, "127.0.0.2") == b"", "a trusted proxy's connection says whose it is first"

    def through_proxy(client):
        s = connection(relay, "127.0.0.2")
        s.sendall(v1(client))
        return s

    held = [through_proxy("203.0.113.1") for _ in range(2)]
    time.sleep(0.3)  # their headers read, and counted
    third = through_proxy("203.0.113.1")
    third.sendall(key)
    third.settimeout(5)
    assert until_closed(third) == b"", "a third from one client behind the proxy is turned away"
    others = [through_proxy(f"203.0.113.{i}") for i in range(2, 6)]
    for s in others:
        s.sendall(key)
        assert status(until_closed(s)) == b"HTTP/1.1 200 OK", "others behind it are not"
    # A device's WebSocket, through the proxy, reaches its space.
    sid = os.urandom(32).hex()
    s = through_proxy("203.0.113.20")
    s.sendall(upgrade("/" + sid))
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = s.recv(4096)
        assert chunk, head
        head += chunk
    assert status(head) == b"HTTP/1.1 101 Switching Protocols", head
    s.close()
    for h in held:
        h.close()


def test_front_held_to_descriptors():
    """The front holds no more connections at once than the descriptors the process may have open leave room for, two
    for each, with FRONT_FILES_KEPT kept for the rest: devices holding it full never starve the relay of its engine. The
    soft limit is raised to the hard one as the relay starts."""
    relay = Rivet()
    relay.files = (300, 300)
    relay.start()
    assert "at most 22 connections at once, not 4096 (FRONT_MOST): 300 descriptors may be open" in relay.log(), relay.log()
    held = [connection(relay) for _ in range(22)]
    s = connection(relay, timeout=3)
    try:
        assert s.recv(1) == b"", "the 23rd is turned away"
    except ConnectionResetError:
        pass
    s.close()
    # The front full, a space's devices still reach the relay through the gateway: its engine connection and requests
    # had what they needed.
    sid, (a,) = space(relay, "fd", token=TOKEN)
    assert "accept failed" not in relay.log()
    for s in held:
        s.close()
    e.eventually("the front answers again", lambda: status(front_answer(relay, b"GET / HTTP/1.1\r\nHost: x\r\n\r\n")) == b"HTTP/1.1 200 OK")

    raised = Rivet()
    raised.files = (64, 4096)
    raised.start()
    assert "descriptors: at most 4096 open, raised from 64" in raised.log(), raised.log()
    assert "at most 1920 connections at once, not 4096" in raised.log(), raised.log()
    print(f"     {len(held)} held, a space admitted through the gateway meanwhile", flush=True)


def test_front_stops_taking_connections_on_sigterm():
    """SIGTERM: the front takes no more connections at once, before rivet drains, and the process ends once rivet has."""
    relay = Rivet().start()
    key = b"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    assert status(front_answer(relay, key)) == b"HTTP/1.1 200 OK", "the front takes connections until then"
    time.sleep(0.5)
    assert status(front_answer(relay, key)) == b"HTTP/1.1 200 OK", "and goes on taking them"
    assert "told to stop" not in relay.log()
    relay.p.send_signal(signal.SIGTERM)
    e.eventually("the front says it stops", lambda: "told to stop: taking no more connections" in relay.log())

    def refused():
        try:
            connection(relay, timeout=2).close()
            return False
        except ConnectionRefusedError:
            return True

    e.eventually("the front is closed", refused)
    relay.p.wait(timeout=45)
    assert relay.p.returncode == 0, relay.p.returncode
    said = relay.log()
    assert said.index("told to stop") < said.index("rivet: draining"), "the front stops before the actors drain"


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


def test_sleeps_after_letting_go_of_a_stranger():
    """An actor that let go of a connection itself, a stranger that never shook hands, is idle again once nobody else is
    connected, and sleeps."""
    relay = Rivet(SLEEP_MS="1000", HANDSHAKE_MS="1500").start()
    sid, (a,) = space(relay, "st")
    a.stop()
    e.eventually("the actor sleeps once its device has gone", lambda: re.search(r"stopped zsp-relay \S+ \(Sleep\)", relay.log()), timeout=30)
    slept = relay.log().count("(Sleep)")
    stranger = Socket(relay.url() + "/" + sid)
    began = time.monotonic()
    opcode, payload = stranger.receive(timeout=15)
    assert opcode == 0x8 and time.monotonic() - began >= 1.4, (opcode, payload)
    let_go = time.monotonic()
    e.eventually("the actor sleeps again, having let go of the stranger", lambda: relay.log().count("(Sleep)") > slept, timeout=15)
    print(f"     slept {time.monotonic() - let_go:.1f} s after letting go of the stranger (SLEEP_MS 1000)", flush=True)


def test_keys_that_are_no_space():
    """The front says the relay's key, and takes nothing that names no space to the engine; an actor the gateway made for a
    key that is no space's is gone at once; and one made for a space nobody gave a roster or anything else, once nobody is
    connected: neither keeps anything. One that holds a roster stays."""
    relay = Rivet().start()
    with urllib.request.urlopen(relay.url().replace("ws://", "http://") + "/", timeout=10) as r:
        assert r.read().decode().strip() == relay.key
    for path in ("/junk", "/" + "A" * 64, "/" + "0" * 63):
        said = status(front_answer(relay, upgrade(path)))
        assert said == b"HTTP/1.1 404 Not Found", (path, said)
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


def test_actors_no_device_came_to():
    """An actor woken by what is no device of it, keeping nothing, is destroyed: by a plain HTTP request through the
    gateway, an upgrade given up once answered, or one naming another space. The first and last never open the space,
    and go once a device would have had to come (HANDSHAKE_MS). One that keeps a space, woken so, stays."""
    relay = Rivet(HANDSHAKE_MS="1500", SLEEP_MS="1000").start()
    gateway = "http" + relay.gateway("{}", TOKEN)[2:]
    plain = os.urandom(32).hex()
    try:
        urllib.request.urlopen(gateway.format(plain).replace("?", "/" + plain + "?", 1), timeout=10).read()
    except urllib.error.HTTPError:
        pass  # whatever it answers: it is the actor's being made that counts
    given_up = os.urandom(32).hex()
    host, port = relay.host.rsplit(":", 1)
    s = socket.create_connection((host, int(port)), timeout=10)
    target = relay.gateway(given_up, TOKEN).split(relay.host, 1)[1].replace("?", "/" + given_up + "?", 1)
    s.sendall(upgrade(target, host=relay.host))
    s.recv(4096)  # its answer, whatever it is: and then nothing more
    s.close()
    wrong = os.urandom(32).hex()
    refused = Socket(relay.gateway(wrong, TOKEN).replace("?", "/" + "0" * 64 + "?", 1))
    opcode, payload = refused.receive()
    assert opcode == 0x8 and struct.unpack(">H", payload[:2])[0] == 1008, payload
    for key in (plain, given_up, wrong):
        e.eventually("the actor is made", lambda: key in relay.actors(), timeout=15)
    for key in (plain, given_up, wrong):
        e.eventually("an actor no device came to, keeping nothing, is destroyed", lambda: relay.actors()[key]["destroy_ts"] is not None, timeout=15)
    for key in (plain, wrong):
        assert f"zsp-relay {key}: woken, but no device came, and it keeps nothing: destroyed" in relay.log(), key
    sid, (a,) = space(relay, "ua")
    a.stop()
    e.eventually("the space's actor sleeps", lambda: re.search(r"stopped zsp-relay \S+ \(Sleep\)", relay.log()), timeout=30)
    slept = len(relay.log())
    try:
        urllib.request.urlopen(gateway.format(sid).replace("?", "/" + sid + "?", 1), timeout=10).read()
    except urllib.error.HTTPError:
        pass
    e.eventually("the space's actor wakes", lambda: "rivet: started zsp-relay" in relay.log()[slept:], timeout=15)
    time.sleep(3)  # twice HANDSHAKE_MS
    assert relay.actors()[sid]["destroy_ts"] is None, "a space that keeps anything stays"
    assert "it keeps nothing" not in relay.log()[slept:], relay.log()[slept:]


def test_memory_is_shared_among_spaces():
    """What is kept in memory (PAGES_KEPT, LOG_KEPT) is the process's: a space holding more than its share as another
    opens beside it lets go of what is past it, and reads it again when wanted. Spaces strangers opened, holding
    nothing, take no share."""
    relay = Rivet(PAGES_KEPT="200", LOG_KEPT=str(1 << 20), LOG_DEBUG="1").start()
    sid, (a, b) = space(relay, "ma", "mb")
    ca = a.client()
    for i in range(1500):
        ca.put(1, "chat", i, [b"x" * 1000])
    cb = b.client()
    cb.watch(1, 1, "chat")
    cb.until(lambda: len(cb.list(1, "chat")) == 1500, 60)
    trimmed = rf"zsp-relay {sid}: trimmed to its share: (\d+) pages kept of (\d+), (\d+) bytes of the log of (\d+)"
    assert not re.search(trimmed, relay.log()), "alone, it has the whole budget"
    # Strangers, connected to spaces of keys of their own and holding nothing, are no spaces to share it with.
    strangers = []
    for _ in range(8):
        stranger = Socket(relay.url() + "/" + os.urandom(32).hex())
        stranger.send(0x1, b"ping")
        assert stranger.receive() == (0x1, b"pong")
        strangers.append(stranger)
    assert relay.log().count("opened in") >= 9, "their spaces were opened"
    time.sleep(1)
    assert not re.search(trimmed, relay.log()), "strangers shrink no share"
    for stranger in strangers:
        stranger.s.close()
    space(relay, "mc")
    e.eventually("the space past its share as another opens is trimmed", lambda: re.search(trimmed, relay.log()), timeout=15)
    pages, pages_held, kept, held = map(int, re.search(trimmed, relay.log()).groups())
    assert pages <= 100 and kept <= 1 << 19 < held, (pages, pages_held, kept, held)
    c = newcomer(relay, a, sid, "md")
    c.start()
    cc = c.client()
    cc.until(lambda: cc.scopes, 30)
    cc.watch(1, 1, "chat")
    cc.until(lambda: len(cc.list(1, "chat")) == 1500, 60)
    print(f"     {held} bytes of the log held, {kept} kept once another space opened ({pages_held} and {pages} pages); a new device then had all 1500 rows", flush=True)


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


def ended(signum, frame):
    raise SystemExit(128 + signum)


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
    if not engine:
        # Told to stop, a test ends as one that failed does: what it started is ended, and what it made in the engine
        # removed (cleaned). Its processes are told too, being of its group.
        for sig in (signal.SIGTERM, signal.SIGINT):
            signal.signal(sig, ended)
    tests = None
    try:
        if engine:
            # e.main ends a run of one test with os._exit, past any finally: so the tests run in a process of their own,
            # and this one removes the engine whatever they do. It runs none itself, and keeps nothing in e.TMP. Told to
            # stop, it tells them, in a group of their own (so that a terminal's ^C reaches them only so), and waits.
            os.rmdir(e.TMP)
            tests = subprocess.Popen([sys.executable, __file__, *sys.argv[1:]], start_new_session=True)
            for sig in (signal.SIGTERM, signal.SIGINT):
                signal.signal(sig, ended)
            sys.exit(tests.wait())
        e.main({name: cleaned(test) for name, test in globals().items() if name.startswith("test_")}, __file__)
    finally:
        if tests and tests.poll() is None:
            try:
                os.killpg(tests.pid, signal.SIGTERM)
                tests.wait(timeout=30)
            except subprocess.TimeoutExpired:
                os.killpg(tests.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            tests.wait()
        if engine:
            subprocess.run(["docker", "rm", "-f", engine], capture_output=True)


if __name__ == "__main__":
    main()
