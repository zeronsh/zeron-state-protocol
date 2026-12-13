package host

import "core:crypto"
import "core:encoding/hex"
import "core:os"
import "core:strings"
import "../pipe"
import "../zsp"

Device_Key :: [64]byte

Govern_Error :: enum {
	None,
	Failed,
	No_Space,
	Space_Unreadable,
	Space_Exists,
	Roster_Unreadable,
	Keys_Unreadable,
	Local,
	Not_Member,
	Not_Admin,
	No_Scope,
	No_Member,
	Owner_Kept,
	Not_Owner,
	Bad_Key,
	Bad_Subject,
	Serial_Exhausted,
	Too_Large,
	Unsound,
	Bad_Url,
	Clock_Unknown,
	Changed,
	Later_Kept,
	Not_Taken,
	No_Answer,
	Running,
	Partial,
	Behind,
	Storage,
	Relay,
	No_Change,
}

Change :: union {
	Add_Scope,
	Admit,
	Revoke,
	Set_Subject,
	Set_Admin,
	Add_Owner,
	Add_Relay,
}

Add_Scope :: struct {
	signed: bool,
}

Admit :: struct {
	key:    Device_Key,
	scope:  zsp.Scope,
	rights: zsp.Rights,
}

Revoke :: struct {
	device: zsp.Key32,
	scope:  zsp.Scope,
}

Set_Subject :: struct {
	device:  zsp.Key32,
	subject: string,
}

Set_Admin :: struct {
	key: Device_Key,
	on:  bool,
}

Add_Owner :: struct {
	key: Device_Key,
}

Add_Relay :: struct {
	key: zsp.Key32,
	url: string,
}

device_key :: proc(h: ^Host) -> Device_Key {
	return key_of(h.secret)
}

@(require_results)
dir_device_key :: proc(dir: string) -> (key: Device_Key, ok: bool) {
	secret := device_secret(dir) or_return
	defer crypto.zero_explicit(&secret, size_of(secret))
	return key_of(secret), true
}

@(private)
key_of :: proc(secret: zsp.Key32) -> (key: Device_Key) {
	k: zsp.Keyring
	zsp.keyring_init(&k, secret)
	defer zsp.keyring_destroy(&k)
	copy(key[:32], k.device[:])
	copy(key[32:], k.signer[:])
	return
}

space_create :: proc(h: ^Host) -> (s: ^Space, err: Govern_Error) {
	if h.relay {
		return nil, .Relay
	}
	space, roster := first_roster(h.secret) or_return
	name := string(hex.encode(space[:], context.temp_allocator))
	dir := file_in(h.dir, name)
	{
		store, held := dir_hold(dir)
		if !held {
			return nil, .Failed
		}
		defer dir_unlock(store)
		if _, kept := roster_keep(dir, space, roster); !kept {
			return nil, .Storage
		}
	}
	if s = space_open(h, space); s == nil {
		_ = os.remove_all(dir)
		return nil, .Failed
	}
	return s, .None
}

dir_create :: proc(dir: string) -> (space: zsp.Key32, err: Govern_Error) {
	held, ok := dir_hold_while(dir)
	if !ok {
		return space, .Failed
	}
	defer dir_let_go(held)
	secret, have := device_secret(dir, true)
	defer crypto.zero_explicit(&secret, size_of(secret))
	if !have {
		return space, .Failed
	}
	switch file_there(file_in(dir, "space")) {
	case .Read:
		return space, .Space_Exists
	case .Failed:
		return space, .Space_Unreadable
	case .Absent:
	}
	roster: []byte
	space, roster = first_roster(secret) or_return
	name := string(hex.encode(space[:], context.temp_allocator))
	store, made := dir_hold(file_in(dir, name))
	if !made {
		return space, .Failed
	}
	defer dir_unlock(store)
	if !save(file_in(file_in(dir, name), "roster"), roster) || !save(file_in(dir, "space"), transmute([]byte)name) {
		return space, .Storage
	}
	_, _ = local_ensure(dir, secret)
	return space, .None
}

@(private)
first_roster :: proc(secret: zsp.Key32) -> (space: zsp.Key32, roster: []byte, err: Govern_Error) {
	root: zsp.Key32
	crypto.rand_bytes(root[:])
	defer crypto.zero_explicit(&root, size_of(root))
	space = zsp.ed25519_public(root)
	k: zsp.Keyring
	zsp.keyring_init(&k, secret)
	defer zsp.keyring_destroy(&k)
	none: zsp.Roster
	d := zsp.draft_from(&none, now_ms() << 16)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, k.device, k.signer, home, {.Read, .Write, .Call}).owner = true
	signed: bool
	if roster, signed = zsp.roster_sign(&k, root, &d, context.temp_allocator); !signed {
		return space, nil, .Failed
	}
	return space, roster, .None
}

space_govern :: proc(s: ^Space, change: Change) -> (made: zsp.Scope, err: Govern_Error) {
	n := &s.node
	switch {
	case n.local:
		return 0, .Local
	case n.failed:
		return 0, .Storage
	case n.keys == nil || !zsp.node_member(n):
		return 0, .Not_Member
	}
	n.now = now_ms()
	hexed := string(hex.encode(n.space[:], context.temp_allocator))
	roster: []byte
	roster, made = govern_sign(&s.keys, &n.roster, n.space, hexed, zsp.node_floor(n), change, &n.store) or_return
	zsp.node_adopt(n, roster)
	switch {
	case n.failed:
		return 0, .Storage
	case string(n.roster.bytes) != string(roster):
		return 0, .Not_Taken
	}
	s.host.more = true
	return made, .None
}

@(private)
govern_sign :: proc(keys: ^zsp.Keyring, roster: ^zsp.Roster, space: zsp.Key32, name: string, clock: u64, change: Change, holder: ^zsp.Store = nil, completes := false) -> (bytes: []byte, made: zsp.Scope, err: Govern_Error) {
	if !zsp.keyring_rules(keys, roster) {
		return nil, 0, .Not_Admin
	}
	d := zsp.draft_from(roster, max(now_ms() << 16, clock + 1))
	if holder != nil {
		d.held, d.spent, d.holder = zsp.store_holder, zsp.store_spender, holder
	}
	has :: proc(d: ^zsp.Draft, scope: zsp.Scope) -> bool {
		for s in d.scopes {
			if s.id == scope {
				return true
			}
		}
		return false
	}
	switch c in change {
	case Add_Scope:
		made = zsp.draft_scope(&d, {.Signed} if c.signed else {})
		for m in d.members {
			if m.owner || m.admin {
				zsp.draft_grant(&d, m.device, m.signer, made, {.Read, .Write, .Call})
			}
		}
	case Admit:
		if c.scope == 0 || !has(&d, c.scope) {
			return nil, 0, .No_Scope
		}
		device, signer := key_halves(c.key)
		zsp.draft_grant(&d, device, signer, c.scope, c.rights + {.Read})
	case Revoke:
		if m := zsp.roster_member(roster, c.device); m != nil && m.owner {
			return nil, 0, .Owner_Kept
		}
		if c.scope != 0 && !has(&d, c.scope) {
			return nil, 0, .No_Scope
		}
		zsp.draft_revoke(&d, c.device, c.scope)
	case Set_Subject:
		found := false
		for &m in d.members {
			if m.device == c.device {
				m.subject = transmute([]byte)c.subject
				found = true
				break
			}
		}
		if !found {
			return nil, 0, .No_Member
		}
	case Set_Admin:
		appoint(&d, c.key, false, c.on) or_return
	case Add_Owner:
		appoint(&d, c.key, true, true) or_return
	case Add_Relay:
		url := space_url(c.url, name)
		if !relay_url_sound(url) {
			return nil, 0, .Bad_Url
		}
		append(&d.relays, zsp.Relay{c.key, url})
	case:
		return nil, 0, .No_Change
	}
	if !completes && zsp.draft_ends_writer(&d) && (holder == nil || !zsp.store_whole(holder)) {
		return nil, 0, .Partial
	}
	fault: zsp.Sign_Fault
	bytes, fault = zsp.roster_sign_fault(keys, keys.root, &d, context.temp_allocator)
	switch fault {
	case .None:
	case .Not_Owner:
		return nil, 0, .Not_Owner
	case .Not_Admin:
		return nil, 0, .Not_Admin
	case .Bad_Key:
		return nil, 0, .Bad_Key
	case .Bad_Subject:
		return nil, 0, .Bad_Subject
	case .Serial_Exhausted:
		return nil, 0, .Serial_Exhausted
	case .Too_Large:
		return nil, 0, .Too_Large
	case .Bad_Bound:
		return nil, 0, .Unsound
	case .Behind:
		return nil, 0, .Behind
	}
	parsed, sound := zsp.roster_parse(bytes, space)
	if !sound {
		return nil, 0, .Unsound
	}
	zsp.roster_destroy(&parsed)
	return bytes, made, .None
}

@(private)
appoint :: proc(d: ^zsp.Draft, key: Device_Key, owner, yes: bool) -> Govern_Error {
	device, signer := key_halves(key)
	if yes {
		for s in d.scopes {
			rights := zsp.Rights{.Read, .Write, .Call}
			for m in d.members {
				for g in m.grants {
					if m.device == device && g.scope == s.id && g.until == 0 {
						rights += g.rights
					}
				}
			}
			zsp.draft_grant(d, device, signer, s.id, rights)
		}
	}
	for &m in d.members {
		if m.device == device {
			m.owner ||= owner
			m.admin = yes if !owner else m.admin
			return .None
		}
	}
	return .No_Member
}

@(private)
key_halves :: proc(key: Device_Key) -> (device, signer: zsp.Key32) {
	key := key
	copy(device[:], key[:32])
	copy(signer[:], key[32:])
	return
}

Running_Node :: struct {
	clock: proc(dir: string) -> u64,
	hand:  proc(dir: string, roster: []byte) -> (answered: bool),
}

dir_govern :: proc(dir: string, change: Change, running: Running_Node = {}) -> (made: zsp.Scope, err: Govern_Error) {
	start, starting := dir_starting(dir)
	if !starting {
		return 0, .Failed
	}
	lock, held, kind := dir_try(dir)
	is_running := held == .In_Use
	if is_running {
		dir_started(start)
	}
	defer if !is_running {
		dir_started(start)
	}
	defer if held == .Held {
		dir_unlock(lock)
	}
	if !is_running && held != .Held {
		hold_report(dir, held, kind)
		return 0, .Failed
	}
	space, name := dir_space(dir) or_return
	space_dir := file_in(dir, name)
	store: Dir_Lock
	if !is_running {
		have: bool
		if store, have = dir_hold(space_dir); !have {
			return 0, .Failed
		}
	}
	defer if !is_running {
		dir_unlock(store)
	}
	secret, have := device_secret(dir, held == .Held)
	defer crypto.zero_explicit(&secret, size_of(secret))
	if !have {
		return 0, .Failed
	}
	keys: zsp.Keyring
	zsp.keyring_init(&keys, secret)
	defer zsp.keyring_destroy(&keys)
	data, read := read_file(file_in(space_dir, "roster"), context.temp_allocator)
	roster: zsp.Roster
	if read {
		roster, read = zsp.roster_parse(data, space)
	}
	if !read {
		return 0, .Roster_Unreadable
	}
	defer zsp.roster_destroy(&roster)
	switch kept, have_keys := read_file_said(file_in(space_dir, "keys"), context.temp_allocator); have_keys {
	case .Read:
		zsp.keyring_load(&keys, kept)
	case .Failed:
		return 0, .Keys_Unreadable
	case .Absent:
	}
	if !zsp.roster_unwrap(&keys, &roster) {
		return 0, .Not_Member
	}
	if !zsp.keyring_rules(&keys, &roster) {
		return 0, .Not_Admin
	}
	clock := u64(0)
	looked: zsp.Store
	holder: ^zsp.Store
	disk: File_Disk
	if is_running {
		if running.hand == nil {
			return 0, .Running
		}
		if running.clock != nil {
			clock = running.clock(dir)
		}
	} else {
		disk.look = true
		switch file_there(space_dir) {
		case .Failed:
			return 0, .Clock_Unknown
		case .Absent:
		case .Read:
			if !file_disk_open(&disk, space_dir) {
				return 0, .Clock_Unknown
			}
			looked.scope_roster = &roster
			if !zsp.store_open(&looked, file_disk(&disk)) {
				zsp.store_close(&looked)
				return 0, .Clock_Unknown
			}
			holder = &looked
			clock = looked.mine
		}
	}
	defer if holder != nil {
		zsp.store_close(&looked)
	}
	bytes: []byte
	bytes, made = govern_sign(&keys, &roster, space, name, clock, change, holder, completes = is_running) or_return
	if !is_running {
		kept, ok := roster_keep(space_dir, space, bytes, data)
		switch {
		case !ok:
			return 0, .Storage
		case !kept:
			return 0, .Changed
		}
		return made, .None
	}
	answered := running.hand(dir, bytes)
	switch {
	case roster_taken(space_dir, bytes) || roster_completed(space_dir, space, bytes):
		return made, .None
	case answered:
		return 0, .Not_Taken
	}
	return 0, .No_Answer
}

@(private)
roster_taken :: proc(space_dir: string, roster: []byte) -> bool {
	for name in ([]string{"roster", "roster.old"}) {
		if kept, read := read_file(file_in(space_dir, name), context.temp_allocator); read && string(kept) == string(roster) {
			return true
		}
	}
	return false
}

dir_space :: proc(dir: string) -> (space: zsp.Key32, name: string, err: Govern_Error) {
	data, read := read_file_said(file_in(dir, "space"), context.temp_allocator)
	switch read {
	case .Failed:
		return space, "", .Space_Unreadable
	case .Absent:
		return space, "", .No_Space
	case .Read:
	}
	name = strings.trim_space(string(data))
	bytes, ok := zsp.hex_decode(transmute([]byte)name, context.temp_allocator)
	if !ok || len(bytes) != 32 {
		return space, "", .No_Space
	}
	copy(space[:], bytes)
	return space, name, .None
}

dir_roster :: proc(dir: string) -> (roster: zsp.Roster, err: Govern_Error) {
	space, name := dir_space(dir) or_return
	data, read := read_file(file_in(file_in(dir, name), "roster"), context.temp_allocator)
	if !read {
		return roster, .Roster_Unreadable
	}
	ok: bool
	if roster, ok = zsp.roster_parse(data, space); !ok {
		return roster, .Roster_Unreadable
	}
	return roster, .None
}

dir_join :: proc(dir: string, space, relay_key: zsp.Key32, url: string) -> Govern_Error {
	space, relay_key := space, relay_key
	held, ok := dir_hold_while(dir)
	if !ok {
		return .Failed
	}
	defer dir_let_go(held)
	secret, have := device_secret(dir, true)
	defer crypto.zero_explicit(&secret, size_of(secret))
	if !have {
		return .Failed
	}
	name := string(hex.encode(space[:], context.temp_allocator))
	at := space_url(url, name)
	if !relay_url_sound(at) {
		return .Bad_Url
	}
	if !os.is_dir(file_in(dir, name)) && !dir_make(file_in(dir, name)) {
		return .Failed
	}
	line := strings.concatenate({string(hex.encode(relay_key[:], context.temp_allocator)), " ", at}, context.temp_allocator)
	if !save(file_in(dir, "space"), transmute([]byte)name) || !save(file_in(dir, "relay"), transmute([]byte)line) {
		return .Storage
	}
	_, _ = local_ensure(dir, secret)
	return .None
}

dir_peer :: proc(dir: string, roster: []byte) -> Govern_Error {
	held, ok := dir_hold_while(dir)
	if !ok {
		return .Failed
	}
	defer dir_let_go(held)
	secret, have := device_secret(dir, true)
	defer crypto.zero_explicit(&secret, size_of(secret))
	if !have {
		return .Failed
	}
	if len(roster) < 38 {
		return .Unsound
	}
	space: zsp.Key32
	copy(space[:], roster[6:])
	parsed, sound := zsp.roster_parse(roster, space)
	if !sound {
		return .Unsound
	}
	zsp.roster_destroy(&parsed)
	name := string(hex.encode(space[:], context.temp_allocator))
	store, made := dir_hold(file_in(dir, name))
	if !made {
		return .Failed
	}
	defer dir_unlock(store)
	if kept, written := roster_keep(file_in(dir, name), space, roster); !written {
		return .Storage
	} else if !kept {
		return .Later_Kept
	}
	if !save(file_in(dir, "space"), transmute([]byte)name) {
		return .Storage
	}
	_, _ = local_ensure(dir, secret)
	return .None
}

dir_relay :: proc(dir: string) -> (key: zsp.Key32, url: string, have: bool, err: Govern_Error) {
	line, read := read_file_said(file_in(dir, "relay"), context.temp_allocator)
	switch read {
	case .Absent:
		return
	case .Failed:
		return key, "", false, .Failed
	case .Read:
	}
	parts := strings.fields(string(line), context.temp_allocator)
	if len(parts) != 2 {
		return key, "", false, .Unsound
	}
	bytes, ok := zsp.hex_decode(transmute([]byte)parts[0], context.temp_allocator)
	if !ok || len(bytes) != 32 {
		return
	}
	copy(key[:], bytes)
	return key, parts[1], true, .None
}

relay_url_sound :: proc(url: string) -> bool {
	_, ok := pipe.url_parse(url)
	return ok
}

space_url :: proc(url, name: string) -> string {
	base, query := url, ""
	if i := strings.index_byte(url, '?'); i >= 0 {
		base, query = url[:i], url[i:]
	}
	return strings.concatenate({strings.trim_suffix(base, "/"), "/", name, query}, context.temp_allocator)
}

@(private)
Dir_Held :: struct {
	start: File_Lock,
	lock:  Dir_Lock,
}

@(private)
dir_hold_while :: proc(dir: string) -> (held: Dir_Held, ok: bool) {
	held.start = dir_starting(dir) or_return
	lock, locked := dir_hold(dir)
	if !locked {
		dir_started(held.start)
		return
	}
	held.lock = lock
	return held, true
}

@(private)
dir_let_go :: proc(held: Dir_Held) {
	dir_unlock(held.lock)
	dir_started(held.start)
}

@(private)
roster_completed :: proc(space_dir: string, space: zsp.Key32, bytes: []byte) -> bool {
	kept, read := read_file(file_in(space_dir, "roster"), context.temp_allocator)
	if !read {
		return false
	}
	signed, sound := zsp.roster_parse(bytes, space)
	if !sound {
		return false
	}
	defer zsp.roster_destroy(&signed)
	taken, ok := zsp.roster_parse(kept, space)
	if !ok {
		return false
	}
	defer zsp.roster_destroy(&taken)
	return zsp.roster_completes(&taken, &signed)
}
