package main

import "base:runtime"
import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "../host"
import "../pipe"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../zsp"

USAGE :: `zspd - Zeron State Protocol node

  zspd create <dir>                          make a space, owned by this device; and, as join and run do, the
                                             device's local space, in <dir>/local, which never leaves it
  zspd key <dir>                             print what an admin needs to admit this device
  zspd scope <dir> [signed]                  add a scope to the space
  zspd admit <dir> <key> <scope> [read|vouch ...]
                                             grant a device a scope: to read, write and call; only to read; to say
                                             for whom, too, and be believed
  zspd revoke <dir> <key> [scope]            end a device's grants
  zspd subject <dir> <key> <text>            say whose a device is: an account, a name, as you know them
  zspd members <dir>                         list devices: key, rights in each scope, whose it is
  zspd admin <dir> <key> [off]               let a device do all of this but make admins and owners, or no longer
  zspd owner <dir> <key>                     make a device an owner too, for good
  zspd relay <dir> <key> <url>               name a relay for the space's devices to meet at
  zspd join <dir> <space> <relay-key> <url>  become a device of a space that has admitted this one
  zspd peer <dir> <roster-file>              join from a roster file instead of a relay
  zspd run <dir> [options]                   run a device's node
  zspd serve <dir> [options]                 run a relay

  --listen=<addr:port>   serve WebSockets here (run: 127.0.0.1:0, serve: 0.0.0.0:8787)
  --udp=<port>           use this port for direct links
  --no-udp               make no direct links
  --stun=<host:port>     learn this machine's outside address here
  --partial              replicate only what local clients watch
  --keep=<days>[,<MiB>]  of what they no longer watch, keep no longer than so many days, 30, and, of all, no more
                         than about so many MiB, 1024; 0 for no bound
  --credential=<text>    present this to relays
  --allow=<space,...>    serve only these spaces
  --verbose
`

main :: proc() {
	os.exit(run())
}

run :: proc() -> int {
	when ODIN_OS != .Windows {
		raise_file_limit()
	}
	args := os.args[1:]
	if len(args) < 2 {
		os.write_string(os.stderr, USAGE)
		return 2
	}
	verbose := false
	for a in args {
		verbose ||= a == "--verbose"
	}
	context.logger = {
		lowest_level = .Debug if verbose else .Info,
		procedure    = proc(_: rawptr, level: runtime.Logger_Level, text: string, _: runtime.Logger_Options, _ := #caller_location) {
			if level == .Debug {
				now := time.now()
				h, m, sec := time.clock_from_time(now)
				ms := time.to_unix_nanoseconds(now) / 1_000_000 % 1000
				say(os.stderr, fmt.tprintf("%02d:%02d:%02d.%03d ", h, m, sec, ms), text, "\n")
				return
			}
			say(os.stderr, text, "\n")
		},
	}
	real, found := host.dir_real(args[1])
	if !found {
		say(os.stderr, "no directory is named\n" if args[1] == "" else strings.concatenate({"could not find ", args[1], "\n"}, context.temp_allocator))
		return 1
	}
	dir := strings.clone(real)
	defer delete(dir)
	if host.local_dir(dir) {
		say(os.stderr, dir, " is a device's local space, or in a device's directory, as every local space is: it is never opened as a device of its own, which could then be joined to a space and sent to its relays\n")
		return 1
	}
	rest := args[2:]
	ok := false
	switch args[0] {
	case "create":
		ok = create(dir)
	case "key":
		ok = print_key(dir)
	case "scope":
		ok = amend(dir, host.Add_Scope{signed = len(rest) > 0 && rest[0] == "signed"})
	case "admit":
		if len(rest) < 2 {
			break
		}
		key, keyed := parse_key(rest[0])
		scope, scoped := parse_scope(rest[1])
		rights := zsp.Rights{.Read, .Write, .Call}
		known := true
		for word in rest[2:] {
			switch word {
			case "read":
				rights -= {.Write, .Call}
			case "vouch":
				rights += {.Vouch}
			case:
				known = false
			}
		}
		ok = keyed && scoped && known && amend(dir, host.Admit{key, scope, rights}, rest[1])
	case "revoke":
		if len(rest) < 1 {
			break
		}
		key, keyed := parse_key(rest[0])
		scope, scoped := zsp.Scope(0), true
		if len(rest) > 1 {
			scope, scoped = parse_scope(rest[1])
		}
		ok = keyed && scoped && amend(dir, host.Revoke{device = key_device(key), scope = scope}, rest[1] if len(rest) > 1 else "")
	case "subject":
		if len(rest) != 2 {
			break
		}
		key, keyed := parse_key(rest[0])
		ok = keyed && amend(dir, host.Set_Subject{key_device(key), rest[1]})
	case "members":
		ok = members(dir)
	case "admin":
		if len(rest) < 1 {
			break
		}
		key, keyed := parse_key(rest[0])
		ok = keyed && amend(dir, host.Set_Admin{key, len(rest) < 2 || rest[1] != "off"})
	case "owner":
		if len(rest) != 1 {
			break
		}
		key, keyed := parse_key(rest[0])
		ok = keyed && amend(dir, host.Add_Owner{key})
	case "relay":
		if len(rest) != 2 {
			break
		}
		key, keyed := parse_hex(rest[0], 32)
		relay: zsp.Key32
		copy(relay[:], key)
		ok = keyed && amend(dir, host.Add_Relay{relay, rest[1]})
	case "join":
		ok = len(rest) == 3 && join(dir, rest[0], rest[1], rest[2])
	case "peer":
		ok = len(rest) == 1 && join_from_roster(dir, rest[0])
	case "run", "serve":
		return serve(dir, rest, args[0] == "serve")
	case:
		os.write_string(os.stderr, USAGE)
		return 2
	}
	if !ok {
		say(os.stderr, args[0], " failed\n")
		return 1
	}
	return 0
}

parse_key :: proc(text: string) -> (key: host.Device_Key, ok: bool) {
	bytes := parse_hex(text, 64) or_return
	copy(key[:], bytes)
	return key, true
}

key_device :: proc(key: host.Device_Key) -> (device: zsp.Key32) {
	key := key
	copy(device[:], key[:32])
	return
}

parse_scope :: proc(text: string) -> (scope: zsp.Scope, ok: bool) {
	n, parsed := strconv.parse_u64(text)
	if parsed && n > 0 && n <= u64(max(u32)) {
		return zsp.Scope(n), true
	}
	say(os.stderr, "the space has no scope ", text, "\n")
	return
}

in_dir :: proc(dir, name: string) -> string {
	path, _ := filepath.join({dir, name}, context.temp_allocator)
	return path
}

say :: proc(to: ^os.File, parts: ..string) {
	os.write_string(to, strings.concatenate(parts, context.temp_allocator))
}

@(require_results)
parse_hex :: proc(s: string, size: int) -> (b: []byte, ok: bool) {
	b = zsp.hex_decode(transmute([]byte)s, context.temp_allocator) or_return
	return b, len(b) == size
}

to_hex :: proc(b: []byte) -> string {
	return string(hex.encode(b, context.temp_allocator))
}

said :: proc(err: host.Govern_Error, scope := "") -> bool {
	why := ""
	switch err {
	case .None:
		return true
	case .Failed, .No_Space, .No_Member, .Local, .Running, .Relay, .No_Change:
	case .Space_Unreadable:
		why = "the space file could not be read (see README.md, on a store that will not open)"
	case .Space_Exists:
		why = "there is a space here already"
	case .Roster_Unreadable:
		why = "the roster kept here cannot be read"
	case .Keys_Unreadable:
		why = "the keys kept here cannot be read (see README.md, on a store that will not open)"
	case .Not_Member:
		why = "this device does not belong to the space"
	case .Not_Admin:
		why = "this device is not an admin of the space"
	case .No_Scope:
		why = strings.concatenate({"the space has no scope ", scope}, context.temp_allocator)
	case .Owner_Kept:
		why = "an owner holds the key that is the space, and nothing can take that back"
	case .Not_Owner:
		why = "only an owner can do that, or an admin who may read every scope"
	case .Bad_Key:
		why = "that key is no device's: no key can be wrapped for it"
	case .Bad_Subject:
		why = "a subject is text: UTF-8"
	case .Serial_Exhausted:
		why = "the roster has changed as often as it can until its owners or admins next change: nothing was changed"
	case .Too_Large:
		why = "that would make a roster larger than one may be: nothing was changed"
	case .Partial:
		why = "a writer in a signed scope can be ended only by a full replica, which keeps every cell of theirs it has had, and the store here is not one: run this where a full replica of the space is kept; nothing was changed"
	case .Behind:
		why = "ending that writer again lets go of every cell an earlier ending held, and the store here lacks some of them: run this once it has caught up, or where they are held; nothing was changed"
	case .Unsound:
		why = "that would make an unsound roster: only signed scopes may have readers who do not write"
	case .Bad_Url:
		why = "a relay's address is ws://host[:port][/path] or wss://, an IPv6 address in brackets, and nothing in it a space"
	case .Clock_Unknown:
		why = "how late the store here is could not be told"
	case .Changed:
		why = "the roster kept here was changed meanwhile, as by another command: nothing was changed"
	case .Later_Kept:
		why = "a later roster of the space is kept here already: nothing was changed"
	case .Not_Taken:
		why = "the node running here would not take it: it has a later roster, or one this does not follow from; nothing was changed"
	case .No_Answer:
		why = "the node running here did not answer: nothing was changed"
	case .Storage:
		why = "could not keep the roster"
	}
	if why != "" {
		say(os.stderr, why, "\n")
	}
	return false
}

create :: proc(dir: string) -> bool {
	space, err := host.dir_create(dir)
	#partial switch err {
	case .None:
		say(os.stdout, to_hex(space[:]), "\n")
		return true
	case .Space_Unreadable:
		say(os.stderr, "could not tell whether there is a space here\n")
		return false
	case .Space_Exists:
		return said(err)
	}
	return false
}

print_key :: proc(dir: string) -> bool {
	key := host.dir_device_key(dir) or_return
	say(os.stdout, to_hex(key[:]), "\n")
	return true
}

members :: proc(dir: string) -> bool {
	r, err := host.dir_roster(dir)
	if err != .None {
		return err == .Space_Unreadable && said(err)
	}
	defer zsp.roster_destroy(&r)
	for &m in r.members {
		if !zsp.member_active(&m) {
			continue
		}
		say(os.stdout, to_hex(m.device[:]), to_hex(m.signer[:]))
		buf: [10]byte
		for g in m.grants {
			if g.until != 0 {
				continue
			}
			say(os.stdout, " ", strconv.write_uint(buf[:], u64(g.scope), 10), ":", "r" if .Read in g.rights else "", "w" if .Write in g.rights else "", "c" if .Call in g.rights else "", "v" if .Vouch in g.rights else "")
		}
		say(os.stdout, " owner" if m.owner else " admin" if m.admin else "", "\t", string(m.subject), "\n")
	}
	return true
}

read_space :: proc(dir: string) -> (space: zsp.Key32, name: string, ok: bool) {
	err: host.Govern_Error
	space, name, err = host.dir_space(dir)
	if err == .Space_Unreadable {
		said(err)
	}
	return space, name, err == .None
}

amend :: proc(dir: string, change: host.Change, scope := "") -> bool {
	made, err := host.dir_govern(dir, change, {clock = running_clock, hand = announce})
	if err == .None && made != 0 {
		buf: [10]byte
		say(os.stdout, strconv.write_uint(buf[:], u64(made), 10), "\n")
	}
	return said(err, scope)
}

announce :: proc(dir: string, roster: []byte) -> (answered: bool) {
	for _ in 0 ..< 3 {
		reached: bool
		_, answered, reached = speak(dir, roster)
		if answered || !reached {
			return
		}
	}
	return
}

running_clock :: proc(dir: string) -> u64 {
	clock, _, _ := speak(dir, nil)
	return clock
}

speak :: proc(dir: string, roster: []byte) -> (clock: u64, ok: bool, reached: bool) {
	address, have_address := host.read_file(in_dir(dir, "address"), context.temp_allocator)
	token, have_token := host.read_file(in_dir(dir, "token"), context.temp_allocator)
	endpoint, parsed := net.parse_endpoint(string(address))
	if !have_address || !have_token || !parsed {
		return
	}
	socket, err := nbio.dial_tcp_blocking(endpoint)
	if err != nil {
		return
	}
	defer net.close(socket)
	reached = true
	request := pipe.ws_request(string(address), "/")
	net.send_tcp(socket, transmute([]byte)request)
	frames := make([dynamic]byte, context.temp_allocator)
	at := zsp.frame_begin(&frames, .Hello)
	append(&frames, zsp.VERSION, 0)
	resize(&frames, len(frames) + 32)
	zsp.write_varint(&frames, 0)
	zsp.write_bytes(&frames, token)
	zsp.frame_end(&frames, at)
	if roster != nil {
		at = zsp.frame_begin(&frames, .Roster)
		append(&frames, ..roster)
		zsp.frame_end(&frames, at)
	}
	message := make([dynamic]byte, context.temp_allocator)
	pipe.ws_put(&message, .Binary, frames[:], true)
	net.send_tcp(socket, message[:])
	buf: [4096]byte
	nbio.set_socket_option(socket, .Receive_Timeout, time.Duration(10 * time.Second))
	got := make([dynamic]byte, context.temp_allocator)
	stream := make([dynamic]byte, context.temp_allocator)
	used := 0
	for {
		n, rerr := net.recv_tcp(socket, buf[:])
		if rerr == .Interrupted {
			continue
		}
		if n <= 0 || rerr != nil {
			return
		}
		append(&got, ..buf[:n])
		if used == 0 {
			head := pipe.http_head(got[:]) or_continue
			used = head.size
		}
		for {
			op, payload, size, _, result := pipe.ws_take(got[used:], masked = false)
			if result != .Message {
				break
			}
			used += size
			if op == .Binary {
				append(&stream, ..payload)
			}
		}
		r := zsp.Reader{buf = stream[:]}
		for {
			frame := zsp.read_bytes(&r)
			if r.bad || len(frame) == 0 {
				break
			}
			if zsp.Message(frame[0]) == .Roster && len(frame) >= 9 {
				return zsp.get_u64(frame[1:]), true, true
			}
		}
	}
}

join :: proc(dir, space, relay_key, url: string) -> bool {
	id, relay: zsp.Key32
	bytes := parse_hex(space, 32) or_return
	copy(id[:], bytes)
	bytes = parse_hex(relay_key, 32) or_return
	copy(relay[:], bytes)
	#partial switch err := host.dir_join(dir, id, relay, url); err {
	case .None:
		return true
	case .Bad_Url:
		return said(err)
	}
	return false
}

join_from_roster :: proc(dir, file: string) -> bool {
	data, read := host.read_file(file, context.temp_allocator)
	if !read {
		return false
	}
	#partial switch err := host.dir_peer(dir, data); err {
	case .None:
		return true
	case .Later_Kept:
		return said(err)
	}
	return false
}

Policy :: struct {
	token:  string,
	spaces: [dynamic]zsp.Key32,
}

authenticate :: proc(data: rawptr, s: ^zsp.Session, credential: []byte) {
	p := (^Policy)(data)
	if s.role == .Open {
		if zsp.same_secret(credential, transmute([]byte)p.token) {
			zsp.session_accept(s, {{0, {.Read, .Write, .Call}, 0, nil}})
		} else {
			zsp.session_refuse(s)
		}
		return
	}
	for id in p.spaces {
		if id == s.node.space {
			zsp.session_accept(s)
			return
		}
	}
	if len(p.spaces) == 0 {
		zsp.session_accept(s)
	} else {
		zsp.session_refuse(s)
	}
}

serve :: proc(dir: string, args: []string, relay: bool) -> int {
	policy: Policy
	config := host.Config {
		dir          = dir,
		full         = true,
		keep         = {30 * 24 * 3600 * 1000, 1 << 30},
		relay        = relay,
		udp_port     = 0,
		data         = &policy,
		authenticate = authenticate,
		serves       = proc(data: rawptr, space: zsp.Key32) -> bool {
			p := (^Policy)(data)
			for id in p.spaces {
				if id == space {
					return true
				}
			}
			return len(p.spaces) == 0
		},
	}
	listen := "0.0.0.0:8787" if relay else "127.0.0.1:0"
	for a in args {
		eq := strings.index_byte(a, '=')
		name, value := a, ""
		if eq >= 0 {
			name, value = a[:eq], a[eq + 1:]
		}
		switch name {
		case "--listen":
			listen = value
		case "--udp":
			port, ok := strconv.parse_int(value)
			if !ok || port < 0 || port > 65535 {
				os.write_string(os.stderr, USAGE)
				return 2
			}
			config.udp_port = port
		case "--no-udp":
			config.udp_port = nil
		case "--stun":
			config.stun = value
		case "--partial":
			config.full = false
		case "--keep":
			days, _, mib := strings.partition(value, ",")
			d, dok := strconv.parse_f64(days)
			m, mok := f64(1024), true
			if mib != "" {
				m, mok = strconv.parse_f64(mib)
			}
			if !dok || !mok || !(d >= 0 && d <= 36500) || !(m >= 0 && m <= 1e9) {
				os.write_string(os.stderr, USAGE)
				return 2
			}
			config.keep = {u64(d * 24 * 3600 * 1000), u64(m * (1 << 20))}
		case "--credential":
			config.credential = value
		case "--allow":
			if value == "" {
				os.write_string(os.stderr, USAGE)
				return 2
			}
			list := value
			for hexed in strings.split_iterator(&list, ",") {
				bytes, ok := parse_hex(hexed, 32)
				if !ok {
					os.write_string(os.stderr, USAGE)
					return 2
				}
				id: zsp.Key32
				copy(id[:], bytes)
				append(&policy.spaces, id)
			}
		case "--verbose":
		case:
			os.write_string(os.stderr, USAGE)
			return 2
		}
	}
	at, ok := net.parse_endpoint(listen)
	if !ok {
		os.write_string(os.stderr, USAGE)
		return 2
	}
	config.listen = at

	stop_signals_held()
	start, starting := host.dir_starting(dir)
	if !starting {
		return 1
	}
	defer if starting {
		host.dir_started(start)
	}
	h: host.Host
	if !host.host_init(&h, config) {
		return 1
	}
	defer stop_over()
	defer host.host_destroy(&h)
	defer stop_done()
	defer if !relay {
		os.remove(in_dir(dir, "address"))
	}
	stop_on_signal(rawptr(&h))
	if !relay {
		space, _, have := read_space(dir)
		if !have {
			say(os.stderr, "no space here: create or join one first\n")
			return 1
		}
		if host.space_open(&h, space) == nil {
			say(os.stderr, "could not open the space\n")
			return 1
		}
		key, url, dialled, sound := kept_relay(dir)
		if !sound {
			return 1
		}
		if dialled {
			host.dial(&h, h.spaces[0], key, url)
		}
		policy.token = local_token(dir)
	}
	bound, _ := net.bound_endpoint(h.listener)
	address := net.endpoint_to_string(bound, context.temp_allocator)
	if !relay && (policy.token == "" || !host.save(in_dir(dir, "address"), transmute([]byte)address)) {
		say(os.stderr, "could not keep this node's address and token\n")
		return 1
	}
	host.dir_started(start)
	starting = false
	say(os.stdout, to_hex(h.device[:]), " listening on ws://", address, "\n")
	host.links_announce(&h)
	bench_start(rawptr(&h))
	ran := host.host_run(&h)
	bench_report(&h)
	return 0 if ran else 1
}

kept_relay :: proc(dir: string) -> (key: zsp.Key32, url: string, have: bool, sound: bool) {
	err: host.Govern_Error
	key, url, have, err = host.dir_relay(dir)
	#partial switch err {
	case .Failed:
		say(os.stderr, "the relay file could not be read (see README.md, on a store that will not open)\n")
		return
	case .Unsound:
		say(os.stderr, "the relay file makes no sense\n")
		return
	}
	return key, strings.clone(url) if have else "", have, true
}

local_token :: proc(dir: string) -> string {
	path := in_dir(dir, "token")
	data, read := host.read_file_said(path, context.allocator)
	switch read {
	case .Read:
		return string(data)
	case .Failed:
		say(os.stderr, "the token file could not be read: it is left as it is (see README.md, on a store that will not open)\n")
		return ""
	case .Absent:
	}
	b: [24]byte
	crypto.rand_bytes(b[:])
	token := strings.clone(to_hex(b[:]))
	made, there := host.save_new(path, transmute([]byte)token)
	if !made {
		delete(token)
		if there {
			if data, read = host.read_file_said(path, context.allocator); read == .Read {
				return string(data)
			}
		}
		return ""
	}
	return token
}
