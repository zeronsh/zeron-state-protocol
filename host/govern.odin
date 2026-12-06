package host

import "core:crypto"
import "core:encoding/hex"
import "core:os"
import "core:strings"
import "../pipe"
import "../zsp"

// Governing a space, as zspd's commands do and the web's Device does: making one, and changing who is in it and what
// each may do, by a roster this device signs as an owner or admin. Each works two ways. On a space a running host has
// open, in this process (space_*): the roster is taken by the node as one a local client hands it is, kept, and said to
// every peer at once. Or on a device's directory, as zspd keeps one (dir_*), with no node of this process running there:
// kept for the node to read when it starts, or handed to one running there in another process, by what the caller
// gives (Running_Node). Nothing here is said to anyone: what fails is said by its value, and what the host's own files
// say of themselves as they are read, through report, as every read of them says it.
//
// Nothing here is a way in of its own: a device is admitted by its key, which its own device says (device_key), and
// which whoever admits it is given however the application gives it. What each may do is SPEC.md's, and the roster
// says it, signed: an admin may change any grant, and only an owner who and whose are owners and admins.

// What a device is admitted by: its key (32 bytes, X25519) and its signer's (32, Ed25519), as `zspd key` prints them
// in hex, and as an admin is given them.
Device_Key :: [64]byte

// Why governing failed.
Govern_Error :: enum {
	None,
	Failed, // what is here could not be held, read or made, as report has said: a directory in use, a device's key
	No_Space, // the directory is of no space, or there is no space open
	Space_Unreadable, // what says which space the directory is of could not be read (see README.md, on a store that will not open)
	Space_Exists, // there is a space here already
	Roster_Unreadable, // the roster kept here cannot be read
	Keys_Unreadable, // the keys kept here cannot be read (see README.md, on a store that will not open)
	Local, // the device's local space, which has this device alone, and is never governed
	Not_Member, // this device does not belong to the space
	Not_Admin, // this device is not an admin of the space
	No_Scope, // the space has no such scope
	No_Member, // the roster names no such device
	Owner_Kept, // an owner holds the key that is the space, and nothing can take that back
	Not_Owner, // only an owner can do that, or an admin who may read every scope
	Bad_Key, // a device key no key can be wrapped for, as one of the few points of small order: no device's
	Bad_Subject, // a subject is text: UTF-8
	Serial_Exhausted, // the roster has changed as often as it can until its owners or admins next change
	Too_Large, // the roster would be larger than one may be, which is sent whole
	Unsound, // the roster would not be sound: only signed scopes may have readers who do not write
	Bad_Url, // a relay's address is ws://host[:port][/path] or wss://, an IPv6 address in brackets, and nothing in it a space
	Clock_Unknown, // how late the store here is could not be told: signed behind it, a change would be taken for older
	Changed, // the roster kept here was changed meanwhile, as by another command: nothing was changed
	Later_Kept, // a later roster of the space is kept here already: nothing was changed
	Not_Taken, // the node would not take it: it has a later roster, or one this does not follow from; nothing was changed
	No_Answer, // the node running in the directory did not answer: nothing was changed
	Running, // a node runs in the directory, and nothing was given to hand it a roster with: nothing was changed
	Storage, // the roster could not be kept
	Relay, // a relay holds no keys, and is of no space
	No_Change, // a Change that is none of them
}

// A change to a space's roster: one of the following.
Change :: union {
	Add_Scope,
	Admit,
	Revoke,
	Set_Subject,
	Set_Admin,
	Add_Owner,
	Add_Relay,
}

// Adds a scope: what one key opens. Every owner and admin may read, write and call there, as they draw up rosters and
// so must hold every scope's keys. Signed, every cell written there is signed by its writer, and only then may it have
// readers who do not write.
Add_Scope :: struct {
	signed: bool,
}

// Grants a device a scope: to read there, always, and whatever else `rights` says. A grant it has there already is
// replaced.
Admit :: struct {
	key:    Device_Key,
	scope:  zsp.Scope,
	rights: zsp.Rights,
}

// Ends a device's grants, by its key's first half (its id): in a scope, or in every one with 0. The scope's key changes,
// so that it can read nothing written after.
Revoke :: struct {
	device: zsp.Key32,
	scope:  zsp.Scope, // 0: every one
}

// Says whose a device is, by its id: an account, a name, as you know them.
Set_Subject :: struct {
	device:  zsp.Key32,
	subject: string,
}

// Lets a device do all an owner does but make admins and owners, or no longer (`on` false). Made one, it may read, write
// and call in every scope, beside whatever it may do there already, which is never taken away by this.
Set_Admin :: struct {
	key: Device_Key,
	on:  bool,
}

// Makes a device an owner too, for good: it may read, write and call in every scope, as Set_Admin gives.
Add_Owner :: struct {
	key: Device_Key,
}

// Names a relay for the space's devices to meet at: its key, and its address, the space's place there being put after
// it, as `zspd relay` puts it.
Add_Relay :: struct {
	key: zsp.Key32,
	url: string,
}

// What an admin needs to admit this host's device: its key and its signer's.
device_key :: proc(h: ^Host) -> Device_Key {
	return key_of(h.secret)
}

// What an admin needs to admit the device whose directory this is, as `zspd key` prints it: its key made there if it
// has none, as by any node's start. False if it could not be read or made, as report has said.
@(require_results)
dir_device_key :: proc(dir: string) -> (key: Device_Key, ok: bool) {
	secret := device_secret(dir) or_return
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

// Makes a space this host's device owns, its first device, with one scope, 1, where it may read, write and call; and
// opens it, as space_open does. Its id is the space's node.space. Should it not open, as report says, nothing is left of
// it: its directory, made here and named by nobody yet, is removed, and .Failed returned.
space_create :: proc(h: ^Host) -> (s: ^Space, err: Govern_Error) {
	if h.relay {
		return nil, .Relay
	}
	space, roster := first_roster(h.secret) or_return
	name := string(hex.encode(space[:], context.temp_allocator))
	dir := file_in(h.dir, name)
	{
		store, held := dir_hold(dir) // which makes it; held while the roster is kept, as whoever keeps a store holds it
		if !held {
			return nil, .Failed
		}
		defer dir_unlock(store)
		if _, kept := roster_keep(dir, space, roster); !kept {
			return nil, .Storage
		}
	}
	if s = space_open(h, space); s == nil {
		_ = os.remove_all(dir) // a space nobody knows of, which nothing else is of
		return nil, .Failed
	}
	return s, .None
}

// Makes a space this device owns, as `zspd create` does, in the device's directory, which is then of it: and, as a node
// starting does, the device's local space beside it. Fails if the directory is of a space already, or if a node runs
// there. Returns the space's id.
dir_create :: proc(dir: string) -> (space: zsp.Key32, err: Govern_Error) {
	held, ok := dir_hold_while(dir)
	if !ok {
		return space, .Failed
	}
	defer dir_let_go(held)
	secret, have := device_secret(dir, true)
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
	store, made := dir_hold(file_in(dir, name)) // which makes it
	if !made {
		return space, .Failed
	}
	defer dir_unlock(store)
	if !save(file_in(file_in(dir, name), "roster"), roster) || !save(file_in(dir, "space"), transmute([]byte)name) {
		return space, .Storage
	}
	_, _ = local_ensure(dir, secret) // one that is not to be had is said, and the device goes on without it
	return space, .None
}

// A new space's first roster, owned by the device whose secret this is: the space's id, and the roster, of this tick.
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

// Changes the roster of a space this host has open, as this device, an owner or admin of it: signed, taken by the node
// as a roster a local client hands it is (zspd's commands hand one to zspd so), kept, and said to every peer from the
// loop's next turn. Called on the loop's thread, between turns or within a callback, as anything that speaks to the
// host is. Returns the scope made, for Add_Scope; else 0.
//
// What the roster changes follows from it before this returns, as it does when a peer brings one: callbacks may run
// within it. A revoke ends the calls it no longer allows, whose handlers are told by on_fault there and then, the call
// whose on_data this is called from among them; a handler freed in its on_fault is not to be touched once this returns.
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
	// Now, and no earlier: a node told nothing for a while has an old idea of the time, and a grant ended at that time
	// would undo what was rightly written since.
	n.now = now_ms()
	hexed := string(hex.encode(n.space[:], context.temp_allocator))
	roster: []byte
	roster, made = govern_sign(&s.keys, &n.roster, n.space, hexed, n.clock, change) or_return
	zsp.node_adopt(n, roster)
	switch {
	case n.failed:
		return 0, .Storage // and the host stops
	case string(n.roster.bytes) != string(roster):
		return 0, .Not_Taken
	}
	s.host.more = true // what it says to peers goes at once, should this be within a turn
	return made, .None
}

// Draws up a change and signs it, as these keys, the device's, unwrapped by `roster`, which it follows: no earlier than
// `clock`, which is what the store has seen. The roster made, and the scope it made, if it made one.
@(private)
govern_sign :: proc(keys: ^zsp.Keyring, roster: ^zsp.Roster, space: zsp.Key32, name: string, clock: u64, change: Change) -> (bytes: []byte, made: zsp.Scope, err: Govern_Error) {
	if !zsp.keyring_rules(keys, roster) {
		return nil, 0, .Not_Admin
	}
	d := zsp.draft_from(roster, max(now_ms() << 16, clock))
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
	}
	parsed, sound := zsp.roster_parse(bytes, space)
	if !sound {
		return nil, 0, .Unsound
	}
	zsp.roster_destroy(&parsed)
	return bytes, made, .None
}

// An admin or owner draws up rosters, and so must hold every scope's keys: to read, write and call in each, beside
// whatever it may do there already, which is never taken away by this.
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

// What a node running in a directory, in another process, is reached by, as zspd's commands reach zspd: for
// dir_govern, which hands it the roster rather than keeping one beside it.
Running_Node :: struct {
	// What it thinks the time is: no earlier than anything it has seen. 0 if it did not say.
	clock: proc(dir: string) -> u64,
	// Hands it a roster: whether it answered, having read it, whether or not it took it.
	hand:  proc(dir: string, roster: []byte) -> (answered: bool),
}

// Changes the roster of the space a device's directory is of (as its `space` file says), as this device, an owner or
// admin of it, as zspd's commands do. With no node running there, it is kept there, for the node to read when it starts.
// With one running there, in another process, it is handed to that node, by `running`, which takes it, keeps it and says
// it to everyone, as it takes any; nothing is kept beside it, and with nothing to hand it over by, nothing is changed
// (.Running). Which it is, the directory's lock says (see hold.odin), not whether anything answers where a node once said
// it listens: a node that is starting is waited for until it has said where it listens, and none starts while the roster
// is kept here. Never with a host of this process running there, whose space_govern changes it. Returns the scope made,
// for Add_Scope; else 0.
dir_govern :: proc(dir: string, change: Change, running: Running_Node = {}) -> (made: zsp.Scope, err: Govern_Error) {
	start, starting := dir_starting(dir)
	if !starting {
		return 0, .Failed
	}
	lock, held, kind := dir_try(dir)
	is_running := held == .In_Use
	if is_running {
		dir_started(start) // and so it has said where it listens, and nothing changes which space it is of
	}
	defer if !is_running {
		dir_started(start) // once the roster is kept, which a node starting meanwhile waits for
	}
	defer if held == .Held {
		dir_unlock(lock)
	}
	if !is_running && held != .Held {
		hold_report(dir, held, kind)
		return 0, .Failed
	}
	// Which space this is, read only now: a command that changes it holds the directory meanwhile.
	space, name := dir_space(dir) or_return
	space_dir := file_in(dir, name)
	// With no node running, the space's own directory is held too, as whoever keeps a store there would hold it, a Node
	// device pointed at it among them: its store is looked at, and its roster kept, only by one at a time.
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
	// No earlier than anything the store has seen: as the node running here says, whose store is its alone; or as the
	// store says, nobody running it.
	clock := u64(0)
	if is_running {
		if running.hand == nil {
			return 0, .Running
		}
		if running.clock != nil {
			clock = running.clock(dir)
		}
	} else if kept, told := clock_of(space_dir); told {
		clock = kept
	} else {
		return 0, .Clock_Unknown
	}
	bytes: []byte
	bytes, made = govern_sign(&keys, &roster, space, name, clock, change) or_return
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
	// The node running here keeps what it takes, and the roster it follows, itself: kept here first, roster.old would be
	// this one by the time the node kept it, and one the node would not take would be kept in place of the one it has.
	answered := running.hand(dir, bytes)
	switch {
	case roster_taken(space_dir, bytes):
		return made, .None
	case answered:
		return 0, .Not_Taken
	}
	return 0, .No_Answer
}

// Whether the node running in a space's directory has taken a roster, as what it keeps says: it keeps one before it
// answers whoever handed it over. The one before what it keeps, if another came at once after.
@(private)
roster_taken :: proc(space_dir: string, roster: []byte) -> bool {
	for name in ([]string{"roster", "roster.old"}) {
		if kept, read := read_file(file_in(space_dir, name), context.temp_allocator); read && string(kept) == string(roster) {
			return true
		}
	}
	return false
}

// Which space a device's directory is of, as its `space` file says, which create, join and peer keep: its id, and its
// name, which is its store's directory there. .No_Space if it says none, .Space_Unreadable if it could not be read.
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

// The roster kept for the space a device's directory is of, as members are listed from: nobody's to change but by
// dir_govern, and let go of with zsp.roster_destroy. A running host's is its space's node.roster.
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

// Makes a device's directory one of a space that has admitted its device, or will: the space, and a relay to meet the
// others at, which the node dials as it starts (dir_relay). Fails while a node runs there. A running host joins by
// space_open, and dial.
dir_join :: proc(dir: string, space, relay_key: zsp.Key32, url: string) -> Govern_Error {
	space, relay_key := space, relay_key
	held, ok := dir_hold_while(dir)
	if !ok {
		return .Failed
	}
	defer dir_let_go(held)
	secret, have := device_secret(dir, true)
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
	_, _ = local_ensure(dir, secret) // one that is not to be had is said, and the device goes on without it
	return .None
}

// Makes a device's directory one of a space by its roster alone, as `zspd peer` does: one that is sound, signed for the
// space it names, and never older than one kept there already, which would undo what was done since. Fails while a node
// runs there.
dir_peer :: proc(dir: string, roster: []byte) -> Govern_Error {
	held, ok := dir_hold_while(dir)
	if !ok {
		return .Failed
	}
	defer dir_let_go(held)
	secret, have := device_secret(dir, true)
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
	store, made := dir_hold(file_in(dir, name)) // which makes it; and as whoever keeps a store there holds it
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
	_, _ = local_ensure(dir, secret) // one that is not to be had is said, and the device goes on without it
	return .None
}

// The relay a device's directory keeps its space through, as dir_join kept it: whether there is one. One that could not
// be read is not none, but .Failed, which nothing has said: gone without it, quietly, the node would keep nothing
// there, and nobody would know. A file that makes no sense is .Unsound; one whose key is not one names none, as ever.
// The address is of this tick.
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
		return // as before: a key that is not one is dialled by nobody
	}
	copy(key[:], bytes)
	return key, parts[1], true, .None
}

// Whether a relay's address is one a device can dial: said now, rather than by every device that cannot.
relay_url_sound :: proc(url: string) -> bool {
	_, ok := pipe.url_parse(url)
	return ok
}

// Where a relay keeps a space, by its name in hex. A query the relay's proxy wants stays at the end.
space_url :: proc(url, name: string) -> string {
	base, query := url, ""
	if i := strings.index_byte(url, '?'); i >= 0 {
		base, query = url[:i], url[i:]
	}
	return strings.concatenate({strings.trim_suffix(base, "/"), "/", name, query}, context.temp_allocator)
}

// A device's directory, held while a command changes what a node there keeps: which space it is of, and where it meets
// the others. A node running there is left to itself, and the command fails; none starts meanwhile, nor does another
// such command make what this one is making.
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
