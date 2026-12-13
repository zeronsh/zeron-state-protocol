package zsp

import "base:runtime"
import "core:crypto"
import "core:crypto/ed25519"
import "core:hash"
import "core:slice"
import "core:unicode/utf8"

MAX_ROSTER :: MAX_FRAME - 64

Right :: enum u8 {
	Read,
	Write,
	Call,
	Vouch,
}
Rights :: distinct bit_set[Right;u8]
RIGHTS_ALL :: Rights{.Read, .Write, .Call, .Vouch}

ROSTER_MAGIC :: "zsp-r2"
ROSTER_FIRST :: "zsp-r1"
SERIAL_R2 :: u64(1) << (TERM_SHIFT - 1)
MAX_BOUND :: #config(ZSP_BOUND, 64 << 10)
NEVER :: max(u64)

Grant :: struct {
	scope:  Scope,
	rights: Rights,
	until:  u64,
	held:   []Numbers,
}

Numbers :: struct {
	run:         u64,
	first, last: u32,
}

Basis :: struct {
	member: u32,
	scope:  Scope,
	rights: Rights,
}

Member :: struct {
	device:  Key32,
	signer:  Key32,
	owner:   bool,
	admin:   bool,
	subject: []byte,
	grants:  []Grant,
}

Scope_Flag :: enum u8 {
	Signed,
}
Scope_Flags :: distinct bit_set[Scope_Flag;u8]

Scope_Info :: struct {
	id:       Scope,
	flags:    Scope_Flags,
	numbered: u64,
	epoch:    u32,
	closed:   []u64,
	commits:  []Key32,
	bounded:  bool,
}

@(require_results)
epoch_void :: proc(info: ^Scope_Info, epoch: int) -> bool {
	if epoch > len(info.closed) {
		return false
	}
	return info.closed[epoch - 1] <= (info.closed[epoch - 2] if epoch > 1 else 0)
}

Relay :: struct {
	key: Key32,
	url: string,
}

Owner :: struct {
	device: Key32,
	signer: Key32,
	wrap:   []byte,
}

Roster :: struct {
	bytes:   []byte,
	space:   Key32,
	serial:  u64,
	base:    u64,
	basis:   []Basis,
	charter: []byte,
	term:    u64,
	owners:  []Owner,
	admins:  []Key32,
	scopes:  []Scope_Info,
	members: []Member,
	relays:  []Relay,
	eph:     Key32,
	wraps:   []byte,
	history: []byte,
	by:      u64,
}

Keyring :: struct {
	secret: Key32,
	device: Key32,
	seed:   Key32,
	signer: Key32,
	scopes: [dynamic]Scope_Keys,
	before: [dynamic]Scope_Keys,
	root:   Maybe(Key32),
}

Scope_Keys :: struct {
	scope:    Scope,
	list_key: Key32,
	epochs:   [dynamic]Key32,
	ids:      [dynamic]u32,
}

keyring_init :: proc(k: ^Keyring, secret: Key32) {
	k.secret = secret
	k.device = x25519_public(secret)
	k.seed = derive(secret, "zsp-sign")
	k.signer = ed25519_public(k.seed)
}

keyring_destroy :: proc(k: ^Keyring) {
	keyring_forget(k)
	keyring_clear(k)
	delete(k.scopes)
	crypto.zero_explicit(k, size_of(Keyring))
}

@(private)
keyring_copy :: proc(k: ^Keyring) -> (c: Keyring) {
	c = {secret = k.secret, device = k.device, seed = k.seed, signer = k.signer, root = k.root}
	for &s in k.scopes {
		x := Scope_Keys{scope = s.scope, list_key = s.list_key}
		append(&x.epochs, ..s.epochs[:])
		append(&x.ids, ..s.ids[:])
		keys_append(&c.scopes, x)
		crypto.zero_explicit(&x.list_key, size_of(x.list_key))
	}
	return
}

scope_keys_index :: proc(k: ^Scope_Keys) {
	resize(&k.ids, len(k.epochs))
	for &e, i in k.epochs {
		k.ids[i] = key_id(key_commit(e))
	}
}

@(private)
keyring_forget :: proc(k: ^Keyring) {
	old := Keyring{scopes = k.before}
	k.before = {}
	keyring_clear(&old)
	delete(old.scopes)
}

@(private)
keyring_clear :: proc(k: ^Keyring) {
	for &s in k.scopes {
		if cap(s.epochs) > 0 {
			crypto.zero_explicit(raw_data(s.epochs), cap(s.epochs) * size_of(Key32))
		}
		crypto.zero_explicit(&s.list_key, size_of(s.list_key))
		delete(s.epochs)
		delete(s.ids)
	}
	clear(&k.scopes)
}

@(private)
keys_append :: proc(scopes: ^[dynamic]Scope_Keys, s: Scope_Keys) {
	if len(scopes) == cap(scopes) {
		allocator := scopes.allocator if scopes.allocator.procedure != nil else context.allocator
		grown := make([dynamic]Scope_Keys, 0, max(4, 2 * cap(scopes)), allocator)
		append(&grown, ..scopes[:])
		if cap(scopes) > 0 {
			crypto.zero_explicit(raw_data(scopes^), cap(scopes) * size_of(Scope_Keys))
		}
		delete(scopes^)
		scopes^ = grown
	}
	append(scopes, s)
}

@(require_results)
keyring_scope :: proc(k: ^Keyring, scope: Scope) -> ^Scope_Keys {
	for &s in k.scopes {
		if s.scope == scope {
			return &s
		}
	}
	return nil
}

@(require_results)
ed25519_public :: proc(seed: Key32) -> (public: Key32) {
	seed := seed
	defer crypto.zero_explicit(&seed, size_of(seed))
	sk: ed25519.Private_Key
	if ed25519.private_key_set_bytes(&sk, seed[:]) {
		ed25519.private_key_public_bytes(&sk, public[:])
	}
	ed25519.private_key_clear(&sk)
	return
}

@(require_results)
ed25519_verify :: proc(public: Key32, msg, sig: []byte) -> bool {
	public := public
	pk: ed25519.Public_Key
	ed25519.public_key_set_bytes(&pk, public[:]) or_return
	return ed25519.verify(&pk, msg, sig)
}

@(require_results)
roster_claims :: proc(bytes: []byte, space: Key32) -> (serial: u64, ok: bool) {
	rd := Reader{buf = bytes}
	magic := string(read_take(&rd, 6))
	if (magic != ROSTER_MAGIC && magic != ROSTER_FIRST) || read_key32(&rd) != space {
		return
	}
	_ = read_bytes(&rd)
	serial = read_varint(&rd)
	return serial, !rd.bad && (serial & SERIAL_R2 != 0) == (magic == ROSTER_MAGIC)
}

Lineage :: struct {
	serial, base: u64,
}

@(require_results)
roster_lineage :: proc(bytes: []byte, space: Key32) -> (l: Lineage, ok: bool) {
	rd := Reader{buf = bytes}
	magic := string(read_take(&rd, 6))
	if (magic != ROSTER_MAGIC && magic != ROSTER_FIRST) || read_key32(&rd) != space {
		return
	}
	_ = read_bytes(&rd)
	l.serial = read_varint(&rd)
	if magic == ROSTER_MAGIC {
		l.base = read_varint(&rd)
	} else {
		l.base = serial_count(l.serial)
	}
	return l, !rd.bad && l.base <= FIRST_COUNT_MOST && (l.serial & SERIAL_R2 != 0) == (magic == ROSTER_MAGIC)
}

@(require_results)
roster_lineage_of :: proc(r: ^Roster) -> Lineage {
	return {r.serial, r.base}
}

@(require_results)
serial_term :: proc "contextless" (serial: u64) -> u64 {
	return serial >> TERM_SHIFT
}

@(private, thread_local)
roster_work: struct {
	steps, verified, compared: int,
}

@(require_results)
roster_parse :: proc(bytes: []byte, space: Key32, held: ^Roster = nil) -> (r: Roster, ok: bool) {
	ok = roster_read(&r, bytes, space, held)
	if !ok {
		roster_destroy(&r)
	}
	return
}

@(private)
roster_read :: proc(r: ^Roster, bytes: []byte, space: Key32, held: ^Roster) -> (ok: bool) {
	if len(bytes) < 64 || len(bytes) > MAX_ROSTER {
		return
	}
	r.bytes = slice.clone(bytes)
	body, sig := r.bytes[:len(bytes) - 64], r.bytes[len(bytes) - 64:]
	rd := Reader{buf = r.bytes[:len(body)]}
	magic := string(read_take(&rd, 6))
	first := magic == ROSTER_FIRST
	if (!first && magic != ROSTER_MAGIC) || read_key32(&rd) != space {
		return
	}
	r.space = space
	charter := read_bytes(&rd)
	charter_parse(r, charter, held != nil && held.charter != nil && string(held.charter) == string(charter)) or_return
	r.serial = read_varint(&rd)
	r.base = serial_count(r.serial) if first else read_varint(&rd)
	if rd.bad || r.base > FIRST_COUNT_MOST || serial_term(r.serial) != r.term || (r.serial & SERIAL_R2 == 0) != first || (first && held != nil && held.serial & SERIAL_R2 != 0) {
		return
	}
	if !first {
		r.basis = make([]Basis, read_count(&rd, 3))
		for &b, i in r.basis {
			member, scope := read_varint(&rd), read_varint(&rd)
			bits := read_u8(&rd)
			b = {u32(member), Scope(scope), transmute(Rights)bits}
			if rd.bad || member > u64(max(u32)) || scope == 0 || scope > u64(max(Scope)) || .Read not_in b.rights || bits & ~transmute(u8)RIGHTS_ALL != 0 || (i > 0 && !basis_less(r.basis[i - 1], b)) {
				return
			}
		}
	}
	history, wraps := 0, 0
	bounds := make([dynamic]Bound_At, context.temp_allocator)

	r.scopes = make([]Scope_Info, read_count(&rd, 35))
	last: Scope
	for &s in r.scopes {
		when ODIN_TEST {
			roster_work.steps += 1
		}
		s.id = Scope(read_varint(&rd))
		s.flags = transmute(Scope_Flags)read_u8(&rd)
		s.numbered = NEVER if first else read_varint(&rd)
		if .Signed not_in s.flags && s.numbered != NEVER && s.numbered != 0 {
			return
		}
		epoch := read_varint(&rd)
		if rd.bad || s.id <= last || s.id == max(Scope) || epoch == 0 || epoch > u64(len(rd.buf) - rd.pos + 1) / 33 {
			return
		}
		s.epoch = u32(epoch)
		s.closed = make([]u64, s.epoch - 1)
		for &c, i in s.closed {
			when ODIN_TEST {
				roster_work.steps += 1
			}
			c = read_varint(&rd)
			if i > 0 && c < s.closed[i - 1] {
				return
			}
		}
		if int(s.epoch) > (len(rd.buf) - rd.pos) / 32 {
			return
		}
		s.commits = make([]Key32, s.epoch)
		for &c in s.commits {
			when ODIN_TEST {
				roster_work.steps += 1
			}
			c = read_key32(&rd)
		}
		last = s.id
		history += int(s.epoch - 1)
	}
	r.members = make([]Member, read_count(&rd, 66))
	for &m in r.members {
		when ODIN_TEST {
			roster_work.steps += 1
		}
		m.device = read_key32(&rd)
		m.signer = read_key32(&rd)
		if !x25519_sound(m.device) {
			return
		}
		m.admin = slice.contains(r.admins, m.signer)
		for &o in r.owners {
			when ODIN_TEST {
				roster_work.steps += 1
			}
			if (o.device == m.device) != (o.signer == m.signer) {
				return
			}
			m.owner ||= o.device == m.device
		}
		m.subject = read_bytes(&rd)
		m.grants = make([]Grant, read_count(&rd, 3))
		for &g in m.grants {
			when ODIN_TEST {
				roster_work.steps += 1
			}
			g.scope = Scope(read_varint(&rd))
			bits := read_u8(&rd)
			g.rights = transmute(Rights)bits
			g.until = read_varint(&rd)
			info := roster_scope(r, g.scope)
			if rd.bad || info == nil || .Read not_in g.rights || bits & ~transmute(u8)RIGHTS_ALL != 0 {
				return
			}
			if !first {
				from := rd.pos
				runs := read_count(&rd, 10)
				if runs > 0 && (g.until == 0 || .Write not_in g.rights || .Signed not_in info.flags) {
					return
				}
				if !held_read(&rd, runs, nil) {
					return
				}
				if runs > 0 {
					append(&bounds, Bound_At{&g, from})
					info.bounded = true
				}
			}
			if .Write not_in g.rights && .Signed not_in info.flags {
				return
			}
			wraps += 1 if g.until == 0 else 0
		}
		for g in m.grants {
			if g.until != 0 && .Write in g.rights && .Write not_in member_rights(&m, g.scope) {
				if info := roster_scope(r, g.scope); info != nil && .Signed in info.flags {
					info.bounded = true
				}
			}
		}
	}
	if n := len(r.basis); n > 0 && int(r.basis[n - 1].member) >= len(r.members) {
		return
	}
	r.relays = make([]Relay, read_count(&rd, 33))
	for &l in r.relays {
		when ODIN_TEST {
			roster_work.steps += 1
		}
		l.key = read_key32(&rd)
		l.url = string(read_bytes(&rd))
	}
	r.eph = read_key32(&rd)
	if !x25519_sound(r.eph) {
		return
	}
	r.wraps = read_take(&rd, 48 * wraps)
	r.history = read_take(&rd, 48 * history)
	by := read_varint(&rd)
	if !read_done(&rd) || by > u64(len(r.admins)) {
		return
	}
	r.by = by
	when ODIN_TEST {
		roster_work.verified += 1
	}
	if !ed25519_verify(space if by == 0 else r.admins[by - 1], body, sig) {
		return
	}
	for b in bounds {
		at := Reader{buf = rd.buf, pos = b.from}
		runs := read_count(&at, 10)
		held := make([dynamic]Numbers, 0, runs)
		_ = held_read(&at, runs, &held)
		b.grant.held = held[:]
	}
	ok = roster_sound(r)
	return
}

@(private)
Bound_At :: struct {
	grant: ^Grant,
	from:  int,
}

@(private, require_results)
held_read :: proc(rd: ^Reader, runs: int, held: ^[dynamic]Numbers) -> bool {
	prior := u64(0)
	for _ in 0 ..< runs {
		run := read_u64(rd)
		ranges := read_count(rd, 2)
		if rd.bad || run <= prior || ranges == 0 {
			return false
		}
		prior = run
		next := u64(1)
		for _ in 0 ..< ranges {
			when ODIN_TEST {
				roster_work.steps += 1
			}
			skip, count := read_varint(rd), read_varint(rd)
			top := u64(max(u32))
			if rd.bad || count == 0 || skip > top || next + skip > top || count - 1 > top - next - skip {
				return false
			}
			first := next + skip
			last := first + count - 1
			if held != nil {
				append(held, Numbers{run, u32(first), u32(last)})
			}
			next = last + 2
		}
	}
	return true
}

@(private)
roster_sound :: proc(r: ^Roster) -> bool {
	when ODIN_TEST {
		roster_work.compared += 1
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	less :: proc(a, b: Key32) -> bool {
		a, b := a, b
		return string(a[:]) < string(b[:])
	}
	for s in r.scopes {
		ids := make([]u32, len(s.commits), context.temp_allocator)
		for c, i in s.commits {
			ids[i] = key_id(c)
		}
		slice.sort(ids)
		for i in 1 ..< len(ids) {
			if ids[i] == ids[i - 1] {
				return false
			}
		}
	}
	keys := make([]Key32, len(r.members), context.temp_allocator)
	for which in 0 ..< 2 {
		for m, i in r.members {
			keys[i] = m.device if which == 0 else m.signer
		}
		slice.sort_by(keys, less)
		for i in 1 ..< len(keys) {
			if keys[i] == keys[i - 1] {
				return false
			}
		}
	}
	scopes := make([dynamic]Scope, context.temp_allocator)
	for m in r.members {
		clear(&scopes)
		for g in m.grants {
			if g.until == 0 {
				append(&scopes, g.scope)
			}
		}
		slice.sort(scopes[:])
		for i in 1 ..< len(scopes) {
			if scopes[i] == scopes[i - 1] {
				return false
			}
		}
	}
	for &o in r.owners {
		m := roster_member(r, o.device)
		if m == nil {
			return false
		}
		everywhere := 0
		for g in m.grants {
			everywhere += 1 if g.until == 0 && g.rights & {.Read, .Write} == {.Read, .Write} else 0
		}
		if everywhere != len(r.scopes) {
			return false
		}
	}
	return true
}

@(private)
charter_parse :: proc(r: ^Roster, bytes: []byte, proven: bool) -> bool {
	if len(bytes) < 64 {
		return false
	}
	body, sig := bytes[:len(bytes) - 64], bytes[len(bytes) - 64:]
	when ODIN_TEST {
		roster_work.verified += 0 if proven else 1
	}
	if !proven && !ed25519_verify(r.space, charter_signed(r.space, body), sig) {
		return false
	}
	rd := Reader{buf = body}
	r.charter = bytes
	r.term = read_varint(&rd)
	sound := x25519_sound(read_key32(&rd))
	r.owners = make([]Owner, read_count(&rd, 112))
	for &o in r.owners {
		o.device = read_key32(&rd)
		o.signer = read_key32(&rd)
		o.wrap = read_take(&rd, 48)
		sound &&= x25519_sound(o.device)
	}
	r.admins = make([]Key32, read_count(&rd, 32))
	for &a in r.admins {
		a = read_key32(&rd)
	}
	return read_done(&rd) && r.term > 0 && sound
}

@(private)
charter_signed :: proc(space: Key32, body: []byte) -> []byte {
	space := space
	m := make([dynamic]byte, context.temp_allocator)
	append(&m, "zsp-charter")
	append(&m, ..space[:])
	append(&m, ..body)
	return m[:]
}

TERM_SHIFT :: 44
FIRST_COUNT_SHIFT :: 20
COUNT_SHIFT :: 16
COUNT_MOST :: u64(1) << (TERM_SHIFT - 1 - COUNT_SHIFT) - 1
FIRST_COUNT_MOST :: u64(1) << (TERM_SHIFT - 1 - FIRST_COUNT_SHIFT) - 1

@(require_results)
serial_count :: proc "contextless" (serial: u64) -> u64 {
	if serial & SERIAL_R2 != 0 {
		return serial >> COUNT_SHIFT & COUNT_MOST
	}
	return serial >> FIRST_COUNT_SHIFT & FIRST_COUNT_MOST
}

@(require_results)
lineage_follows :: proc "contextless" (held, l: Lineage) -> bool {
	if l.serial <= held.serial || (held.serial & SERIAL_R2 != 0 && l.serial & SERIAL_R2 == 0) {
		return false
	}
	return held.serial & SERIAL_R2 != 0 || l.serial & SERIAL_R2 == 0 || serial_term(l.serial) != serial_term(held.serial) || l.base >= held.base
}

@(require_results)
lineage_newer :: proc "contextless" (held, l: Lineage) -> bool {
	if serial_term(l.serial) != serial_term(held.serial) {
		return serial_term(l.serial) > serial_term(held.serial) && l.serial & SERIAL_R2 == 0 && held.serial & SERIAL_R2 != 0
	}
	return l.base > held.base && !lineage_follows(held, l)
}

@(require_results)
lineage_apart :: proc "contextless" (held, l: Lineage) -> bool {
	return held.serial != 0 && held.serial & SERIAL_R2 == 0 && l.serial & SERIAL_R2 != 0 && serial_term(l.serial) == serial_term(held.serial) && l.base < held.base
}

@(require_results)
lineage_kept :: proc "contextless" (held, l: Lineage) -> bool {
	return lineage_newer(held, l) || lineage_apart(held, l)
}

@(private)
serial_next :: proc(d: ^Draft, term: u64) -> (serial, base: u64, ok: bool) {
	last := d.last
	salt: [4]byte
	draft_random(d, salt[:])
	count: u64
	if serial_term(last) == term {
		base = d.base
		count = serial_count(last) if last & SERIAL_R2 != 0 else 0
	}
	base = max(base, d.absorb)
	count += 1
	serial = term << TERM_SHIFT | SERIAL_R2 | count << COUNT_SHIFT | u64(get_u32(salt[:])) >> (32 - COUNT_SHIFT)
	return serial, base, term > 0 && term < 1 << (64 - TERM_SHIFT) && count <= COUNT_MOST && base <= FIRST_COUNT_MOST
}

roster_destroy :: proc(r: ^Roster) {
	for m in r.members {
		for g in m.grants {
			delete(g.held)
		}
		delete(m.grants)
	}
	for s in r.scopes {
		delete(s.closed)
		delete(s.commits)
	}
	delete(r.bytes)
	delete(r.scopes)
	delete(r.members)
	delete(r.basis)
	delete(r.relays)
	delete(r.owners)
	delete(r.admins)
	r^ = {}
}

@(require_results)
roster_scope :: proc(r: ^Roster, scope: Scope) -> ^Scope_Info {
	if len(r.scopes) <= 8 {
		for &s in r.scopes {
			when ODIN_TEST {
				roster_work.steps += 1
			}
			if s.id == scope {
				return &s
			}
		}
		return nil
	}
	lo, hi := 0, len(r.scopes)
	for lo < hi {
		when ODIN_TEST {
			roster_work.steps += 1
		}
		mid := (lo + hi) / 2
		if r.scopes[mid].id < scope {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return &r.scopes[lo] if lo < len(r.scopes) && r.scopes[lo].id == scope else nil
}

@(require_results)
member_name :: proc(m: ^Member) -> u64 {
	h := hash.fnv64a(m.subject, hash.fnv64a(m.device[:]))
	for g in m.grants {
		if .Vouch in g.rights {
			h = (h * 31 + u64(g.scope)) * 31 + g.until
		}
	}
	return h
}

@(require_results)
roster_member :: proc(r: ^Roster, device: Key32) -> ^Member {
	for &m in r.members {
		if m.device == device {
			return &m
		}
	}
	return nil
}

@(private, require_results)
roster_extends :: proc(old, new: ^Roster) -> bool {
	for &was in old.scopes {
		info := roster_scope(new, was.id)
		if info == nil || info.flags != was.flags || len(info.commits) < len(was.commits) || (was.numbered != NEVER && info.numbered != was.numbered) {
			return false
		}
		for c, i in was.commits {
			if info.commits[i] != c {
				return false
			}
		}
		for c, i in was.closed {
			if info.closed[i] != c {
				return false
			}
		}
	}
	if len(new.members) < len(old.members) {
		return false
	}
	for &was, i in old.members {
		m := &new.members[i]
		if m.device != was.device || m.signer != was.signer || len(m.grants) < len(was.grants) {
			return false
		}
		for g, j in was.grants {
			now := m.grants[j]
			info := roster_scope(old, g.scope)
			kept := Rights{.Read, .Write, .Vouch} if info != nil && .Signed in info.flags else Rights{.Read, .Write}
			if now.scope != g.scope || (now.until != g.until && g.until != 0) || (g.rights - now.rights) & kept != {} {
				return false
			}
			if g.until != 0 && !slice.equal(now.held, g.held) && (len(now.held) > 0 || !bound_replaced(m, j)) {
				return false
			}
		}
	}
	return true
}

@(private, require_results)
bound_replaced :: proc(m: ^Member, at: int) -> bool {
	g := m.grants[at]
	for h, i in m.grants {
		if i > at && h.scope == g.scope && h.until != 0 && h.until >= g.until && .Write in h.rights {
			return true
		}
	}
	return false
}

@(require_results)
member_rights :: proc(m: ^Member, scope: Scope) -> Rights {
	for g in m.grants {
		if g.scope == scope && g.until == 0 {
			return g.rights
		}
	}
	return {}
}

@(require_results)
member_active :: proc(m: ^Member) -> bool {
	if m.owner || m.admin {
		return true
	}
	for g in m.grants {
		if g.until == 0 {
			return true
		}
	}
	return false
}

Draft :: struct {
	last:    u64,
	base:    u64,
	absorb:  u64,
	space:   Key32,
	charter: []byte,
	term:    u64,
	owners:  []Owner,
	admins:  []Key32,
	now:     u64,
	random:  proc(into: []byte),
	scopes:  [dynamic]Draft_Scope,
	members: [dynamic]Member,
	relays:  [dynamic]Relay,
	ending:  [dynamic]Ending,
	basis:   []Basis,
	held:    proc(data: rawptr, scope: Scope, author, until: u64, allocator: runtime.Allocator) -> []Numbers,
	spent:   proc(data: rawptr, scope: Scope, author, until: u64, allocator: runtime.Allocator) -> []Numbers,
	holder:  rawptr,
}

Ending :: struct {
	device: Key32,
	scope:  Scope,
}

Draft_Scope :: struct {
	id:       Scope,
	flags:    Scope_Flags,
	numbered: u64,
	rotate:   bool,
	closed:   []u64,
	commits:  []Key32,
	known:    bool,
	keys:     []Key32,
}

@(require_results)
draft_from :: proc(r: ^Roster, now: u64, allocator := context.temp_allocator) -> (d: Draft) {
	d.space, d.last, d.base, d.charter, d.term, d.owners, d.admins = r.space, r.serial, r.base, r.charter, r.term, r.owners, r.admins
	d.now = max(now, 1)
	d.scopes = make([dynamic]Draft_Scope, allocator)
	d.members = make([dynamic]Member, allocator)
	d.relays = make([dynamic]Relay, allocator)
	d.ending = make([dynamic]Ending, allocator)
	d.basis = roster_basis(r, allocator)
	for s in r.scopes {
		append(&d.scopes, Draft_Scope{id = s.id, flags = s.flags, numbered = s.numbered, closed = s.closed, commits = s.commits, known = true})
	}
	for m in r.members {
		m := m
		m.grants = slice.clone(m.grants, allocator)
		append(&d.members, m)
	}
	for o in r.owners {
		if roster_member(r, o.device) == nil {
			append(&d.members, Member{device = o.device, signer = o.signer, owner = true})
		}
	}
	append(&d.relays, ..r.relays)
	return
}

@(require_results)
roster_signed_by :: proc(r: ^Roster, k: ^Keyring) -> bool {
	if r.by == 0 {
		root, rooted := k.root.?
		return rooted && ed25519_public(root) == r.space
	}
	return r.by <= u64(len(r.admins)) && r.admins[r.by - 1] == k.signer
}

@(require_results)
roster_completes :: proc(r, signed: ^Roster) -> bool {
	if r.serial <= signed.serial || len(r.scopes) != len(signed.scopes) || len(r.members) != len(signed.members) || string(r.charter) != string(signed.charter) {
		return false
	}
	for s, i in signed.scopes {
		t := r.scopes[i]
		if s.id != t.id || s.flags != t.flags || s.epoch != t.epoch || s.numbered != t.numbered {
			return false
		}
	}
	for m, i in signed.members {
		o := r.members[i]
		if m.device != o.device || string(m.subject) != string(o.subject) || len(m.grants) != len(o.grants) {
			return false
		}
		for g, j in m.grants {
			h := o.grants[j]
			if g.scope != h.scope || g.rights != h.rights || (g.until == 0) != (h.until == 0) {
				return false
			}
			if len(g.held) > 0 && !slice.equal(g.held, h.held) && (len(h.held) > 0 || !bound_replaced(&o, j)) {
				return false
			}
		}
	}
	return true
}

draft_scope :: proc(d: ^Draft, flags: Scope_Flags = {}) -> (id: Scope) {
	for s in d.scopes {
		id = max(id, s.id)
	}
	id += 1
	append(&d.scopes, Draft_Scope{id = id, flags = flags})
	for m in d.members {
		if m.owner || m.admin {
			draft_grant(d, m.device, m.signer, id, {.Read, .Write})
		}
	}
	return
}

draft_grant :: proc(d: ^Draft, device, signer: Key32, scope: Scope, rights: Rights, allocator := context.temp_allocator) -> ^Member {
	m: ^Member
	for &x in d.members {
		if x.device == device {
			m = &x
		}
	}
	if m == nil {
		append(&d.members, Member{device = device, signer = signer})
		m = &d.members[len(d.members) - 1]
	}
	rights := rights
	if m.owner {
		rights += {.Read, .Write}
	}
	for &g in m.grants {
		if g.scope != scope || g.until != 0 {
			continue
		}
		if card((g.rights & {.Write, .Vouch}) - rights) > 0 && (.Write not_in rights || draft_signed(d, scope)) {
			g.until = d.now
			append(&d.ending, Ending{device, scope})
			break
		}
		g.rights = rights + {.Read}
		return m
	}
	grants := make([dynamic]Grant, 0, len(m.grants) + 1, allocator)
	append(&grants, ..m.grants)
	append(&grants, Grant{scope, rights + {.Read}, 0, nil})
	m.grants = grants[:]
	return m
}

@(private)
draft_held :: proc(d: ^Draft) -> (held: map[[2]int][]Numbers, behind: bool) {
	held = make(map[[2]int][]Numbers, context.temp_allocator)
	if d.held == nil {
		return
	}
	for e in d.ending {
		for &m, mi in d.members {
			if m.device != e.device || .Write in member_rights(&m, e.scope) || !draft_signed(d, e.scope) {
				continue
			}
			for g, gi in m.grants {
				if g.scope != e.scope || g.until != d.now || .Write not_in g.rights || len(g.held) > 0 || ([2]int{mi, gi} in held) {
					continue
				}
				live := d.held(d.holder, e.scope, u64(mi), g.until, context.temp_allocator)
				spent: []Numbers
				if d.spent != nil {
					spent = d.spent(d.holder, e.scope, u64(mi), g.until, context.temp_allocator)
				}
				for was, wi in m.grants {
					if wi < gi && was.scope == g.scope && was.until != 0 && was.until <= g.until && .Write in was.rights && len(was.held) > 0 {
						held[{mi, wi}] = nil
						behind ||= !numbers_cover(was.held, live, spent)
					}
				}
				held[{mi, gi}] = live
			}
		}
	}
	return
}

@(private, require_results)
numbers_cover :: proc(held, live, spent: []Numbers) -> bool {
	for h in held {
		for k := u64(h.first); k <= u64(h.last); k += 1 {
			n := Number{h.run, u32(k)}
			if !numbers_have(live, n) && !numbers_have(spent, n) {
				return false
			}
		}
	}
	return true
}

@(private)
draft_bounds :: proc(held: map[[2]int][]Numbers, budget: int) -> (bounds: map[[2]int][]Numbers) {
	bounds = make(map[[2]int][]Numbers, context.temp_allocator)
	for at, h in held {
		bounds[at] = bound_trim(h, budget)
	}
	return
}

@(private)
bound_trim :: proc(held: []Numbers, budget: int) -> []Numbers {
	if bound_size(held) <= budget {
		return held
	}
	order := slice.clone(held, context.temp_allocator)
	slice.stable_sort_by(order, proc(a, b: Numbers) -> bool {
		if a.last - a.first != b.last - b.first {
			return a.last - a.first > b.last - b.first
		}
		return a.run < b.run || (a.run == b.run && a.first < b.first)
	})
	kept := make([]Numbers, len(order), context.temp_allocator)
	lo, hi := 0, len(order)
	for lo < hi {
		mid := (lo + hi + 1) / 2
		copy(kept, order[:mid])
		bound_sort(kept[:mid])
		if bound_size(kept[:mid]) <= budget {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	copy(kept, order[:lo])
	bound_sort(kept[:lo])
	return kept[:lo]
}

@(private)
bound_sort :: proc(held: []Numbers) {
	slice.sort_by(held, proc(a, b: Numbers) -> bool {return a.run < b.run || (a.run == b.run && a.first < b.first)})
}

@(private)
bound_size :: proc(held: []Numbers) -> int {
	w := make([dynamic]byte, context.temp_allocator)
	defer delete(w)
	if bound_write(&w, held) != .None {
		return max(int)
	}
	return len(w)
}

@(require_results)
draft_ends_writer :: proc(d: ^Draft) -> bool {
	for e in d.ending {
		if !draft_signed(d, e.scope) {
			continue
		}
		for &m in d.members {
			if m.device != e.device || .Write in member_rights(&m, e.scope) {
				continue
			}
			for g in m.grants {
				if g.scope == e.scope && g.until == d.now && .Write in g.rights && len(g.held) == 0 {
					return true
				}
			}
		}
	}
	return false
}

@(private)
draft_signed :: proc(d: ^Draft, scope: Scope) -> bool {
	for s in d.scopes {
		if s.id == scope {
			return .Signed in s.flags
		}
	}
	return false
}

@(require_results)
draft_member :: proc(d: ^Draft, device: Key32) -> ^Member {
	for &m in d.members {
		if m.device == device {
			return &m
		}
	}
	return nil
}

draft_merge :: proc(d: ^Draft, r: ^Roster, base: []Basis) -> (changed: bool) {
	for &was, i in r.members {
		m := draft_member(d, was.device)
		if m == nil {
			changed = draft_join(d, &was) || changed
			continue
		}
		at := u32(i)
		if m.owner || (basis_active(base, at) && !member_active(m)) {
			continue
		}
		if basis_active(base, at) && !member_active(&was) {
			draft_revoke(d, m.device)
			changed = true
			continue
		}
		for b in basis_of(base, at) {
			changed = draft_settle(d, m, b.scope, b.rights, member_rights(&was, b.scope)) || changed
		}
		for g in was.grants {
			if g.until == 0 && basis_rights(base, at, g.scope) == {} {
				changed = draft_settle(d, m, g.scope, {}, g.rights) || changed
			}
		}
	}
	return
}

@(private)
draft_settle :: proc(d: ^Draft, m: ^Member, scope: Scope, before, theirs: Rights) -> bool {
	known := false
	for s in d.scopes {
		known ||= s.id == scope
	}
	had := member_rights(m, scope)
	want := (had - (before - theirs)) + (theirs - before)
	if !known || want == had {
		return false
	}
	if .Read not_in want || (!draft_signed(d, scope) && .Write not_in want) {
		if had == {} {
			return false
		}
		draft_revoke(d, m.device, scope)
		return true
	}
	draft_grant(d, m.device, m.signer, scope, want)
	if member_rights(m, scope) != want {
		draft_revoke(d, m.device, scope)
		draft_grant(d, m.device, m.signer, scope, want)
	}
	return true
}

@(private)
draft_join :: proc(d: ^Draft, was: ^Member) -> bool {
	if was.owner || !member_active(was) {
		return false
	}
	joined := false
	for g in was.grants {
		if g.until != 0 || member_rights(was, g.scope) != g.rights {
			continue
		}
		known := false
		for s in d.scopes {
			known ||= s.id == g.scope
		}
		if known && .Read in g.rights && (draft_signed(d, g.scope) || .Write in g.rights) {
			m := draft_grant(d, was.device, was.signer, g.scope, g.rights)
			if !joined {
				m.subject = slice.clone(was.subject, context.temp_allocator)
				m.admin = slice.contains(d.admins, was.signer)
			}
			joined = true
		}
	}
	return joined
}

@(require_results)
roster_basis :: proc(r: ^Roster, allocator := context.temp_allocator) -> []Basis {
	if r.serial & SERIAL_R2 != 0 {
		return slice.clone(r.basis, allocator)
	}
	out := make([dynamic]Basis, allocator)
	for &m, i in r.members {
		at := len(out)
		grants: for g in m.grants {
			if g.until != 0 {
				continue
			}
			for b in out[at:] {
				if b.scope == g.scope {
					continue grants
				}
			}
			append(&out, Basis{u32(i), g.scope, member_rights(&m, g.scope)})
		}
		slice.sort_by(out[at:], basis_less)
	}
	return out[:]
}

@(private, require_results)
basis_less :: proc(a, b: Basis) -> bool {
	return a.member < b.member || (a.member == b.member && a.scope < b.scope)
}

@(private, require_results)
basis_of :: proc(base: []Basis, member: u32) -> []Basis {
	lo, _ := slice.binary_search_by(base, member, proc(b: Basis, member: u32) -> slice.Ordering {return slice.cmp(b.member, member) if b.member != member else .Greater})
	hi := lo
	for hi < len(base) && base[hi].member == member {
		hi += 1
	}
	return base[lo:hi]
}

@(private, require_results)
basis_active :: proc(base: []Basis, member: u32) -> bool {
	return len(basis_of(base, member)) > 0
}

@(private, require_results)
basis_rights :: proc(base: []Basis, member: u32, scope: Scope) -> Rights {
	for b in basis_of(base, member) {
		if b.scope == scope {
			return b.rights
		}
	}
	return {}
}

draft_revoke :: proc(d: ^Draft, device: Key32, scope: Scope = 0) {
	for &m in d.members {
		if m.device != device || m.owner {
			continue
		}
		ended := false
		for &g in m.grants {
			if g.until != 0 || (scope != 0 && g.scope != scope) {
				continue
			}
			g.until = d.now
			ended = true
			append(&d.ending, Ending{device, g.scope})
			for &s in d.scopes {
				if s.id == g.scope {
					s.rotate = true
				}
			}
		}
		if scope == 0 || ended {
			m.admin = false
		}
	}
}

@(require_results)
keyring_rules :: proc(k: ^Keyring, r: ^Roster) -> bool {
	return k.root != nil || slice.contains(r.admins, k.signer)
}

@(require_results)
roster_sign :: proc(k: ^Keyring, root: Maybe(Key32), d: ^Draft, allocator := context.allocator) -> (bytes: []byte, ok: bool) {
	fault: Sign_Fault
	bytes, fault = roster_sign_fault(k, root, d, allocator)
	return bytes, fault == .None
}

Sign_Fault :: enum u8 {
	None,
	Not_Owner,
	Not_Admin,
	Bad_Key,
	Bad_Subject,
	Serial_Exhausted,
	Too_Large,
	Bad_Bound,
	Behind,
}

@(require_results)
roster_sign_fault :: proc(k: ^Keyring, root: Maybe(Key32), d: ^Draft, allocator := context.allocator) -> (bytes: []byte, fault: Sign_Fault) {
	seed, owner := root.?
	defer crypto.zero_explicit(&seed, size_of(seed))
	defer for &s in d.scopes {
		if len(s.keys) > 0 {
			crypto.zero_explicit(raw_data(s.keys), len(s.keys) * size_of(Key32))
		}
		s.keys = nil
	}
	for &s in d.scopes {
		if !s.known {
			continue
		}
		held := keyring_scope(k, s.id)
		keys := make([]Key32, len(s.closed) + 1, context.temp_allocator)
		if held != nil {
			copy(keys, held.epochs[:])
		}
		s.closed = slice.clone(s.closed, context.temp_allocator)
		last: u64
		for key, i in keys {
			if key != {} {
				last = s.closed[i] if i < len(s.closed) else last
				continue
			}
			if !owner {
				return nil, .Not_Owner
			}
			if i < len(s.closed) {
				s.closed[i] = last
			} else {
				closed := make([]u64, i + 1, context.temp_allocator)
				copy(closed, s.closed)
				closed[i] = last
				s.closed = closed
			}
		}
		s.keys = keys
	}
	for i in 0 ..< len(d.members) {
		if d.members[i].owner {
			for s in d.scopes {
				draft_grant(d, d.members[i].device, d.members[i].signer, s.id, member_rights(&d.members[i], s.id))
			}
		}
	}
	if !owner {
		seed = k.seed
	}
	sk: ed25519.Private_Key
	if !ed25519.private_key_set_bytes(&sk, seed[:]) {
		return nil, .Not_Admin
	}
	defer ed25519.private_key_clear(&sk)
	space, signer, eph_secret: Key32
	ed25519.private_key_public_bytes(&sk, signer[:])
	draft_random(d, eph_secret[:])
	defer crypto.zero_explicit(&eph_secret, 32)
	eph := x25519_public(eph_secret)

	charter, admins := d.charter, d.admins
	term := d.term
	if draft_recharters(d) || (owner && serial_term(d.last) == term && d.last & SERIAL_R2 != 0 && serial_count(d.last) >= COUNT_MOST) {
		if !owner {
			return nil, .Not_Owner
		}
		term += 1
		chartered: bool
		if charter, admins, chartered = charter_sign(&sk, signer, seed, d, term); !chartered {
			return nil, .Bad_Key
		}
	}
	by: u64
	if owner {
		space = signer
	} else {
		i, admin := slice.linear_search(admins, signer)
		if !admin {
			return nil, .Not_Admin
		}
		by = u64(i) + 1
		space = d.space
	}
	serial, base, numbered := serial_next(d, term)
	if !numbered {
		return nil, .Serial_Exhausted
	}

	held, behind := draft_held(d)
	if behind {
		return nil, .Behind
	}
	for budget := MAX_BOUND; ; budget /= 4 {
		bounds := draft_bounds(held, budget)
		bytes, fault = roster_write(d, &sk, eph_secret, eph, space, charter, serial, base, by, bounds, allocator)
		if fault != .Too_Large || len(bounds) == 0 || budget == 0 {
			return
		}
		delete(bytes, allocator)
	}
}

@(private)
roster_write :: proc(d: ^Draft, sk: ^ed25519.Private_Key, eph_secret, eph, space: Key32, charter: []byte, serial, base, by: u64, bounds: map[[2]int][]Numbers, allocator: runtime.Allocator) -> (bytes: []byte, fault: Sign_Fault) {
	eph_secret, eph, space := eph_secret, eph, space
	current := make([]Key32, len(d.scopes), context.temp_allocator)
	defer if len(current) > 0 {
		crypto.zero_explicit(raw_data(current), len(current) * size_of(Key32))
	}
	w := make([dynamic]byte, allocator)
	defer if fault != .None {
		delete(w)
	}
	append(&w, ROSTER_MAGIC)
	append(&w, ..space[:])
	write_bytes(&w, charter)
	write_varint(&w, serial)
	write_varint(&w, base)
	write_varint(&w, u64(len(d.basis)))
	for b in d.basis {
		write_varint(&w, u64(b.member))
		write_varint(&w, u64(b.scope))
		write_u8(&w, transmute(u8)b.rights)
	}
	write_varint(&w, u64(len(d.scopes)))
	for s, at in d.scopes {
		epochs := len(s.keys)
		if epochs == 0 || s.rotate || len(s.closed) == epochs {
			draft_random(d, current[at][:])
			epochs += 1
		} else {
			current[at] = s.keys[epochs - 1]
		}
		write_varint(&w, u64(s.id))
		write_u8(&w, transmute(u8)s.flags)
		write_varint(&w, 0 if .Signed not_in s.flags else d.now if s.numbered == NEVER else s.numbered)
		write_varint(&w, u64(epochs))
		last: u64
		for c in s.closed {
			write_varint(&w, c)
			last = c
		}
		if len(s.closed) < epochs - 1 {
			write_varint(&w, max(d.now, last + 1))
		}
		for i in 0 ..< epochs {
			commit := s.commits[i] if i < len(s.commits) else key_commit(current[at])
			append(&w, ..commit[:])
		}
	}
	write_varint(&w, u64(len(d.members)))
	for m, mi in d.members {
		if !utf8.valid_string(string(m.subject)) {
			return nil, .Bad_Subject
		}
		device, theirs := m.device, m.signer
		append(&w, ..device[:])
		append(&w, ..theirs[:])
		write_bytes(&w, m.subject)
		write_varint(&w, u64(len(m.grants)))
		for g, gi in m.grants {
			write_varint(&w, u64(g.scope))
			write_u8(&w, transmute(u8)g.rights)
			write_varint(&w, g.until)
			held := bounds[{mi, gi}] or_else g.held
			bound_write(&w, held) or_return
		}
	}
	write_varint(&w, u64(len(d.relays)))
	for l in d.relays {
		key := l.key
		append(&w, ..key[:])
		write_bytes(&w, transmute([]byte)l.url)
	}
	append(&w, ..eph[:])
	for m in d.members {
		if len(m.grants) == 0 {
			continue
		}
		wrap, wrapped := wrap_key(eph_secret, m.device, eph, m.device)
		defer crypto.zero_explicit(&wrap, size_of(wrap))
		if !wrapped {
			return nil, .Bad_Key
		}
		for g in m.grants {
			if g.until == 0 {
				none: Key32
				at := draft_scope_at(d, g.scope)
				append_sealed(&w, wrap, u64(g.scope), current[at] if at >= 0 else none)
			}
		}
	}
	for s, at in d.scopes {
		key := history_key(current[at])
		defer crypto.zero_explicit(&key, size_of(key))
		for &old, i in s.keys {
			if old != current[at] {
				append_sealed(&w, key, u64(i), old)
			}
		}
	}
	write_varint(&w, by)
	sig: [64]byte
	ed25519.sign(sk, w[:], sig[:])
	append(&w, ..sig[:])
	if len(w) > MAX_ROSTER {
		return nil, .Too_Large
	}
	return w[:], .None
}

@(private, require_results)
bound_write :: proc(w: ^[dynamic]byte, held: []Numbers) -> Sign_Fault {
	runs := 0
	for h, i in held {
		if h.run == 0 || h.first == 0 || h.last < h.first {
			return .Bad_Bound
		}
		if i > 0 && (h.run < held[i - 1].run || (h.run == held[i - 1].run && u64(h.first) < u64(held[i - 1].last) + 2)) {
			return .Bad_Bound
		}
		runs += 1 if i == 0 || h.run != held[i - 1].run else 0
	}
	write_varint(w, u64(runs))
	for i := 0; i < len(held); {
		j := i
		for j < len(held) && held[j].run == held[i].run {
			j += 1
		}
		write_u64(w, held[i].run)
		write_varint(w, u64(j - i))
		next := u64(1)
		for h in held[i:j] {
			write_varint(w, u64(h.first) - next)
			write_varint(w, u64(h.last - h.first) + 1)
			next = u64(h.last) + 2
		}
		i = j
	}
	return .None
}

@(private)
draft_scope_at :: proc(d: ^Draft, scope: Scope) -> int {
	#reverse for s, at in d.scopes {
		if s.id == scope {
			return at
		}
	}
	return -1
}

@(private)
draft_random :: proc(d: ^Draft, into: []byte) {
	if d.random != nil {
		d.random(into)
	} else {
		crypto.rand_bytes(into)
	}
}

@(private)
draft_recharters :: proc(d: ^Draft) -> bool {
	owners, admins := 0, 0
	for m in d.members {
		if m.owner {
			owners += 1
			was := false
			for o in d.owners {
				was ||= o.device == m.device
			}
			if !was {
				return true
			}
		}
		if m.admin {
			admins += 1
			if !slice.contains(d.admins, m.signer) {
				return true
			}
		}
	}
	return d.charter == nil || owners != len(d.owners) || admins != len(d.admins)
}

@(private)
charter_sign :: proc(sk: ^ed25519.Private_Key, space, root: Key32, d: ^Draft, term: u64) -> (bytes: []byte, admins: []Key32, ok: bool) {
	eph_secret: Key32
	draft_random(d, eph_secret[:])
	defer crypto.zero_explicit(&eph_secret, 32)
	eph := x25519_public(eph_secret)
	w := make([dynamic]byte, context.temp_allocator)
	list := make([dynamic]Key32, context.temp_allocator)
	write_varint(&w, term)
	append(&w, ..eph[:])
	count: u64
	for m in d.members {
		count += 1 if m.owner else 0
	}
	write_varint(&w, count)
	for m in d.members {
		if !m.owner {
			continue
		}
		device, signer := m.device, m.signer
		append(&w, ..device[:])
		append(&w, ..signer[:])
		wrap := wrap_key(eph_secret, device, eph, device) or_return
		append_sealed(&w, wrap, 0, root)
		crypto.zero_explicit(&wrap, size_of(wrap))
	}
	for m in d.members {
		if m.admin {
			append(&list, m.signer)
		}
	}
	write_varint(&w, u64(len(list)))
	for &a in list {
		append(&w, ..a[:])
	}
	sig: [64]byte
	ed25519.sign(sk, charter_signed(space, w[:]), sig[:])
	append(&w, ..sig[:])
	return w[:], list[:], true
}

@(require_results)
roster_unwrap :: proc(k: ^Keyring, r: ^Roster) -> bool {
	crypto.zero_explicit(&k.root, size_of(k.root))
	for o in r.owners {
		if o.device == k.device {
			rd := Reader{buf = r.charter}
			_ = read_varint(&rd)
			eph := read_key32(&rd)
			wrap, _ := wrap_key(k.secret, eph, eph, k.device)
			root, opened := open_key(wrap, 0, o.wrap)
			if opened {
				k.root = root
			}
			crypto.zero_explicit(&root, size_of(root))
			crypto.zero_explicit(&wrap, size_of(wrap))
		}
	}
	me := roster_member(r, k.device)
	if me == nil || !member_active(me) {
		return false
	}
	wrap, _ := wrap_key(k.secret, r.eph, r.eph, k.device)
	defer crypto.zero_explicit(&wrap, size_of(wrap))
	at := 0
	for &m in r.members {
		if &m == me {
			break
		}
		for g in m.grants {
			at += 48 if g.until == 0 else 0
		}
	}
	keyring_forget(k)
	before := k.scopes
	k.before = before
	k.scopes = {}
	for g in me.grants {
		if g.until != 0 {
			continue
		}
		wrapped := r.wraps[at:][:48]
		at += 48
		sealed := 0
		for s in r.scopes {
			if s.id != g.scope {
				sealed += 48 * int(s.epoch - 1)
				continue
			}
			keys := Scope_Keys{scope = s.id}
			resize(&keys.epochs, int(s.epoch))
			for old in before {
				if old.scope != s.id {
					continue
				}
				keys.list_key = old.list_key
				for &e, i in old.epochs {
					if i < int(s.epoch) && e != {} && key_commit(e) == s.commits[i] {
						keys.epochs[i] = e
					}
				}
			}
			last := int(s.epoch) - 1
			current, ok := open_key(wrap, u64(g.scope), wrapped)
			if ok && key_commit(current) == s.commits[last] {
				keys.epochs[last] = current
			}
			crypto.zero_explicit(&current, size_of(current))
			if keys.epochs[last] != {} {
				key := history_key(keys.epochs[last])
				for &e, i in keys.epochs[:last] {
					if e == {} {
						old, opened := open_key(key, u64(i), r.history[sealed + i * 48:][:48])
						if opened && key_commit(old) == s.commits[i] {
							e = old
						}
						crypto.zero_explicit(&old, size_of(old))
					}
				}
				crypto.zero_explicit(&key, size_of(key))
			}
			if keys.epochs[0] != {} {
				keys.list_key = derive(keys.epochs[0], "zsp-list")
			}
			scope_keys_index(&keys)
			keys_append(&k.scopes, keys)
			crypto.zero_explicit(&keys.list_key, size_of(keys.list_key))
			break
		}
	}
	return true
}

@(require_results)
keyring_save :: proc(k: ^Keyring) -> []byte {
	size := 0
	for &s in k.scopes {
		size += 20 + 32 + 32 * len(s.epochs)
	}
	w := make([dynamic]byte, 0, size, context.temp_allocator)
	for &s in k.scopes {
		write_varint(&w, u64(s.scope))
		append(&w, ..s.list_key[:])
		write_varint(&w, u64(len(s.epochs)))
		for &e in s.epochs {
			append(&w, ..e[:])
		}
	}
	iv: [24]byte
	crypto.rand_bytes(iv[:])
	out := make([dynamic]byte, context.temp_allocator)
	append(&out, ..iv[:])
	keep := derive(k.secret, "zsp-keep")
	aead_append(&out, keep, &iv, nil, w[:])
	crypto.zero_explicit(&keep, size_of(keep))
	if cap(w) > 0 {
		crypto.zero_explicit(raw_data(w), cap(w))
	}
	return out[:]
}

keyring_load :: proc(k: ^Keyring, bytes: []byte) -> bool {
	if len(bytes) < 24 {
		return false
	}
	iv: [24]byte
	copy(iv[:], bytes)
	plain := make([dynamic]byte, context.temp_allocator)
	keep := derive(k.secret, "zsp-keep")
	opened := aead_open(&plain, keep, &iv, nil, bytes[24:])
	crypto.zero_explicit(&keep, size_of(keep))
	opened or_return
	defer if cap(plain) > 0 {
		crypto.zero_explicit(raw_data(plain), cap(plain))
	}
	r := Reader{buf = plain[:]}
	for r.pos < len(r.buf) && !r.bad {
		s: Scope_Keys
		s.scope = Scope(read_varint(&r))
		s.list_key = read_key32(&r)
		epochs := read_count(&r, 32)
		s.epochs = make([dynamic]Key32, 0, epochs)
		for _ in 0 ..< epochs {
			append(&s.epochs, read_key32(&r))
		}
		scope_keys_index(&s)
		keys_append(&k.scopes, s)
		crypto.zero_explicit(&s.list_key, size_of(s.list_key))
	}
	return !r.bad
}

key_commit :: proc(key: Key32) -> Key32 {
	return derive(key, "zsp-commit")
}

@(private)
read_key32 :: proc(r: ^Reader) -> (k: Key32) {
	copy(k[:], read_take(r, 32))
	return
}
