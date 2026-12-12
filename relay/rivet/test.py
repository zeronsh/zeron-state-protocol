import functools, json, os, re, resource, secrets, shutil, signal, socket, base64, struct, subprocess, sys, threading, time, urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "tests"))
import end_to_end as e

RELAY = os.environ.get("ZSP_RIVET_RELAY", os.path.join(HERE, "build", "zsp-relay-rivet"))
ENDPOINT = os.environ.get("RIVET_ENDPOINT", "").rstrip("/")
TOKEN = os.environ.get("RIVET_TOKEN", "dev")
NAMESPACE = os.environ.get("RIVET_NAMESPACE", "default")
TAKEOVER_S = 10


ENGINE_BUSY_S = 10
HANG_S = 60


def storage_refused(said):
    try:
        said = json.loads(said)
    except ValueError:
        return False
    return isinstance(said, dict) and said.get("group") == "depot" and said.get("code") == "overloaded"


def api(method, path, body=None, token=None):
    request = urllib.request.Request(
        ENDPOINT + path, method=method, data=None if body is None else json.dumps(body).encode(),
        headers={"authorization": "Bearer " + (token or TOKEN), "content-type": "application/json"},
    )
    deadline = time.monotonic() + ENGINE_BUSY_S
    while True:
        try:
            with urllib.request.urlopen(request, timeout=10) as r:
                return r.read()
        except urllib.error.HTTPError as busy:
            said = busy.read().decode(errors="replace")
            again = busy.code == 503 or busy.code == 400 and storage_refused(said)
            if not again or time.monotonic() >= deadline:
                raise urllib.error.HTTPError(busy.url, busy.code, f"{busy.reason}: {method} {path} answered {said}", busy.headers, None) from None
            wait = busy.headers.get("retry-after", "")
            time.sleep(min(float(wait) if wait.replace(".", "", 1).isdigit() else 0.25, max(0.0, deadline - time.monotonic())))


def engine_answers():
    try:
        return b"namespaces" in api("GET", "/namespaces")
    except OSError:
        return False


def start_engine():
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
        pass


class Rivet:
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
        self.front = 0
        self.files = None

    def start(self):
        connected = self.log().count("rivet: connected to") if os.path.exists(self.logged) else 0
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
        e.eventually("the relay is connected to the engine", lambda: self.log().count("rivet: connected to") > connected, timeout=30)
        return self

    def stop(self):
        self.p.kill()
        self.p.wait()

    def taken_over(self, began):
        e.eventually("the engine gives the actor to the relay started again",
                     lambda: "rivet: started zsp-relay" in self.log()[began:], timeout=TAKEOVER_S)

    def url(self):
        return f"ws://127.0.0.1:{self.front}"

    def gateway(self, space, token):
        return (f"ws://{self.host}/gateway/zsp-relay?rvt-namespace={NAMESPACE}&rvt-method=getOrCreate&rvt-key={space}"
                f"&rvt-runner={self.pool}&rvt-token={token}")

    def actors(self):
        listed = json.loads(api("GET", f"/actors?namespace={NAMESPACE}&name=zsp-relay&include_destroyed=true&limit=100"))["actors"]
        return {a["key"]: a for a in listed if a["pool"] == self.pool}

    def remove(self):
        if self.p and self.p.poll() is None:
            self.stop()
        e.eventually("the engine lets go of the relay's node", lambda: not self.nodes(), timeout=HANG_S)
        for a in self.actors().values():
            if a["destroy_ts"] is None:
                api("DELETE", f"/actors/{a['actor_id']}?namespace={NAMESPACE}")
        api("DELETE", f"/pools/{self.pool}?namespace={NAMESPACE}")

    def nodes(self):
        return json.loads(api("GET", f"/pools/{self.pool}/nodes?namespace={NAMESPACE}"))["nodes"]

    def rosters(self, sid):
        return self.log().count(f"zsp-relay {sid}: kept a roster")

    def log(self):
        with open(self.logged, errors="replace") as f:
            return f.read()


def gateway_token():
    grants = [{"resource": "actor", "target": "any", "operations": ["create"]},
              {"resource": "actor_gateway", "target": "any", "operations": ["read", "create"]}]
    return json.loads(api("POST", "/auth/tokens", {"namespace": NAMESPACE, "duration": 86400, "grants": grants}))["token"]


def space(relay, *names, options=(), token=None):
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
        e.eventually("every device is admitted by the relay", lambda: "admitted by the relay" in d.log(), timeout=30)
    e.eventually("the relay keeps the space's roster", lambda: relay.rosters(sid), timeout=30)
    return sid, devices


def newcomer(relay, owner, sid, name, options=()):
    n = e.Node(name, "run", "--no-udp", *options)
    e.zspd("admit", owner.dir, e.zspd("key", n.dir), "1")
    e.zspd("join", n.dir, sid, relay.key, relay.url())
    return n


def chat(client):
    return [v[16] for _, _, v in client.list(1, "chat") if 16 in v]


def test_sync_and_catch_up():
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
    kept = relay.rosters(sid)
    a.start()
    e.eventually("the relay keeps the roster that admits r", lambda: relay.rosters(sid) > kept, timeout=30)
    a.stop()
    c.start()
    cc = c.client()
    cc.until(lambda: cc.scopes)
    cc.watch(1, 1, "chat")
    cc.until(lambda: len(cc.list(1, "chat")) == 300, 30)
    assert chat(cc) == [b"message %d" % i for i in range(300)]
    assert not os.path.exists(os.path.join(d.dir, sid, "roster")), "the device without the credential was told nothing"


def rivet_peaks(relay, sid):
    said = re.findall(rf"zsp-relay {sid}: device \d+: at most (\d+) bytes handed it and not marked as come, at most (\d+) waiting, at most (\d+) allowed", relay.log())
    held = re.findall(rf"zsp-relay {sid}: at most (\d+) bytes held for its devices at once", relay.log())
    assert said and held, "the relay never said what it held"
    return {"handed": max(int(x[0]) for x in said), "waiting": max(int(x[1]) for x in said), "allowed": max(int(x[2]) for x in said), "held": max(int(x) for x in held)}


def test_a_slow_reader_is_held_to_what_it_marked():
    relay = Rivet(LOG_DEBUG="1").start()
    sid, (a, b) = space(relay, "sa", "sb")
    e.stopped_reader_flooded(relay, relay.url(), a, b, lambda: rivet_peaks(relay, sid))
    assert "let go of a device that would not read" not in relay.log(), "the front let go of a device the relay held"


def test_an_actor_holds_its_budget():
    budget = 256 << 10
    relay = Rivet(LOG_DEBUG="1", HAND_BUDGET=str(budget)).start()
    sid, (a,) = space(relay, "ba")
    e.readers_held_to_a_budget(relay, relay.url(), relay.front, a, ["bb", "bc", "bd", "be"], lambda: rivet_peaks(relay, sid), budget)


def test_an_actor_hands_long_frames_in_parts():
    relay = Rivet(LOG_DEBUG="1").start()
    sid, (a, b) = space(relay, "la", "lb")
    e.long_frames_pass(relay, relay.url(), a, b)
    assert "let go of a device that would not read" not in relay.log(), "the front let go of a device the relay held"


def test_an_actor_grows_what_it_hands_a_far_device():
    e.grows_far_off(lambda **env: Rivet(**env).start(), lambda r: r.url(), lambda r: r.front, "far")


def test_offline_and_back():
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
            relay.stop()
            stop.set()
            writer.join()
        cb.drain(0.2)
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
    kept = relay.rosters(sid)
    a.start()
    e.eventually("the relay keeps the roster that admits kc", lambda: relay.rosters(sid) > kept, timeout=30)
    a.stop()
    c.start()
    cc = c.client()
    cc.until(lambda: cc.scopes, 30)
    cc.watch(1, 1, "chat")
    cc.until(lambda: seen <= set(chat(cc)), 30)
    print(f"     {written} written, {len(seen)} passed on before the kills, all of them kept; the actor back on the relay "
          f"started again {', '.join(f'{t:.1f}' for t in took)} s after it started", flush=True)


def test_sleep_and_wake():
    relay = Rivet(SLEEP_MS="1000").start()
    sid, (a, b) = space(relay, "sa", "sb")
    ca = a.client()
    for i in range(200):
        ca.put(1, "chat", i, [b"x" * 100])
    cb = b.client()
    cb.watch(1, 1, "chat")
    cb.until(lambda: len(cb.list(1, "chat")) == 200, 30)
    c = newcomer(relay, a, sid, "sc")
    time.sleep(3)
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


def test_commits_shown_whole():
    relay = Rivet().start()
    sid, (a, b) = space(relay, "wa", "wb")
    e.shown_whole(a.client(), b.client())


def test_web_devices():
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
    s = socket.socket()
    s.settimeout(timeout)
    s.bind((source, 0))
    s.connect(("127.0.0.1", relay.front))
    return s


def until_closed(s):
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
    s = connection(relay, source)
    s.sendall(raw)
    return until_closed(s)


def status(answer):
    return answer.split(b"\r\n", 1)[0]


def test_front_takes_only_an_upgrade():
    relay = Rivet().start()
    began = len(relay.log())
    sid = os.urandom(32).hex()
    path = "/" + sid
    pipelined =b"GET /actors?namespace=default HTTP/1.1\r\nHost: x\r\n\r\n"
    cases = [
        (b"GET " + path.encode() + b" HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n\r\n" + pipelined, b"400"),
        (upgrade(path, end=pipelined), b"400"),
        (upgrade(path, end=b"\x81\x84"), b"400"),
        (upgrade(path, "Connection: keep-alive"), b"400"),
        (upgrade(path, "Upgrade: h2c"), b"400"),
        (upgrade(path, "Sec-WebSocket-Key: short"), b"400"),
        (upgrade(path, "Sec-WebSocket-Key: -"), b"400"),
        (upgrade(path, "Sec-WebSocket-Version: 8"), b"426"),
        (upgrade(path, "X-Smuggled: a\rGET /actors HTTP/1.1"), b"400"),
        (upgrade(path, "X-Nul: a\x00b"), b"400"),
        (upgrade(path).replace(b"\r\nUpgrade", b"\nUpgrade"), b"400"),
        (upgrade(path, " folded"), b"400"),
        (upgrade(path).replace(b"Upgrade: websocket", b"Host: y\r\nUpgrade: websocket"), b"400"),
        (upgrade(path, "Content-Length: 4", end=b"abcd"), b"400"),
        (upgrade(path, "Transfer-Encoding: chunked"), b"400"),
        (upgrade(path).replace(b"GET ", b"POST ", 1), b"405"),
        (upgrade(path).replace(b"HTTP/1.1", b"HTTP/1.0", 1), b"505"),
        (upgrade("http://127.0.0.1" + path), b"400"),
        (upgrade("/x" + path), b"404"),
        (upgrade(path + "/x"), b"404"),
        (upgrade(path + "?rvt-key=other"), b"404"),
        (upgrade(path.upper()), b"404"),
        (upgrade(path, "Upgrade: -", "Connection: -", "Sec-WebSocket-Key: -", "Sec-WebSocket-Version: -"), b"426"),
    ]
    for raw, code in cases:
        said = status(front_answer(relay, raw))
        assert said.startswith(b"HTTP/1.1 " + code + b" "), (raw, said)
    time.sleep(1)
    assert relay.actors() == {}, "nothing reached the engine"
    logged = relay.log()[began:]
    assert "[WARN" not in logged and "[ERROR" not in logged, logged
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
    relay = Rivet(FRONT_MOST="5", FRONT_PER_CLIENT="3").start()
    held = [connection(relay, "127.0.0.1") for _ in range(3)]

    def turned_away(source):
        s = connection(relay, source, timeout=3)
        try:
            return s.recv(1) == b""
        except socket.timeout:
            return False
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
    refused = answer(keys[5], "127.0.0.3")
    assert status(refused) == b"HTTP/1.1 503 Service Unavailable", refused
    assert b"\r\nRetry-After: 60\r\n" in refused
    assert status(answer(keys[1], "127.0.0.3")) == switched, "a space connected to already is no new one"
    log = relay.log()
    assert log.count("as many as it may (FRONT_SPACES_PER_MINUTE)") == 1, log
    assert log.count("as many as they may (FRONT_ALL_SPACES_PER_MINUTE)") == 1, log
    assert "spaces connected to within a minute, at most: 3 from one client, 24 from an IPv6 /48 (FRONT_SPACES_PER_MINUTE), 5 in all" in log, log


def waited_for_cores(pid):
    waited = {}
    try:
        for tid in os.listdir(f"/proc/{pid}/task"):
            with open(f"/proc/{pid}/task/{tid}/schedstat") as f:
                waited[tid] = int(f.read().split()[1]) / 1e9
    except (OSError, IndexError, ValueError):
        pass
    return waited


def most_waited_since(before, pid):
    return max((w - before.get(tid, 0.0) for tid, w in waited_for_cores(pid).items()), default=0.0)


def test_front_waits_for_a_head_only_so_long():
    relay = Rivet().start()
    quiet, slow = connection(relay), connection(relay)
    me = str(threading.get_native_id())
    relay_waited, i_waited = waited_for_cores(relay.p.pid), waited_for_cores(os.getpid()).get(me, 0.0)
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
        took = time.monotonic() - began
        waited = most_waited_since(relay_waited, relay.p.pid) + waited_for_cores(os.getpid()).get(me, 0.0) - i_waited
        ended[name] = took, waited
        assert got == b"", (name, got)
    for name, (took, waited) in ended.items():
        assert 4.5 <= took and took - waited < 7, f"{name} let go of after {took:.2f} s, of which a thread of the relay and this one waited {waited:.2f} s for a core"
    print(f"     let go of after {ended['quiet'][0]:.2f} s (saying nothing) and {ended['slow'][0]:.2f} s (a byte at a time)", flush=True)


def test_front_behind_a_proxy():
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

    def upgraded_through_proxy(client):
        s = through_proxy(client)
        s.sendall(upgrade("/" + os.urandom(32).hex()))
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = s.recv(4096)
            assert chunk, head
            head += chunk
        assert status(head) == b"HTTP/1.1 101 Switching Protocols", head
        return s

    held = [upgraded_through_proxy("203.0.113.1") for _ in range(2)]
    third = through_proxy("203.0.113.1")
    third.sendall(key)
    third.settimeout(5)
    assert until_closed(third) == b"", "a third from one client behind the proxy is turned away"
    others = [through_proxy(f"203.0.113.{i}") for i in range(2, 6)]
    for s in others:
        s.sendall(key)
        assert status(until_closed(s)) == b"HTTP/1.1 200 OK", "others behind it are not"
    upgraded_through_proxy("203.0.113.20").close()
    for h in held:
        h.close()


def test_front_held_to_descriptors():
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
        self.s.settimeout(HANG_S)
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
        self.s.settimeout(timeout)
        b0, b1 = self.take(2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack(">H", self.take(2))[0]
        elif n == 127:
            n = struct.unpack(">Q", self.take(8))[0]
        return b0 & 0x0F, self.take(n)


def heard(url, say=None):
    deadline = time.monotonic() + HANG_S
    while True:
        s = Socket(url)
        if say is not None:
            s.send(0x1, say)
        opcode, payload = s.receive(HANG_S)
        later = re.search(rb"retry_after_ms=(\d+)", payload) if opcode == 0x8 and payload[:2] == struct.pack(">H", 1013) else None
        lost = opcode == 0x8 and payload[:2] == struct.pack(">H", 1011) and payload[2:].startswith(b"depot.unavailable#")
        if not (later or lost) or time.monotonic() >= deadline:
            return s, opcode, payload
        s.s.close()
        time.sleep(int(later.group(1)) / 1000 if later else 0.25)


def pinged(url):
    s, opcode, payload = heard(url, b"ping")
    assert (opcode, payload) == (0x1, b"pong"), (opcode, payload)
    return s


def test_ping_text_and_strangers():
    relay = Rivet(HANDSHAKE_MS="1500").start()
    sid, (a,) = space(relay, "pa")
    front = relay.url() + "/" + sid
    s = Socket(front)
    s.send(0x1, b"ping")
    assert s.receive() == (0x1, b"pong")
    s.send(0x1, b"hello")
    opcode, payload = s.receive()
    assert opcode == 0x8, (opcode, payload)
    _, opcode, payload = heard(relay.gateway(sid, TOKEN).replace("?", "/" + "0" * 64 + "?", 1))
    assert opcode == 0x8 and struct.unpack(">H", payload[:2])[0] == 1008, payload
    stranger = Socket(front)
    began = time.monotonic()
    opcode, payload = stranger.receive(timeout=15)
    waited = time.monotonic() - began
    assert opcode == 0x8 and waited >= 1.4, (opcode, payload, waited)
    print(f"     a stranger let go of after {waited:.2f} s", flush=True)


def test_sleeps_after_letting_go_of_a_stranger():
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
    relay = Rivet().start()
    with urllib.request.urlopen(relay.url().replace("ws://", "http://") + "/", timeout=10) as r:
        assert r.read().decode().strip() == relay.key
    for path in ("/junk", "/" + "A" * 64, "/" + "0" * 63):
        said = status(front_answer(relay, upgrade(path)))
        assert said == b"HTTP/1.1 404 Not Found", (path, said)
    assert relay.actors() == {}, "nothing reached the engine"
    _, opcode, payload = heard(relay.gateway("junk", TOKEN).replace("?", "/junk?", 1))
    assert opcode == 0x8 and struct.unpack(">H", payload[:2])[0] == 1008, payload
    e.eventually("the actor for a key that is no space's is destroyed", lambda: relay.actors().get("junk", {}).get("destroy_ts") is not None)
    nobody = os.urandom(32).hex()
    pinged(relay.url() + "/" + nobody).s.close()
    e.eventually("the actor for a space nobody gave a roster of is destroyed", lambda: relay.actors().get(nobody, {}).get("destroy_ts") is not None)
    sid, (a,) = space(relay, "na")
    a.stop()
    time.sleep(2)
    assert relay.actors()[sid]["destroy_ts"] is None, "a space it holds a roster of, it keeps"


def test_actors_no_device_came_to():
    relay = Rivet(HANDSHAKE_MS="1500", SLEEP_MS="1000").start()
    gateway = "http" + relay.gateway("{}", TOKEN)[2:]
    plain = os.urandom(32).hex()
    try:
        urllib.request.urlopen(gateway.format(plain).replace("?", "/" + plain + "?", 1), timeout=10).read()
    except urllib.error.HTTPError:
        pass
    given_up = os.urandom(32).hex()
    host, port = relay.host.rsplit(":", 1)
    s = socket.create_connection((host, int(port)), timeout=10)
    target = relay.gateway(given_up, TOKEN).split(relay.host, 1)[1].replace("?", "/" + given_up + "?", 1)
    s.sendall(upgrade(target, host=relay.host))
    s.recv(4096)
    s.close()
    wrong = os.urandom(32).hex()
    _, opcode, payload = heard(relay.gateway(wrong, TOKEN).replace("?", "/" + "0" * 64 + "?", 1))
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
    time.sleep(3)
    assert relay.actors()[sid]["destroy_ts"] is None, "a space that keeps anything stays"
    assert "it keeps nothing" not in relay.log()[slept:], relay.log()[slept:]


def test_memory_is_shared_among_spaces():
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
    strangers = []
    for _ in range(8):
        strangers.append(pinged(relay.url() + "/" + os.urandom(32).hex()))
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
    @functools.wraps(test)
    def run():
        passed = False
        try:
            test()
            passed = True
        finally:
            made, Rivet.made = Rivet.made, []
            failed = []
            for relay in made:
                try:
                    relay.remove()
                except Exception as x:
                    failed.append(x)
                    print(f"     removing {relay.pool}: {type(x).__name__} {x}", flush=True)
            if failed and passed:
                raise failed[0]

    return run


def ended(signum, frame):
    raise SystemExit(128 + signum)


def main():
    global ENDPOINT
    if not os.path.exists(RELAY):
        print(f"skip relay/rivet: no relay built at {RELAY} (opm build src -out:build/zsp-relay-rivet, in relay/rivet)")
        return os.rmdir(e.TMP)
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
            os.environ["RIVET_ENDPOINT"] = ENDPOINT
            engine_ready()
        except RuntimeError as failed:
            print(f"FAIL relay/rivet: {failed}")
            if engine:
                subprocess.run(["docker", "rm", "-f", engine], capture_output=True)
            os.rmdir(e.TMP)
            sys.exit(1)
    if not engine:
        for sig in (signal.SIGTERM, signal.SIGINT):
            signal.signal(sig, ended)
    tests = None
    try:
        if engine:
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
