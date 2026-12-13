package zsp_rivet

import "base:runtime"
import "core:encoding/base64"
import "core:log"
import "core:math"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "libs:odinlibs/async"
import "libs:odinlibs/nbio"
import "libs:zsp/zsp"

Front :: struct {
	listen:     net.Endpoint,
	engine:     string,
	token:      string,
	namespace:  string,
	pool:       string,
	key:        [32]byte,
	most:       int,
	per_client: int,
	per_network: int,
	spaces_per_minute: int,
	all_spaces_per_minute: int,
	files:      int,
	trusted:    []Trusted,
	stop:       Maybe(net.TCP_Socket),
	listener:   net.TCP_Socket,
	upstream:   Upstream,
	counts:     ^Front_Counts,
	spaces:     ^Space_Rate,
}

FRONT_HEAD_MOST :: 16 << 10
FRONT_HEAD_MS :: 5_000
FRONT_LINGER_MS :: 2_000
FRONT_LINGER_MOST :: 64 << 10
FRONT_ENGINE_MS :: 30_000
FRONT_MOST :: 4096
FRONT_PER_CLIENT :: 128
FRONT_SPACES_PER_MINUTE :: 256
FRONT_ALL_SPACES_PER_MINUTE :: 60_000
FRONT_NETWORK_TIMES :: 8
FRONT_FILES_KEPT :: 256
FRONT_ANSWER_MOST :: 64 << 10
FRONT_HELD :: zsp.HAND_MOST + zsp.HAND_MOST / 64 + 64 << 10
FRONT_HELD_LEAST :: zsp.HAND_LEAST + 64 << 10
FRONT_BUDGET :: 64 << 20
FRONT_ALL_BUDGET :: 256 << 20
FRONT_MEMORY_SHARE :: 4
FRONT_FIXED_HEAP :: 68 << 10
FRONT_FIXED_STACKS :: 3
FRONT_QUEUE_KEPT :: 64 << 10
FRONT_QUEUE_SMALL :: FRONT_HELD_LEAST + FRONT_QUEUE_KEPT
FRONT_PIECE :: 64 << 10
FRONT_READ :: 16 << 10
FRONT_TAKE_MOST :: 64 << 10
FRONT_PUMP_MOST :: 16 << 10
FRONT_STOPPED_MS :: 3000
FRONT_WEIGHT_MOST :: 2
FRONT_KEEP_MS :: 1000
FRONT_DONTWAIT :: 0x40 when ODIN_OS == .Linux else 0x80
FRONT_LOOK_MS :: 100
FRONT_RATE_TAU_MS :: 10_000
FRONT_RATE_SEED :: f64(640 << 10)
FRONT_CLIENT_SHARE :: 32
FRONT_NETWORK_SHARE :: 4

@(private)
Front_Counts :: struct {
	mutex:     sync.Mutex,
	total:     int,
	by_client: map[Client_Address]int,
	by_network: map[Client_Address]int,
}

@(private)
Client_Address :: [16]byte

Trusted :: struct {
	address: [16]byte,
	bits:    int,
	v4:      bool,
}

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
			return {}, false
		}
		t.v4 = true
	}
	return t, true
}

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
	chosen := f.per_client > 0
	if !chosen {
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
	}
	front_spaces.all = front_all_budget()
	if fit := front_connections(f.most, front_spaces.all); fit < f.most {
		log.warnf("zsp-relay front: at most %d connections at once, not %d (FRONT_MOST): each keeps %d bytes however little it holds, and all must fit in the %d it may hold", fit, f.most, front_fixed, front_spaces.all)
		f.most = fit
	}
	front_shares(f, chosen)
	log.infof("zsp-relay front: at most %d connections at once, %d from one client, %d from an IPv6 /48 (FRONT_MOST, FRONT_PER_CLIENT or a %dth of all, and a %dth of all at most); %d descriptors may be open", f.most, f.per_client, f.per_network, FRONT_CLIENT_SHARE, FRONT_NETWORK_SHARE, f.files)
	log.infof("zsp-relay front: at most %d bytes queued for the devices of one space (FRONT_BUDGET), %d held for all, a quarter of the memory it may use (FRONT_ALL_BUDGET if that is not known)", front_spaces.most, front_spaces.all)
	log.infof("zsp-relay front: spaces connected to within a minute, at most: %s from one client, %s from an IPv6 /48 (FRONT_SPACES_PER_MINUTE), %s in all (FRONT_ALL_SPACES_PER_MINUTE)",
		how_many(f.spaces_per_minute), how_many(f.spaces_per_minute * FRONT_NETWORK_TIMES), how_many(f.all_spaces_per_minute))
	return true
}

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
	proxied: bool,
}

@(private)
front_watch_stop :: proc(stop: net.TCP_Socket, acceptor: async.Task(async.Nothing)) -> bool {
	if async.poll(stop, .Receive) != .Ready {
		return false
	}
	log.info("zsp-relay front: told to stop: taking no more connections")
	async.cancel(acceptor)
	return true
}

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
			nbio.set_socket_option(client, .TCP_Nodelay, true)
			if async.chan_send(accepted, Accepted{client, from, proxied}) != nil {
				front_release(f.counts, from, by_client = !proxied)
				async.close(client)
				return
			}
		case .Aborted:
		case:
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

@(private)
client_has_room :: proc(f: Front, from: Client_Address) -> bool {
	c := f.counts
	if c.by_client[from] >= f.per_client {
		return false
	}
	return is_mapped(from) || c.by_network[network_group(from)] < f.per_network
}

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
			return end + 2, nil, .Done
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
	need := 0
	if command == 1 {
		switch family {
		case 0x11:
			need = 12
		case 0x21:
			need = 36
		case 0x00, 0x31, 0x32:
		case:
			return 0, nil, .Bad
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
	host: string,
	name: string,
	port: int,
	base: string,
	names: ^Names,
}

@(private)
Names :: struct {
	mutex:    sync.Mutex,
	families: [2]Name_Lookup,
	lookup:   proc(name: string, six: bool) -> (net.Address, net.Network_Error),
}

@(private)
Name_Lookup :: struct {
	address:    net.Address,
	err:        net.Network_Error,
	at:         time.Tick,
	known:      bool,
	refreshing: bool,
}

FRONT_NAME_MS :: 5_000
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
		if !kept.known {
			return nil, net.Dial_Error.Timeout
		}
	case lookup_err != nil && kept.known && kept.address != nil:
		kept.at = time.tick_now()
	case:
		kept^ = {address = found, err = lookup_err, at = time.tick_now(), known = true}
	}
	return kept.address, kept.err
}

Front_Request :: struct {
	path:    string,
	upgrade: bool,
	pass:    string,
}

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
			return r, BAD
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
			return r, BAD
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
			return r, BAD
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
		from := max(n - 3, 0)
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
	told := false
	defer {
		if told {
			front_linger(client)
		}
		async.close(client)
		front_release(f.counts, from, by_client)
	}
	heads := make([]byte, 2 * FRONT_HEAD_MOST, runtime.heap_allocator())
	defer delete(heads, runtime.heap_allocator())
	buf, answer := heads[:FRONT_HEAD_MOST], heads[FRONT_HEAD_MOST:]
	have := 0
	began := time.tick_now()
	if proxied {
		proxy := from
		have, from, by_client = read_proxy(f, client, buf, proxy)
		if !by_client {
			from = proxy
			return
		}
	}
	within := FRONT_HEAD_MS * time.Millisecond - time.tick_since(began)
	n, end, got := read_head(client, buf, within, have)
	if !got {
		return
	}
	told = true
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
	space_bytes: [64]byte
	space := string(space_bytes[:copy(space_bytes[:], r.path[1:])])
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
	told = false
	keep_alive(client)
	keep_alive(engine)
	front_forget_temp()
	delete(heads, runtime.heap_allocator())
	heads = nil
	budget := front_space_budget(&front_spaces, space)
	defer front_space_done(&front_spaces, budget)
	back := async.go(front_hold, engine, client, FRONT_HELD, budget, from)
	front_pump(client, engine)
	async.await(back)
}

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

@(private)
front_relay_answer :: proc(client, engine: net.TCP_Socket, have: []byte, head_end: int, code: int) {
	length, whole := answer_length(string(have[:head_end]), code)
	if !whole || length > FRONT_ANSWER_MOST {
		front_answer(client, "502 Bad Gateway", "")
		return
	}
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

front_pump :: proc(from, to: net.TCP_Socket) {
	one: [1]byte
	for {
		n, err := async.recv_tcp(from, one[:])
		if err == nil && n == 0 {
			net.shutdown(to, .Send)
			return
		}
		if err != nil {
			front_shut(from)
			front_shut(to)
			return
		}
		buf := make([]byte, FRONT_PUMP_MOST, runtime.heap_allocator())
		buf[0] = one[0]
		have := 1
		took := Front_Took.Got
		sent := true
		for sent && took == .Got {
			asked := len(buf) - have
			m: int
			m, took = front_take(from, buf[have:])
			have += m
			if have > 0 {
				sent = send_all(to, buf[:have])
				have = 0
			}
			if m < asked {
				break
			}
		}
		delete(buf, runtime.heap_allocator())
		switch {
		case !sent, took == .Failed:
			front_shut(from)
			front_shut(to)
			return
		case took == .Ended:
			net.shutdown(to, .Send)
			return
		}
	}
}

front_shut :: proc(socket: net.TCP_Socket) {
	if net.shutdown(socket, .Both) != nil {
		net.shutdown(socket, .Send)
	}
}

@(private)
Front_Held :: struct {
	mutex:    sync.Mutex,
	queue:    [dynamic]byte,
	head:     int,
	closed:   bool,
	wake:     async.Chan(struct {}),
	engine:   net.TCP_Socket,
	client:   net.TCP_Socket,
	budget:   ^Front_Budget,
	group:    Client_Address,
	cut:      bool,
	gone:     bool,
	giving:   int,
	piece:    int,
	counted:  int,
	memory:   int,
	live:     int,
	cuttable: int,
	waiting:  int,
	given:    int,
	since:    i64,
	rate:     f64,
	rated:    i64,
}

Front_Budget :: struct {
	held:   int,
	most:   int,
	mutex:  sync.Mutex,
	all:    [dynamic]^Front_Held,
	space:  string,
	users:  int,
	spaces: ^Front_Spaces,
}

Front_Spaces :: struct {
	mutex:       async.Mutex,
	most:        int,
	all:         int,
	held:        int,
	live:        int,
	cuttable:    int,
	waiting:     int,
	next_look:   i64,
	scans:       int,
	budgets:     map[string]^Front_Budget,
	holders:     [dynamic]^Front_Held,
	picked:      proc(x: ^Front_Held, data: rawptr),
	picked_data: rawptr,
}

front_spaces := Front_Spaces{most = FRONT_BUDGET, all = FRONT_ALL_BUDGET}

front_temp_forgotten: int

front_fixed := FRONT_FIXED_HEAP + FRONT_FIXED_STACKS * (4 << 10)

@(init, private)
front_fixed_init :: proc "contextless" () {
	if page := int(posix.sysconf(._PAGESIZE)); page > 0 {
		front_fixed = FRONT_FIXED_HEAP + FRONT_FIXED_STACKS * page
	}
}

@(private)
front_forget_temp :: proc() {
	if context.temp_allocator.procedure != runtime.default_temp_allocator_proc {
		return
	}
	temp := (^runtime.Default_Temp_Allocator)(context.temp_allocator.data)
	sync.atomic_add(&front_temp_forgotten, int(temp.arena.total_capacity))
	runtime.default_temp_allocator_destroy(temp)
}

front_connections :: proc(most, all: int) -> int {
	return min(most, max(all / front_fixed, 1))
}

front_shares :: proc(f: ^Front, chosen := false) {
	if !chosen {
		f.per_client = min(f.per_client, max(f.most / FRONT_CLIENT_SHARE, 1))
	}
	f.per_network = min(f.per_client * FRONT_NETWORK_TIMES, max(f.most / FRONT_NETWORK_SHARE, 1))
}

front_group :: proc(from: Client_Address) -> Client_Address {
	return from if is_mapped(from) else network_group(from)
}

front_spaces_destroy :: proc(spaces: ^Front_Spaces) {
	delete(spaces.budgets)
	delete(spaces.holders)
}

front_all_budget :: proc(root := "") -> int {
	limit, known := front_memory(root)
	return limit / FRONT_MEMORY_SHARE if known else FRONT_ALL_BUDGET
}

front_memory :: proc(root := "") -> (limit: int, known: bool) {
	read_number :: proc(path: string) -> (int, bool) {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil {
			return 0, false
		}
		n, ok := strconv.parse_int(strings.trim_space(string(data)), 10)
		return n, ok && n > 0
	}
	least :: proc(limit: ^int, known: ^bool, n: int) {
		if !known^ || n < limit^ {
			limit^, known^ = n, true
		}
	}
	walk :: proc(limit: ^int, known: ^bool, base, path, file: string) {
		at := path
		for {
			if n, ok := read_number(strings.concatenate({base, at, "/", file}, context.temp_allocator)); ok {
				least(limit, known, n)
			}
			if at == "" || at == "/" {
				return
			}
			cut := strings.last_index_byte(at, '/')
			at = at[:max(cut, 0)]
		}
	}
	if data, err := os.read_entire_file(strings.concatenate({root, "/proc/self/cgroup"}, context.temp_allocator), context.temp_allocator); err == nil {
		lines := string(data)
		for line in strings.split_lines_iterator(&lines) {
			parts := strings.split_n(line, ":", 3, context.temp_allocator)
			if len(parts) != 3 {
				continue
			}
			path := strings.trim_right(parts[2], "/")
			if parts[0] == "0" && parts[1] == "" {
				walk(&limit, &known, strings.concatenate({root, "/sys/fs/cgroup"}, context.temp_allocator), path, "memory.max")
				continue
			}
			for controller in strings.split(parts[1], ",", context.temp_allocator) {
				if controller == "memory" {
					walk(&limit, &known, strings.concatenate({root, "/sys/fs/cgroup/memory"}, context.temp_allocator), path, "memory.limit_in_bytes")
				}
			}
		}
	}
	if data, err := os.read_entire_file(strings.concatenate({root, "/proc/meminfo"}, context.temp_allocator), context.temp_allocator); err == nil {
		lines := string(data)
		for line in strings.split_lines_iterator(&lines) {
			if strings.has_prefix(line, "MemTotal:") {
				fields := strings.fields(line[len("MemTotal:"):], context.temp_allocator)
				if len(fields) > 0 {
					if n, ok := strconv.parse_int(fields[0], 10); ok && n > 0 {
						least(&limit, &known, n * 1024)
					}
				}
			}
		}
	}
	return
}

@(private)
front_now :: proc() -> i64 {
	return time.tick_now()._nsec / 1_000_000
}

@(private)
front_settle :: proc(h: ^Front_Held) {
	queued, memory := 0, 0
	if !h.gone {
		queued = len(h.queue) - h.head + h.giving
		memory = front_fixed + cap(h.queue) + h.piece
	}
	live := 0 if h.cut else memory
	cuttable := memory if !h.cut && queued > FRONT_HELD_LEAST else 0
	waiting := memory if !h.cut && queued > 0 && queued <= FRONT_HELD_LEAST else 0
	sync.atomic_add(&h.budget.held, queued - h.counted)
	if spaces := h.budget.spaces; spaces != nil {
		sync.atomic_add(&spaces.held, memory - h.memory)
		sync.atomic_add(&spaces.live, live - h.live)
		sync.atomic_add(&spaces.cuttable, cuttable - h.cuttable)
		sync.atomic_add(&spaces.waiting, waiting - h.waiting)
	}
	h.counted, h.memory, h.live, h.cuttable, h.waiting = queued, memory, live, cuttable, waiting
}

@(private)
front_rate_now :: proc(h: ^Front_Held, now: i64) -> f64 {
	return h.rate * math.exp(-f64(max(now - h.rated, 0)) / FRONT_RATE_TAU_MS)
}

@(private)
front_rated :: proc(h: ^Front_Held, k: int, now: i64) {
	h.rate = front_rate_now(h, now) + f64(k) * 1000 / FRONT_RATE_TAU_MS
	h.rated = now
}

@(private)
front_cut :: proc(x: ^Front_Held) {
	sync.mutex_lock(&x.mutex)
	sync.atomic_store(&x.cut, true)
	front_settle(x)
	sync.mutex_unlock(&x.mutex)
	front_shut(x.engine)
	front_shut(x.client)
}

@(private)
front_drain :: proc(x: ^Front_Held, now: i64) -> (drain: i64, queued: int, late: i64, live: int) {
	sync.mutex_lock(&x.mutex)
	defer sync.mutex_unlock(&x.mutex)
	if x.gone || x.cut {
		return
	}
	queued = len(x.queue) - x.head + x.giving
	late = max(now - x.since, 0)
	live = x.live
	if queued == 0 {
		return 0, 0, late, live
	}
	need := i64(f64(queued) * 1000 / max(front_rate_now(x, now), 1))
	return max(need, late), queued, late, live
}

@(private)
front_refill :: proc(h: ^Front_Held, now: i64) {
	h.since, h.rated, h.rate = now, now, max(h.rate, FRONT_RATE_SEED)
}

@(private)
front_weight :: proc(queued, holding, all_queued, all_holding: int) -> f64 {
	if holding == 0 || all_queued == 0 {
		return 1
	}
	return clamp(f64(queued) * f64(all_holding) / (f64(holding) * f64(all_queued)), 1, FRONT_WEIGHT_MOST)
}

@(private)
front_over :: proc(spaces: ^Front_Spaces) -> bool {
	if sync.atomic_load(&spaces.live) <= sync.atomic_load(&spaces.all) {
		return false
	}
	if sync.atomic_load(&spaces.cuttable) > 0 {
		return true
	}
	return sync.atomic_load(&spaces.waiting) > 0 && front_now() >= sync.atomic_load(&spaces.next_look)
}

@(private)
front_shed_all :: proc(spaces: ^Front_Spaces) {
	if !front_over(spaces) {
		return
	}
	async.mutex_lock(&spaces.mutex)
	defer async.mutex_unlock(&spaces.mutex)
	Group :: struct {
		holding, queued: int,
	}
	Seen :: struct {
		x:      ^Front_Held,
		drain:  i64,
		queued: int,
	}
	groups := make(map[Client_Address]Group, runtime.heap_allocator())
	defer delete(groups)
	seen := make([dynamic]Seen, runtime.heap_allocator())
	defer delete(seen)
	for front_over(spaces) {
		sync.atomic_add(&spaces.scans, 1)
		now := front_now()
		soonest := max(i64)
		clear(&groups)
		clear(&seen)
		holding, held := 0, 0
		for x in spaces.holders {
			drain, queued, late, live := front_drain(x, now)
			if live == 0 {
				continue
			}
			if queued > FRONT_HELD_LEAST {
				g := groups[x.group]
				g.holding += 1
				g.queued += queued
				groups[x.group] = g
				holding += 1
				held += queued
			}
			if queued == 0 {
				continue
			}
			if queued > FRONT_HELD_LEAST || late >= FRONT_STOPPED_MS {
				append(&seen, Seen{x, drain, queued})
			} else {
				soonest = min(soonest, now + FRONT_STOPPED_MS - late)
			}
		}
		worst: ^Front_Held
		most, most_queued := 0.0, 0
		for c in seen {
			g := groups[c.x.group]
			score := f64(c.drain) * front_weight(g.queued, g.holding, held, holding)
			if worst == nil || score > most || score == most && c.queued > most_queued {
				worst, most, most_queued = c.x, score, c.queued
			}
		}
		if worst == nil {
			sync.atomic_store(&spaces.next_look, max(soonest, now + FRONT_LOOK_MS))
			return
		}
		if spaces.picked != nil {
			spaces.picked(worst, spaces.picked_data)
		}
		front_cut(worst)
	}
}

front_space_budget :: proc(spaces: ^Front_Spaces, space: string) -> ^Front_Budget {
	async.mutex_lock(&spaces.mutex)
	defer async.mutex_unlock(&spaces.mutex)
	if spaces.budgets == nil {
		spaces.budgets = make(map[string]^Front_Budget, runtime.heap_allocator())
	}
	b, ok := spaces.budgets[space]
	if !ok {
		b = new(Front_Budget, runtime.heap_allocator())
		b.most = spaces.most
		b.spaces = spaces
		b.space = strings.clone(space, runtime.heap_allocator())
		spaces.budgets[b.space] = b
	}
	b.users += 1
	return b
}

front_space_done :: proc(spaces: ^Front_Spaces, b: ^Front_Budget) {
	async.mutex_lock(&spaces.mutex)
	defer async.mutex_unlock(&spaces.mutex)
	b.users -= 1
	if b.users > 0 {
		return
	}
	delete_key(&spaces.budgets, b.space)
	delete(b.space, runtime.heap_allocator())
	delete(b.all)
	free(b, runtime.heap_allocator())
}

@(private)
front_shed :: proc(budget: ^Front_Budget) {
	sync.mutex_lock(&budget.mutex)
	defer sync.mutex_unlock(&budget.mutex)
	letting := 0
	for x in budget.all {
		if sync.atomic_load(&x.cut) {
			sync.mutex_lock(&x.mutex)
			letting += x.counted
			sync.mutex_unlock(&x.mutex)
		}
	}
	for sync.atomic_load(&budget.held) - letting > budget.most {
		worst: ^Front_Held
		most := FRONT_HELD_LEAST
		for x in budget.all {
			if sync.atomic_load(&x.cut) {
				continue
			}
			sync.mutex_lock(&x.mutex)
			held := x.counted
			sync.mutex_unlock(&x.mutex)
			if held > most {
				worst, most = x, held
			}
		}
		if worst == nil {
			return
		}
		letting += most
		front_cut(worst)
	}
}

front_hold :: proc(engine, client: net.TCP_Socket, most: int, budget: ^Front_Budget, from: Client_Address) -> (cut: bool) {
	wake, err := async.chan_make(struct {}, 1, runtime.heap_allocator())
	if err != nil {
		front_shut(engine)
		front_shut(client)
		return true
	}
	now := front_now()
	h := Front_Held{queue = make([dynamic]byte, runtime.heap_allocator()), wake = wake, engine = engine, client = client, budget = budget, group = front_group(from), since = now, rate = FRONT_RATE_SEED, rated = now}
	spaces := budget.spaces
	sync.mutex_lock(&budget.mutex)
	if budget.all == nil {
		budget.all = make([dynamic]^Front_Held, runtime.heap_allocator())
	}
	append(&budget.all, &h)
	sync.mutex_unlock(&budget.mutex)
	if spaces != nil {
		async.mutex_lock(&spaces.mutex)
		if spaces.holders == nil {
			spaces.holders = make([dynamic]^Front_Held, runtime.heap_allocator())
		}
		append(&spaces.holders, &h)
		async.mutex_unlock(&spaces.mutex)
	}
	sync.mutex_lock(&h.mutex)
	front_settle(&h)
	sync.mutex_unlock(&h.mutex)
	giver := async.go(front_give, &h)
	one: [1]byte
	for {
		n, recv_err := async.recv_tcp(engine, one[:])
		if recv_err == nil && n == 0 {
			break
		}
		if recv_err != nil {
			front_shut(engine)
			front_shut(client)
			break
		}
		sync.mutex_lock(&h.mutex)
		gone := h.closed || sync.atomic_load(&h.cut)
		over, ended, failed := false, false, false
		if !gone {
			if len(h.queue) - h.head + h.giving == 0 {
				front_refill(&h, front_now())
			}
			front_room(&h, 1, most)
			append(&h.queue, one[0])
			for taken := 1; taken < FRONT_TAKE_MOST; {
				front_room(&h, FRONT_READ, most)
				spare := ([^]byte)(raw_data(h.queue))[len(h.queue):cap(h.queue)]
				asked := min(len(spare), FRONT_TAKE_MOST - taken)
				m, took := front_take(engine, spare[:asked])
				non_zero_resize(&h.queue, len(h.queue) + m)
				taken += m
				ended ||= took == .Ended
				failed ||= took == .Failed
				if took != .Got || m < asked {
					break
				}
			}
			over = len(h.queue) - h.head + h.giving > most
			if !over {
				front_settle(&h)
			}
		}
		sync.mutex_unlock(&h.mutex)
		if gone {
			break
		}
		if over {
			sync.atomic_store(&h.cut, true)
			sync.mutex_lock(&h.mutex)
			front_settle(&h)
			sync.mutex_unlock(&h.mutex)
			front_shut(engine)
			front_shut(client)
			break
		}
		if sync.atomic_load(&budget.held) > budget.most {
			front_shed(budget)
		}
		if spaces != nil {
			front_shed_all(spaces)
		}
		_ = async.chan_try_send(h.wake, struct {}{})
		if failed {
			front_shut(engine)
			front_shut(client)
			break
		}
		if ended {
			break
		}
	}
	cut = sync.atomic_load(&h.cut)
	if cut {
		log.debugf("zsp-relay-front: let go of a device that would not read: %d bytes held for it, %d for its space", len(h.queue) - h.head, sync.atomic_load(&budget.held))
	}
	sync.mutex_lock(&h.mutex)
	h.closed = true
	sync.mutex_unlock(&h.mutex)
	_ = async.chan_try_send(h.wake, struct {}{})
	async.await(giver)
	sync.mutex_lock(&h.mutex)
	h.gone = true
	front_settle(&h)
	sync.mutex_unlock(&h.mutex)
	if spaces != nil {
		async.mutex_lock(&spaces.mutex)
		for x, i in spaces.holders {
			if x == &h {
				unordered_remove(&spaces.holders, i)
				break
			}
		}
		async.mutex_unlock(&spaces.mutex)
	}
	sync.mutex_lock(&budget.mutex)
	for x, i in budget.all {
		if x == &h {
			unordered_remove(&budget.all, i)
			break
		}
	}
	sync.mutex_unlock(&budget.mutex)
	delete(h.queue)
	async.chan_destroy(h.wake)
	return
}

@(private)
front_room :: proc(h: ^Front_Held, want, most: int) {
	if need := len(h.queue) + want; need > cap(h.queue) {
		reserve(&h.queue, max(need, min(2 * cap(h.queue), most + FRONT_QUEUE_KEPT), FRONT_READ))
	}
}

@(private)
Front_Took :: enum {
	Got,
	Empty,
	Ended,
	Failed,
}

@(private)
front_take :: proc(socket: net.TCP_Socket, buf: []byte) -> (n: int, took: Front_Took) {
	if len(buf) == 0 {
		return 0, .Got
	}
	r := posix.recv(posix.FD(socket), raw_data(buf), len(buf), transmute(posix.Msg_Flags)i32(FRONT_DONTWAIT))
	switch {
	case r > 0:
		return int(r), .Got
	case r == 0:
		return 0, .Ended
	}
	if e := posix.errno(); e == .EAGAIN || e == .EWOULDBLOCK || e == .EINTR {
		return 0, .Empty
	}
	return 0, .Failed
}

@(private)
front_give :: proc(h: ^Front_Held) {
	piece: []byte
	defer delete(piece, runtime.heap_allocator())
	for {
		sync.mutex_lock(&h.mutex)
		if piece == nil && h.head < len(h.queue) {
			piece = make([]byte, FRONT_PIECE, runtime.heap_allocator())
			h.piece = len(piece)
		}
		k := copy(piece, h.queue[h.head:])
		h.head += k
		h.giving = k
		front_fit(h)
		front_settle(h)
		closed := h.closed
		kept := piece != nil || cap(h.queue) > 0
		sync.mutex_unlock(&h.mutex)
		if k == 0 {
			if closed {
				net.shutdown(h.client, .Send)
				return
			}
			if !kept {
				if _, err := async.chan_recv(h.wake); err != nil {
					return
				}
				continue
			}
			rested := front_rest(h.wake)
			if rested == .Timeout {
				sync.mutex_lock(&h.mutex)
				if h.head == len(h.queue) {
					shrink(&h.queue, 0)
					delete(piece, runtime.heap_allocator())
					piece = nil
					h.piece = 0
					front_settle(h)
				}
				sync.mutex_unlock(&h.mutex)
			} else if rested != .None {
				return
			}
			continue
		}
		sent := send_all(h.client, piece[:k])
		sync.mutex_lock(&h.mutex)
		h.giving = 0
		h.given += k
		t := front_now()
		h.since = t
		front_rated(h, k, t)
		front_fit(h)
		front_settle(h)
		sync.mutex_unlock(&h.mutex)
		if !sent {
			sync.mutex_lock(&h.mutex)
			h.closed = true
			sync.mutex_unlock(&h.mutex)
			front_shut(h.client)
			front_shut(h.engine)
			return
		}
	}
}

@(private)
front_rest :: proc(wake: async.Chan(struct {})) -> async.Error {
	async.timeout(FRONT_KEEP_MS * time.Millisecond)
	_, err := async.chan_recv(wake)
	return err
}

@(private)
front_fit :: proc(h: ^Front_Held) {
	if h.head == len(h.queue) {
		clear(&h.queue)
		h.head = 0
		if cap(h.queue) > FRONT_QUEUE_KEPT && h.giving == 0 {
			shrink(&h.queue, FRONT_QUEUE_KEPT)
		}
		return
	}
	left := len(h.queue) - h.head
	small := left + h.giving <= FRONT_HELD_LEAST && cap(h.queue) > FRONT_QUEUE_SMALL
	if small || h.head >= 256 << 10 && 2 * h.head >= len(h.queue) {
		copy(h.queue[:], h.queue[h.head:])
		resize(&h.queue, left)
		h.head = 0
	}
	if small {
		shrink(&h.queue, left + FRONT_QUEUE_KEPT)
	}
}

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
		TCP_KEEPIDLE :: 0x10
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
front_linger :: proc(client: net.TCP_Socket) {
	net.shutdown(client, .Send)
	async.timeout(FRONT_LINGER_MS * time.Millisecond)
	began := time.tick_now()
	buf: [4096]byte
	for discarded := 0; discarded < FRONT_LINGER_MOST && time.tick_since(began) < FRONT_LINGER_MS * time.Millisecond; {
		n, err := async.recv_tcp(client, buf[:])
		if err != nil || n == 0 {
			return
		}
		discarded += n
	}
}

@(private)
front_answer :: proc(client: net.TCP_Socket, status, body: string, headers := "") {
	answer := strings.concatenate({"HTTP/1.1 ", status, "\r\n", headers, "Content-Type: text/plain\r\nConnection: close\r\nContent-Length: ", int_text(len(body) + (1 if body != "" else 0)), "\r\n\r\n", body, "\n" if body != "" else ""}, context.temp_allocator)
	send_all(client, transmute([]byte)answer)
}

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
