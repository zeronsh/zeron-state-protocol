package zsp_rivet

import "base:runtime"
import "core:encoding/base64"
import "core:log"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "libs:odinlibs/async"
import "libs:odinlibs/nbio"

/*
The front: a relay address with no credential in it. Rivet's gateway lets nobody in without a token, and a self-hosted
engine (rivetdev/engine 3.1.2) has none that is good only for connecting and lasts: its admin token can list every
space's actor and destroy it, and the JWTs it mints, which can be held to the gateway alone, last a day at most. A
space's relay address is in its roster, which every member of the space holds, and keeps.

So the relay takes devices' connections itself, at `ws://<front>/<space>` as zspd's relay does, and passes each to the
gateway with the token it serves the engine with, which never leaves it. What reaches the engine is the front's own
request and nothing of the device's but the WebSocket's: the front reads the device's request whole and judges it
strictly (a WebSocket upgrade as RFC 6455 has it, for exactly `/<space>`, nothing after it, no byte a header may not
hold), makes a request of its own naming the space's actor in the relay's namespace and pool, and reads the engine's
answer: only once the engine has switched to the WebSocket does it pass what either end says to the other. Interim
answers before it are let go of; any other final answer is passed back if it can be whole (a 502 of the front's own if
not), and the connection ends, so that nothing a device sends is ever read by the engine as a request of its own. It
answers `GET /` with the relay's key, as the relay on Durable Objects does, and anything that names no space with 404,
so that a key that is no space's never reaches the engine.

Every connection costs two descriptors and an actor's attention, and a valid key is anyone's to make up, so the front is
where connections are bounded: so many at once in all (FRONT_MOST) and from one address (FRONT_PER_CLIENT), so many
spaces connected to from one address within a minute (FRONT_SPACES_PER_MINUTE), and a request said within FRONT_HEAD_MS.
Told to stop, it takes no more, and those it has go on until the program ends.

The engine is reached as RIVET_ENDPOINT says, its name looked up at each connection (an IPv4 address if it has one, else
an IPv6 one), over plain HTTP: the front belongs where the relay's own connection to the engine is, beside it. Devices
reach the front over plain WebSockets, as they do zspd's relay; what they say is sealed to the relay's key whatever
carries it. Put TLS before it for browsers on https pages, as for zspd's.
*/

Front :: struct {
	listen:     net.Endpoint,
	engine:     string, // RIVET_ENDPOINT: http://host:port, perhaps with a path
	token:      string,
	namespace:  string,
	pool:       string,
	key:        [32]byte, // the relay's, which GET / answers
	most:       int, // connections at once, in all: 0 for FRONT_MOST
	per_client: int, // and from one address: 0 for FRONT_PER_CLIENT
	spaces_per_minute: int, // distinct spaces one client may connect to within a minute: 0 for FRONT_SPACES_PER_MINUTE, below 0 for any number
	all_spaces_per_minute: int, // and all of them: 0 for FRONT_ALL_SPACES_PER_MINUTE, below 0 for any number
	files:      int, // descriptors the process may have open (RLIMIT_NOFILE), which hold `most` lower: 0 for unknown
	trusted:    []Trusted, // proxies whose connections begin with the PROXY protocol's header, saying whose they are (FRONT_TRUSTED)
	stop:       Maybe(net.TCP_Socket), // readable once the program is told to stop: the front then takes no more, and says a byte on it once its listener is closed
	// front_listen's:
	listener:   net.TCP_Socket,
	upstream:   Upstream,
	counts:     ^Front_Counts,
	spaces:     ^Space_Rate, // nil if no number of spaces is held
}

// Most a request's head may be, from a device, or an answer's, from the engine.
FRONT_HEAD_MOST :: 16 << 10
// How long a device has to say its request: a WebSocket client says it at once.
FRONT_HEAD_MS :: 5_000
// How long the engine has to answer one, which may be starting the space's actor meanwhile.
FRONT_ENGINE_MS :: 30_000
// Connections at once, in all and from one client (an IPv4 address, or an IPv6 /64).
FRONT_MOST :: 4096
FRONT_PER_CLIENT :: 128
// Distinct spaces one client may connect to within a minute, and all of them (see front_spaces.odin). A device connects
// to each of its spaces, as many as FRONT_PER_CLIENT at once, and again to the same ones, which count once.
FRONT_SPACES_PER_MINUTE :: 256
FRONT_ALL_SPACES_PER_MINUTE :: 60_000
// An IPv6 /48, a site's, which holds 65,536 /64s, may have as many times a client's connections and spaces.
FRONT_NETWORK_TIMES :: 8
// Descriptors kept for everything but the connections the front passes on, each of which takes two: the engine's
// connection, rivet's HTTP requests, the listener, the event loops', and what the system and libcurl open. Connections
// at once are held to (descriptors - this) / 2, so that devices holding the front full never starve the relay of its
// engine.
FRONT_FILES_KEPT :: 256
// An answer of the engine's other than a 101 is passed back if its body is no longer than this; a 502 of the front's
// own takes its place if it is.
FRONT_ANSWER_MOST :: 64 << 10

@(private)
Front_Counts :: struct {
	mutex:     sync.Mutex,
	total:     int,
	by_client: map[Client_Address]int,
	by_network: map[Client_Address]int, // IPv6 /48s'
}

// A client's address, as an IPv6 one (IPv4's mapped).
@(private)
Client_Address :: [16]byte

// Addresses a proxy connects from: one of `bits` leading bits of `address`'s, as an IPv6 one (IPv4's mapped, its bits
// counted from the 96 before it), of the one family: an IPv4 block holds no IPv6 address, nor an IPv6 one an IPv4.
Trusted :: struct {
	address: [16]byte,
	bits:    int,
	v4:      bool,
}

// FRONT_TRUSTED: addresses or CIDR blocks, comma separated (10.0.0.0/8,127.0.0.1,fd00::/8). False if any is not one, as
// written strictly: four decimal parts of an IPv4 address, with no zero leading one; an IPv6 address in hex and colons;
// a block's length decimal, with no sign or zero leading it; nothing else, no port, no brackets. An IPv4 address written
// as IPv6 (::ffff:10.0.0.0/104) is one, and its block no shorter than the 96 bits before it.
parse_trusted :: proc(text: string, allocator := context.allocator) -> (trusted: []Trusted, ok: bool) {
	list := make([dynamic]Trusted, allocator)
	rest := text
	for part in strings.split_iterator(&rest, ",") {
		item := strings.trim_space(part)
		if item == "" {
			continue
		}
		t, parsed := parse_block(item)
		if !parsed {
			delete(list)
			return nil, false
		}
		append(&list, t)
	}
	return list[:], true
}

@(private)
parse_block :: proc(item: string) -> (t: Trusted, ok: bool) {
	at, bits_text := item, ""
	has_bits := false
	if i := strings.index_byte(item, '/'); i >= 0 {
		at, bits_text, has_bits = item[:i], item[i + 1:], true
	}
	if v4, is_v4 := parse_ip4_strict(at); is_v4 {
		t = {address = client_address(v4), bits = 128, v4 = true}
		if has_bits {
			bits := decimal(bits_text, 32) or_return
			t.bits = bits + 96
		}
		return t, true
	}
	v6 := parse_ip6_strict(at) or_return
	t = {address = client_address(v6), bits = 128}
	if has_bits {
		t.bits = decimal(bits_text, 128) or_return
	}
	if is_mapped(t.address) {
		if t.bits < 96 {
			return {}, false // reaching past IPv4 into IPv6
		}
		t.v4 = true
	}
	return t, true
}

// An IPv4 address as written strictly: four decimal parts, each to 255, with no zero leading one.
@(private)
parse_ip4_strict :: proc(text: string) -> (a: net.IP4_Address, ok: bool) {
	parts := 0
	rest := text
	for part in strings.split_iterator(&rest, ".") {
		if parts == 4 {
			return {}, false
		}
		n := decimal(part, 255) or_return
		a[parts] = u8(n)
		parts += 1
	}
	return a, parts == 4
}

// An IPv6 address as written strictly: hex digits and colons, and perhaps an IPv4 address (strictly) at its end;
// nothing else, no zone, brackets or port.
@(private)
parse_ip6_strict :: proc(text: string) -> (a: net.IP6_Address, ok: bool) {
	if len(text) < 2 || len(text) > 45 {
		return
	}
	for c in transmute([]byte)text {
		switch c {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F', ':', '.':
		case:
			return
		}
	}
	if strings.index_byte(text, '.') >= 0 {
		last := strings.last_index_byte(text, ':')
		if last < 0 {
			return
		}
		_ = parse_ip4_strict(text[last + 1:]) or_return
	}
	return net.parse_ip6_address(text)
}

// A decimal number to `most`, with no sign, and no zero leading it but 0's own.
@(private)
decimal :: proc(text: string, most: int) -> (n: int, ok: bool) {
	if len(text) == 0 || len(text) > 1 && text[0] == '0' {
		return
	}
	for c in transmute([]byte)text {
		if c < '0' || c > '9' {
			return 0, false
		}
		n = n * 10 + int(c - '0')
		if n > most {
			return 0, false
		}
	}
	return n, true
}

@(private)
is_trusted :: proc(f: Front, a: Client_Address) -> bool {
	a := a
	v4 := is_mapped(a)
	for t in f.trusted {
		t := t
		if t.v4 != v4 {
			continue
		}
		whole, part := t.bits / 8, t.bits % 8
		if slice_equal(a[:whole], t.address[:whole]) && (part == 0 || (a[whole] ~ t.address[whole]) >> uint(8 - part) == 0) {
			return true
		}
	}
	return false
}

@(private)
slice_equal :: proc(a, b: []byte) -> bool {
	if len(a) != len(b) {
		return false
	}
	for x, i in a {
		if x != b[i] {
			return false
		}
	}
	return true
}

// What FRONT_PER_CLIENT counts connections by: an IPv4 address, or an IPv6 one's /64, which one machine is given whole
// and may take any address of.
@(private)
client_group :: proc(a: Client_Address) -> Client_Address {
	a := a
	if !is_mapped(a) {
		for &x in a[8:] {
			x = 0
		}
	}
	return a
}

// Listens where the front is to, having understood the engine's endpoint: on an async task. False, and said, if it
// cannot.
front_listen :: proc(f: ^Front) -> bool {
	upstream, ok := front_engine(f.engine)
	if !ok {
		log.errorf("zsp-relay front: the engine's endpoint %q is not http://host[:port]: the front reaches it over plain HTTP", f.engine)
		return false
	}
	listener, err := async.listen_tcp(f.listen)
	if err != nil {
		log.errorf("zsp-relay front: cannot listen on %s: %v", net.endpoint_to_string(f.listen, context.temp_allocator), err)
		return false
	}
	f.listener, f.upstream = listener, upstream
	f.counts = new(Front_Counts, runtime.heap_allocator())
	f.counts.by_client = make(map[Client_Address]int, runtime.heap_allocator())
	f.counts.by_network = make(map[Client_Address]int, runtime.heap_allocator())
	if f.most <= 0 {
		f.most = FRONT_MOST
	}
	if f.per_client <= 0 {
		f.per_client = FRONT_PER_CLIENT
	}
	if f.spaces_per_minute == 0 {
		f.spaces_per_minute = FRONT_SPACES_PER_MINUTE
	}
	if f.all_spaces_per_minute == 0 {
		f.all_spaces_per_minute = FRONT_ALL_SPACES_PER_MINUTE
	}
	if f.spaces_per_minute > 0 || f.all_spaces_per_minute > 0 {
		per_client := max(f.spaces_per_minute, 0)
		f.spaces = space_rate_make({client = per_client, network = per_client * FRONT_NETWORK_TIMES, all = max(f.all_spaces_per_minute, 0)})
	}
	asked := f.most
	if f.files > 0 {
		f.most = min(f.most, max((f.files - FRONT_FILES_KEPT) / 2, 1))
	}
	if f.most < asked {
		log.warnf("zsp-relay front: at most %d connections at once, not %d (FRONT_MOST): %d descriptors may be open (RLIMIT_NOFILE), %d of them kept for the engine and the rest, and two for each connection", f.most, asked, f.files, FRONT_FILES_KEPT)
	} else {
		log.infof("zsp-relay front: at most %d connections at once, %d from one client, %d from an IPv6 /48 (FRONT_MOST, FRONT_PER_CLIENT); %d descriptors may be open", f.most, f.per_client, f.per_client * FRONT_NETWORK_TIMES, f.files)
	}
	log.infof("zsp-relay front: spaces connected to within a minute, at most: %s from one client, %s from an IPv6 /48 (FRONT_SPACES_PER_MINUTE), %s in all (FRONT_ALL_SPACES_PER_MINUTE)",
		how_many(f.spaces_per_minute), how_many(f.spaces_per_minute * FRONT_NETWORK_TIMES), how_many(f.all_spaces_per_minute))
	return true
}

// Serves devices until cancelled, on what front_listen made: on an async task. Told to stop (Front.stop), it takes no
// more, and serves those it has until cancelled.
front_serve :: proc(f: Front) {
	accepted, err := async.chan_make(Accepted, 1, runtime.heap_allocator())
	if err != nil {
		log.errorf("zsp-relay front: cannot start: %v", err)
		async.close(f.listener)
		return
	}
	acceptor := async.go(front_accept, f, accepted)
	watcher: Maybe(async.Task(bool))
	if stop, has := f.stop.?; has {
		watcher = async.go(front_watch_stop, stop, acceptor)
	}
	defer {
		// To its end, cancelled or not: the acceptor stopped, so the listener is closed; a connection accepted that no
		// task took closed, and let go of; and, told to stop, the program told that the listener is closed.
		async.shield()
		async.cancel(acceptor)
		async.await(acceptor)
		for {
			a, left := async.chan_try_recv(accepted)
			if !left {
				break
			}
			async.close(a.client)
			front_release(f.counts, a.from, by_client = !a.proxied)
		}
		async.chan_destroy(accepted)
		if w, has := watcher.?; has {
			async.cancel(w)
			if told, _ := async.await(w); told {
				done := [1]byte{1}
				send_all(f.stop.?, done[:])
			}
		}
	}
	// Each connection a task of this one's, not the acceptor's: it goes on once the acceptor has stopped.
	for {
		a, recv_err := async.chan_recv(accepted)
		if recv_err != nil {
			return
		}
		async.go(front_pass, a.client, a.from, a.proxied, f)
	}
}

@(private)
Accepted :: struct {
	client:  net.TCP_Socket,
	from:    Client_Address,
	proxied: bool, // from a trusted proxy, and counted in all only so far
}

// Whether the program told the front to stop, which then stops the acceptor: front_serve, once it has, says so.
@(private)
front_watch_stop :: proc(stop: net.TCP_Socket, acceptor: async.Task(async.Nothing)) -> bool {
	if async.poll(stop, .Receive) != .Ready {
		return false
	}
	log.info("zsp-relay front: told to stop: taking no more connections")
	async.cancel(acceptor)
	return true
}

// Takes connections, as many as the bounds let in, until cancelled; then closes the listener.
@(private)
front_accept :: proc(f: Front, accepted: async.Chan(Accepted)) {
	defer {
		async.close(f.listener)
		async.chan_close(accepted)
	}
	pause := 0
	turned_away := false
	for {
		client, source, err := async.accept_tcp(f.listener)
		#partial switch err {
		case nil:
			pause = 0
			raw := client_address(source.address)
			// A trusted proxy's connection is counted by whose it says it is, once its PROXY header is read.
			proxied := is_trusted(f, raw)
			from := client_group(raw)
			if !front_admit(f, from, by_client = !proxied) {
				if !turned_away {
					log.warnf("zsp-relay front: turning connections away: %d at once in all, or %d from one address, at most (FRONT_MOST, FRONT_PER_CLIENT)", f.most, f.per_client)
					turned_away = true
				}
				async.close(client)
				continue
			}
			turned_away = false
			// What either end says goes on at once: a device's message is one small send, and waiting to fill a
			// segment would hold it until the other end's delayed acknowledgement, some 40 ms.
			nbio.set_socket_option(client, .TCP_Nodelay, true)
			if async.chan_send(accepted, Accepted{client, from, proxied}) != nil {
				front_release(f.counts, from, by_client = !proxied)
				async.close(client)
				return
			}
		case .Aborted:
			// A connection its client gave up on while it waited: the next, at once.
		case:
			// Cancelled (as told to stop), or interrupted at a deadline: the end. Interrupted otherwise (EINTR), or out of
			// descriptors (EMFILE), say: the connection waits in the backlog meanwhile. Tried again after a pause that
			// doubles, to a second, said as it begins and as it reaches a second.
			if async.cancelled() {
				return
			}
			before := pause
			pause = clamp(pause * 2, 10, 1000)
			if pause != before && (pause == 10 || pause == 1000) {
				log.warnf("zsp-relay front: accept failed: %v; trying again in %d ms", err, pause)
			}
			if async.sleep(time.Duration(pause) * time.Millisecond) != nil {
				return
			}
		}
	}
}

@(private)
client_address :: proc(address: net.Address) -> (a: Client_Address) {
	switch v in address {
	case net.IP4_Address:
		a[10], a[11] = 0xff, 0xff
		a[12], a[13], a[14], a[15] = v[0], v[1], v[2], v[3]
	case net.IP6_Address:
		a = transmute(Client_Address)v
	}
	return
}

// Counts a connection in all, and by its client (and an IPv6 one's /48) unless not (yet) known: false, counting nothing,
// if any is full.
@(private)
front_admit :: proc(f: Front, from: Client_Address, by_client := true) -> bool {
	c := f.counts
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.total >= f.most || by_client && !client_has_room(f, from) {
		return false
	}
	c.total += 1
	if by_client {
		client_count(c, from, 1)
	}
	return true
}

// Counts one counted in all by its client, now known: false if that client's are full.
@(private)
front_admit_client :: proc(f: Front, from: Client_Address) -> bool {
	c := f.counts
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if !client_has_room(f, from) {
		return false
	}
	client_count(c, from, 1)
	return true
}

@(private)
front_release :: proc(c: ^Front_Counts, from: Client_Address, by_client := true) {
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	c.total -= 1
	if by_client {
		client_count(c, from, -1)
	}
}

// Under the counts' lock.
@(private)
client_has_room :: proc(f: Front, from: Client_Address) -> bool {
	c := f.counts
	if c.by_client[from] >= f.per_client {
		return false
	}
	return is_mapped(from) || c.by_network[network_group(from)] < f.per_client * FRONT_NETWORK_TIMES
}

// Under the counts' lock.
@(private)
client_count :: proc(c: ^Front_Counts, from: Client_Address, by: int) {
	count_by :: proc(m: ^map[Client_Address]int, key: Client_Address, by: int) {
		if n := m[key] + by; n > 0 {
			m[key] = n
		} else {
			delete_key(m, key)
		}
	}
	count_by(&c.by_client, from, by)
	if !is_mapped(from) {
		count_by(&c.by_network, network_group(from), by)
	}
}

// The PROXY protocol's header (haproxy.org/download/2.9/doc/proxy-protocol.txt), version 1 or 2, at the start of what a
// trusted proxy's connection says: how long it is, and the client it names (none for the proxy's own, as a health
// check's); .More while it may yet be one. Only TCP is taken. Version 1's line is held to the spec's form, each address
// strictly of its family and each port decimal; version 2's header may be as long as the spec allows (16 + 65,535
// bytes), and is taken once its addresses have come: how long it is may then be more than `have`, the rest TLVs, which
// say nothing taken here.
Proxy_Read :: enum {
	Done,
	More,
	Bad,
}

PROXY_V2_SIGNATURE :: "\r\n\r\n\x00\r\nQUIT\n"

proxy_header :: proc(have: []byte) -> (n: int, client: Maybe(Client_Address), result: Proxy_Read) {
	v1 := "PROXY "
	if len(have) == 0 {
		return 0, nil, .More
	}
	if have[0] == 'P' {
		if !strings.has_prefix(string(have), v1[:min(len(v1), len(have))]) {
			return 0, nil, .Bad
		}
		end := strings.index(string(have[:min(len(have), 107)]), "\r\n")
		if end < 0 {
			return 0, nil, .More if len(have) < 107 else .Bad
		}
		fields := strings.split(string(have[len(v1):end]), " ", context.temp_allocator)
		if len(fields) >= 1 && fields[0] == "UNKNOWN" {
			return end + 2, nil, .Done // the proxy's own, as a health check's
		}
		if len(fields) != 5 || fields[0] != "TCP4" && fields[0] != "TCP6" {
			return 0, nil, .Bad
		}
		source: Client_Address
		for i in 1 ..= 2 {
			address: net.Address
			if fields[0] == "TCP4" {
				if a, ok := parse_ip4_strict(fields[i]); ok {
					address = a
				}
			} else if a, ok := parse_ip6_strict(fields[i]); ok {
				address = a
			}
			if address == nil {
				return 0, nil, .Bad
			}
			if i == 1 {
				source = client_address(address)
			}
		}
		for i in 3 ..= 4 {
			if _, ok := decimal(fields[i], 65535); !ok {
				return 0, nil, .Bad
			}
		}
		return end + 2, source, .Done
	}
	signature := PROXY_V2_SIGNATURE
	if !strings.has_prefix(string(have), signature[:min(len(signature), len(have))]) {
		return 0, nil, .Bad
	}
	if len(have) < 16 {
		return 0, nil, .More
	}
	version, command, family := have[12] >> 4, have[12] & 0xf, have[13]
	length := int(have[14]) << 8 | int(have[15])
	if version != 2 || command > 1 {
		return 0, nil, .Bad
	}
	// What must have come of the addresses: none for LOCAL (the proxy's own, whatever the family says), UNSPEC, or
	// UNIX sockets (the proxy's own, as the spec has a receiver take them).
	need := 0
	if command == 1 {
		switch family {
		case 0x11: // TCP over IPv4
			need = 12
		case 0x21: // TCP over IPv6
			need = 36
		case 0x00, 0x31, 0x32:
		case:
			return 0, nil, .Bad // UDP, or no family
		}
	}
	if length < need {
		return 0, nil, .Bad
	}
	if len(have) < 16 + need {
		return 0, nil, .More
	}
	body := have[16:16 + need]
	switch need {
	case 12:
		return 16 + length, client_address(net.IP4_Address{body[0], body[1], body[2], body[3]}), .Done
	case 36:
		v6: [16]byte
		copy(v6[:], body[:16])
		return 16 + length, client_address(transmute(net.IP6_Address)v6), .Done
	}
	return 16 + length, nil, .Done
}

// Reads what a trusted proxy says first, and counts the connection by the client it names: what came after the header
// moved to the start of buf, and how much there is; false if the header is not one, or that client's connections are
// full.
@(private)
read_proxy :: proc(f: Front, client: net.TCP_Socket, buf: []byte, proxy: Client_Address) -> (n: int, from: Client_Address, ok: bool) {
	async.timeout(FRONT_HEAD_MS * time.Millisecond)
	for {
		used, named, result := proxy_header(buf[:n])
		switch result {
		case .Done:
			from = client_group(named.? or_else proxy)
			if used <= n {
				copy(buf, buf[used:n])
				n -= used
			} else {
				// The rest of the header, TLVs, read and let go of.
				for left := used - n; left > 0; {
					got, err := async.recv_tcp(client, buf[:min(left, len(buf))])
					if err != nil || got == 0 {
						return 0, from, false
					}
					left -= got
				}
				n = 0
			}
			return n, from, front_admit_client(f, from)
		case .Bad:
			return
		case .More:
		}
		if n == len(buf) {
			return
		}
		got, err := async.recv_tcp(client, buf[n:])
		if err != nil || got == 0 {
			return
		}
		n += got
	}
}

@(private)
Upstream :: struct {
	host: string, // host[:port], as the Host header says it
	name: string, // the host: a name, looked up as connections want it, or an address
	port: int,
	base: string, // the endpoint's path, if any, without a trailing slash
	names: ^Names, // what the name was found to be, kept a while: nil for an address
}

// A name's addresses, looked up as connections want them and kept FRONT_NAME_MS: IPv4's, and IPv6's only once an IPv4
// address fails, or there is none. One connection looks a name up again once that has passed, the rest meanwhile
// using what was found before; a lookup that fails keeps what was.
@(private)
Names :: struct {
	mutex:    sync.Mutex,
	families: [2]Name_Lookup, // IPv4's, IPv6's
	lookup:   proc(name: string, six: bool) -> (net.Address, net.Network_Error), // nil for net's: a test's own
}

@(private)
Name_Lookup :: struct {
	address:    net.Address, // nil for none
	err:        net.Network_Error,
	at:         time.Tick,
	known:      bool,
	refreshing: bool,
}

// How long what a lookup found is kept.
FRONT_NAME_MS :: 5_000
// How long connecting to one address of the engine's may take before the next is tried.
FRONT_DIAL_MS :: 10_000

@(private)
front_engine :: proc(endpoint: string) -> (u: Upstream, ok: bool) {
	rest := strings.trim_prefix(endpoint, "http://")
	if rest == endpoint {
		return
	}
	host := rest
	if i := strings.index_byte(rest, '/'); i >= 0 {
		host, u.base = rest[:i], strings.trim_right(rest[i:], "/")
	}
	if host == "" {
		return
	}
	u.host = host
	name, port, split := net.split_port(host)
	if !split {
		return
	}
	u.name = strings.trim_suffix(strings.trim_prefix(name, "["), "]")
	u.port = port if port != 0 else 80
	if net.parse_address(u.name) == nil {
		u.names = new(Names, runtime.heap_allocator())
	}
	return u, true
}

// Connects to the engine: at its IPv4 address, and should that fail or there be none, its IPv6 one. Its name's are
// looked up as Names says, so that an address that changes is followed.
@(private)
front_dial :: proc(u: Upstream) -> (engine: net.TCP_Socket, err: net.Network_Error) {
	if address := net.parse_address(u.name); address != nil {
		return dial_within(net.Endpoint{address, u.port}, FRONT_DIAL_MS * time.Millisecond)
	}
	unkept: Names
	names := u.names if u.names != nil else &unkept
	err = net.Dial_Error.Refused
	for six in ([]bool{false, true}) {
		address, lookup_err := name_address(names, u.name, six)
		if lookup_err != nil || address == nil {
			if lookup_err != nil {
				err = lookup_err
			}
			continue
		}
		socket, dial_err := dial_within(net.Endpoint{address, u.port}, FRONT_DIAL_MS * time.Millisecond)
		if dial_err == nil {
			return socket, nil
		}
		err = dial_err
		if async.cancelled() {
			return
		}
	}
	return
}

@(private)
dial_within :: proc(endpoint: net.Endpoint, within: time.Duration) -> (net.TCP_Socket, net.Network_Error) {
	async.timeout(within)
	return async.dial_tcp(endpoint)
}

// A name's address of a family, as Names keeps it.
@(private)
name_address :: proc(names: ^Names, name: string, six: bool) -> (address: net.Address, err: net.Network_Error) {
	sync.mutex_lock(&names.mutex)
	kept := &names.families[1 if six else 0]
	if kept.known && (kept.refreshing || time.tick_diff(kept.at, time.tick_now()) < FRONT_NAME_MS * time.Millisecond) {
		address, err = kept.address, kept.err
		sync.mutex_unlock(&names.mutex)
		return
	}
	kept.refreshing = true
	sync.mutex_unlock(&names.mutex)

	Asked :: struct {
		name:   string,
		six:    bool,
		lookup: proc(name: string, six: bool) -> (net.Address, net.Network_Error),
	}
	found, lookup_err, wait_err := async.blocking(proc(a: Asked) -> (net.Address, net.Network_Error) {
		if a.lookup != nil {
			return a.lookup(a.name, a.six)
		}
		if a.six {
			ep, err := net.resolve_ip6(a.name)
			return ep.address, err
		}
		ep, err := net.resolve_ip4(a.name)
		return ep.address, err
	}, Asked{name, six, names.lookup})

	sync.mutex_lock(&names.mutex)
	defer sync.mutex_unlock(&names.mutex)
	kept.refreshing = false
	switch {
	case wait_err != nil:
		// Not waited for to its end (cancelled, say): looked up again by the next that wants it.
		if !kept.known {
			return nil, net.Dial_Error.Timeout
		}
	case lookup_err != nil && kept.known && kept.address != nil:
		kept.at = time.tick_now() // what was found before, kept: a lookup failing is no address gone
	case:
		kept^ = {address = found, err = lookup_err, at = time.tick_now(), known = true}
	}
	return kept.address, kept.err
}

// What the front makes of a device's request.
Front_Request :: struct {
	path:    string, // the target as asked, a query and all: the front takes only `/` and `/<space id>`
	upgrade: bool, // a WebSocket upgrade, as RFC 6455 has it
	pass:    string, // the headers passed on to the engine, each line ended
}

// Judges a request's head, which ends with its empty line: what it asks, or the status it is refused with. Strict, as
// whatever passes the front reaches the engine: one request line, GET of an origin-form target over HTTP/1.1; header
// lines of a token, a colon, and a value with no byte a field may not hold (no CR or LF of its own, no other control
// but HTAB); none folded, none of those that say a body follows, none of those that matter twice. An upgrade is one
// with `Upgrade: websocket`, `Connection` naming upgrade, a key of 16 bytes and version 13; one that says Upgrade and
// falls short of any is refused.
front_parse :: proc(head: string, allocator := context.temp_allocator) -> (r: Front_Request, refusal: string) {
	BAD :: "400 Bad Request"
	if !strings.has_suffix(head, "\r\n\r\n") {
		return r, BAD
	}
	for i in 0 ..< len(head) {
		c := head[i]
		if c == 0x7f || c < 0x20 && c != '\t' && c != '\r' && c != '\n' {
			return r, BAD
		}
	}
	pass := strings.builder_make(allocator)
	lines := head[:len(head) - 4]
	first := true
	upgrade_said, connection_upgrade, host_said: bool
	key, version: Maybe(string)
	upgrade_value: string
	count := 0
	for line in strings.split_iterator(&lines, "\r\n") {
		if strings.index_byte(line, '\r') >= 0 || strings.index_byte(line, '\n') >= 0 {
			return r, BAD // a CR or LF on its own
		}
		if first {
			first = false
			method, _, rest := strings.partition(line, " ")
			target, _, protocol := strings.partition(rest, " ")
			if method == "" || target == "" || strings.index_byte(protocol, ' ') >= 0 {
				return r, BAD
			}
			if method != "GET" {
				return r, "405 Method Not Allowed"
			}
			if protocol != "HTTP/1.1" {
				return r, "505 HTTP Version Not Supported"
			}
			if !strings.has_prefix(target, "/") || strings.index_any(target, "#\t") >= 0 {
				return r, BAD
			}
			r.path = target
			continue
		}
		count += 1
		if count > 64 {
			return r, "431 Request Header Fields Too Large"
		}
		colon := strings.index_byte(line, ':')
		if colon <= 0 {
			return r, BAD // folded, or no name
		}
		name := line[:colon]
		for i in 0 ..< len(name) {
			if !is_token_char(name[i]) {
				return r, BAD
			}
		}
		value := strings.trim(line[colon + 1:], " \t")
		switch strings.to_lower(name, context.temp_allocator) {
		case "host":
			if host_said {
				return r, BAD
			}
			host_said = true
		case "content-length", "transfer-encoding":
			return r, BAD // a body, which nothing here reads
		case "upgrade":
			if upgrade_said {
				return r, BAD
			}
			upgrade_said, upgrade_value = true, value
		case "connection":
			for token in strings.split_iterator(&value, ",") {
				if strings.equal_fold(strings.trim(token, " \t"), "upgrade") {
					connection_upgrade = true
				}
			}
		case "sec-websocket-key":
			if _, said := key.?; said {
				return r, BAD
			}
			key = value
		case "sec-websocket-version":
			if _, said := version.?; said {
				return r, BAD
			}
			version = value
		case "sec-websocket-protocol":
			// What a device asks of the relay, and never a token of its own: the front's is the only one that counts.
			if !strings.contains(value, "rivet_token.") {
				pass_line(&pass, name, value)
			}
		case "sec-websocket-extensions", "origin", "user-agent":
			pass_line(&pass, name, value)
		}
	}
	if !host_said {
		return r, BAD
	}
	if !upgrade_said {
		return r, ""
	}
	key_text, has_key := key.?
	version_text := version.? or_else ""
	decoded, decode_err := base64.decode(key_text, allocator = context.temp_allocator)
	switch {
	case !strings.equal_fold(upgrade_value, "websocket"), !connection_upgrade:
		return r, BAD
	case !has_key || decode_err != nil || len(decoded) != 16:
		return r, BAD
	case version_text != "13":
		return r, "426 Upgrade Required"
	}
	pass_line(&pass, "Upgrade", "websocket")
	pass_line(&pass, "Connection", "Upgrade")
	pass_line(&pass, "Sec-WebSocket-Key", key_text)
	pass_line(&pass, "Sec-WebSocket-Version", "13")
	r.upgrade, r.pass = true, strings.to_string(pass)
	return r, ""
}

@(private)
pass_line :: proc(b: ^strings.Builder, name, value: string) {
	strings.write_string(b, name)
	strings.write_string(b, ": ")
	strings.write_string(b, value)
	strings.write_string(b, "\r\n")
}

@(private)
is_token_char :: proc(c: byte) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		return true
	}
	return false
}

// Reads a head, up to its empty line, within `within`: how much was read, and where the head ends (-1 for one larger
// than the buffer). False if the connection ended first, or the time passed.
@(private)
read_head :: proc(socket: net.TCP_Socket, buf: []byte, within: time.Duration, have := 0) -> (n, end: int, ok: bool) {
	if within <= 0 {
		return
	}
	async.timeout(within)
	n = have
	if i := strings.index(string(buf[:n]), "\r\n\r\n"); i >= 0 {
		return n, i + 4, true
	}
	for {
		if n == len(buf) {
			return n, -1, true
		}
		got, err := async.recv_tcp(socket, buf[n:])
		if err != nil || got == 0 {
			return
		}
		from := max(n - 3, 0) // only what is new, and the end of what came before it
		n += got
		if i := strings.index(string(buf[from:n]), "\r\n\r\n"); i >= 0 {
			return n, from + i + 4, true
		}
	}
}

@(private)
front_pass :: proc(client: net.TCP_Socket, from: Client_Address, proxied: bool, f: Front) {
	from := from
	by_client := !proxied
	defer {
		async.close(client)
		front_release(f.counts, from, by_client)
	}
	buf: [FRONT_HEAD_MOST]byte
	have := 0
	began := time.tick_now()
	if proxied {
		proxy := from
		have, from, by_client = read_proxy(f, client, buf[:], proxy)
		if !by_client {
			from = proxy
			return
		}
	}
	within := FRONT_HEAD_MS * time.Millisecond - time.tick_since(began) // the PROXY header's time and the request's, together
	n, end, got := read_head(client, buf[:], within, have)
	if !got {
		return
	}
	if end < 0 {
		front_answer(client, "431 Request Header Fields Too Large", "")
		return
	}
	r, refusal := front_parse(string(buf[:end]))
	switch {
	case refusal != "":
		front_answer(client, refusal, "")
		return
	case n > end:
		// Something after the request, before it is answered: a WebSocket client says nothing until it is, and what
		// came would be the engine's to read as a request of its own.
		front_answer(client, "400 Bad Request", "")
		return
	case r.path == "/" && !r.upgrade:
		key := f.key
		front_answer(client, "200 OK", hex(key[:]))
		return
	case len(r.path) != 65 || !is_space(r.path[1:]):
		front_answer(client, "404 Not Found", "")
		return
	case !r.upgrade:
		front_answer(client, "426 Upgrade Required", "")
		return
	}
	space := r.path[1:]
	if f.spaces != nil {
		refusal, say := space_admit(f.spaces, from, space, time.tick_now())
		if say {
			switch refusal {
			case .None:
			case .Client:
				log.warnf("zsp-relay front: a client connected to %d spaces within a minute, as many as it may (FRONT_SPACES_PER_MINUTE): it is turned away from others until the minute has passed; said once a minute", f.spaces_per_minute)
			case .Network:
				log.warnf("zsp-relay front: an IPv6 /48 connected to %d spaces within a minute, as many as it may (%d times FRONT_SPACES_PER_MINUTE): it is turned away from others until the minute has passed; said once a minute", f.spaces_per_minute * FRONT_NETWORK_TIMES, FRONT_NETWORK_TIMES)
			case .All:
				log.warnf("zsp-relay front: devices connected to %d spaces within a minute, as many as they may (FRONT_ALL_SPACES_PER_MINUTE): others are turned away until the minute has passed; said once a minute", f.all_spaces_per_minute)
			case .Full:
				log.warnf("zsp-relay front: %d clients' first connections to spaces within a minute are remembered, the most: others are turned away until older ones are a minute old; said once a minute", SPACES_TRACKED)
			}
		}
		#partial switch refusal {
		case .Client, .Network:
			front_answer(client, "429 Too Many Requests", "", "Retry-After: 60\r\n")
			return
		case .All, .Full:
			front_answer(client, "503 Service Unavailable", "", "Retry-After: 60\r\n")
			return
		}
	}
	engine, err := front_dial(f.upstream)
	if err != nil {
		log.warnf("zsp-relay front: the engine at %s cannot be reached: %v", f.upstream.host, err)
		front_answer(client, "502 Bad Gateway", "")
		return
	}
	defer async.close(engine)
	nbio.set_socket_option(engine, .TCP_Nodelay, true)
	request := strings.concatenate({
		"GET ", f.upstream.base, "/gateway/", NAME, "/", space, "?rvt-namespace=", f.namespace, "&rvt-method=getOrCreate&rvt-key=",
		space, "&rvt-runner=", f.pool, " HTTP/1.1\r\nHost: ", f.upstream.host, "\r\nx-rivet-token: ", f.token, "\r\n",
		r.pass, "\r\n",
	}, context.temp_allocator)
	if !send_all(engine, transmute([]byte)request) {
		front_answer(client, "502 Bad Gateway", "")
		return
	}
	// The engine's answer: only a 101 opens the way through. Interim answers (1xx) before its final one are let go of;
	// anything else is passed back, and the connection ends.
	answer: [FRONT_HEAD_MOST]byte
	asked := time.tick_now()
	an, aend, code := 0, 0, 0
	for {
		answered: bool
		an, aend, answered = read_head(engine, answer[:], FRONT_ENGINE_MS * time.Millisecond - time.tick_since(asked), an)
		if !answered || aend < 0 {
			front_answer(client, "502 Bad Gateway", "")
			return
		}
		code = status_code(string(answer[:aend]))
		if code < 100 || code == 101 || code >= 200 {
			break
		}
		copy(answer[:], answer[aend:an])
		an -= aend
	}
	if code != 101 || !strings.has_prefix(string(answer[:aend]), "HTTP/1.1 ") {
		front_relay_answer(client, engine, answer[:an], aend, code)
		return
	}
	if !send_all(client, answer[:an]) {
		return
	}
	keep_alive(client)
	keep_alive(engine)
	// Both ways, as it comes: an end done saying is told so, and the other way goes on until it is done too.
	back := async.go(front_pump, engine, client)
	front_pump(client, engine)
	async.await(back)
}

// An answer's status code, from its status line (HTTP/1.x and three digits): -1 if it has none.
@(private)
status_code :: proc(head: string) -> int {
	line, _, _ := strings.partition(head, "\r\n")
	if len(line) < 12 || !strings.has_prefix(line, "HTTP/1.") || line[8] != ' ' || len(line) > 12 && line[12] != ' ' {
		return -1
	}
	code := 0
	for c in transmute([]byte)line[9:12] {
		if c < '0' || c > '9' {
			return -1
		}
		code = code * 10 + int(c - '0')
	}
	return code
}

// A final answer of the engine's other than a 101: its head and its body, as long as its Content-Length says (none
// for a 204 or a 304), passed back as they are, and then the connection ends. One whose body the front cannot pass
// whole and alone (chunked, or ending only with the connection, or longer than FRONT_ANSWER_MOST, or no answer at all)
// is answered 502 of the front's own instead.
@(private)
front_relay_answer :: proc(client, engine: net.TCP_Socket, have: []byte, head_end: int, code: int) {
	length, whole := answer_length(string(have[:head_end]), code)
	if !whole || length > FRONT_ANSWER_MOST {
		front_answer(client, "502 Bad Gateway", "")
		return
	}
	// The head and its body, and not a byte after: what came with it in the same read may be another answer, which no
	// request of the device's asked for.
	body := length
	answer := have[:min(len(have), head_end + body)]
	if !send_all(client, answer) {
		return
	}
	left := body - (len(answer) - head_end)
	async.timeout(FRONT_HEAD_MS * time.Millisecond)
	buf: [16 << 10]byte
	for left > 0 {
		got, err := async.recv_tcp(engine, buf[:min(left, len(buf))])
		if err != nil || got == 0 || !send_all(client, buf[:got]) {
			return
		}
		left -= got
	}
}

// How long an answer's body is, from its head: false if that is not said by one Content-Length (or a status with none).
@(private)
answer_length :: proc(head: string, code: int) -> (length: int, whole: bool) {
	if code < 200 {
		return 0, false
	}
	said := false
	lines := head
	first := true
	for line in strings.split_lines_iterator(&lines) {
		if first {
			first = false
			continue
		}
		name, _, value := strings.partition(line, ":")
		switch strings.to_lower(strings.trim_space(name), context.temp_allocator) {
		case "transfer-encoding":
			return 0, false
		case "content-length":
			n, parsed := strconv.parse_int(strings.trim_space(value), 10)
			if !parsed || n < 0 || said && n != length {
				return 0, false
			}
			length, said = n, true
		}
	}
	if code == 204 || code == 304 {
		return 0, true
	}
	return length, said
}

// What one end says, said to the other. Its end said, the other is told it will hear no more (half-closed) and may go
// on saying; either failing, both are shut.
@(private)
front_pump :: proc(from, to: net.TCP_Socket) {
	buf: [32 << 10]byte
	for {
		n, err := async.recv_tcp(from, buf[:])
		if err == nil && n == 0 {
			net.shutdown(to, .Send)
			return
		}
		if err != nil || !send_all(to, buf[:n]) {
			net.shutdown(from, .Both)
			net.shutdown(to, .Both)
			return
		}
	}
}

// TCP keepalive, sooner than the system's two hours: a peer gone without a word is let go of within two minutes or so.
@(private)
keep_alive :: proc(socket: net.TCP_Socket) {
	fd := posix.FD(socket)
	on, idle, interval, count := i32(1), i32(60), i32(10), i32(6)
	posix.setsockopt(fd, posix.SOL_SOCKET, .KEEPALIVE, &on, size_of(on))
	when ODIN_OS == .Linux {
		TCP_KEEPIDLE :: 4
		TCP_KEEPINTVL :: 5
		TCP_KEEPCNT :: 6
	} else when ODIN_OS == .Darwin {
		TCP_KEEPIDLE :: 0x10 // TCP_KEEPALIVE
		TCP_KEEPINTVL :: 0x101
		TCP_KEEPCNT :: 0x102
	}
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		tcp := i32(posix.Protocol.TCP)
		posix.setsockopt(fd, tcp, posix.Sock_Option(TCP_KEEPIDLE), &idle, size_of(idle))
		posix.setsockopt(fd, tcp, posix.Sock_Option(TCP_KEEPINTVL), &interval, size_of(interval))
		posix.setsockopt(fd, tcp, posix.Sock_Option(TCP_KEEPCNT), &count, size_of(count))
	}
}

@(private)
send_all :: proc(socket: net.TCP_Socket, data: []byte) -> bool {
	for sent := 0; sent < len(data); {
		n, err := async.send_tcp(socket, data[sent:])
		if err != nil || n <= 0 {
			return false
		}
		sent += n
	}
	return true
}

@(private)
front_answer :: proc(client: net.TCP_Socket, status, body: string, headers := "") {
	answer := strings.concatenate({"HTTP/1.1 ", status, "\r\n", headers, "Content-Type: text/plain\r\nConnection: close\r\nContent-Length: ", int_text(len(body) + (1 if body != "" else 0)), "\r\n\r\n", body, "\n" if body != "" else ""}, context.temp_allocator)
	send_all(client, transmute([]byte)answer)
}

// A limit, or "any number" for one there is not.
@(private)
how_many :: proc(n: int) -> string {
	return int_text(n) if n > 0 else "any number"
}

@(private)
int_text :: proc(n: int) -> string {
	buf := make([]byte, 20, context.temp_allocator)
	i := len(buf)
	for v := n; ; v /= 10 {
		i -= 1
		buf[i] = byte('0' + v % 10)
		if v < 10 {
			break
		}
	}
	return string(buf[i:])
}

// Whether a key is a space's: 64 lowercase hex digits, as devices say them.
is_space :: proc(key: string) -> bool {
	if len(key) != 64 {
		return false
	}
	for c in transmute([]byte)key {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}
