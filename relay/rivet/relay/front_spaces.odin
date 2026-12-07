package zsp_rivet

import "base:runtime"
import "core:container/queue"
import "core:crypto"
import "core:crypto/siphash"
import "core:sync"
import "core:time"

/*
How fast devices make spaces' actors, held by the front. Each key a device names is a space's actor, made the first time
and destroyed if it keeps nothing, and the engine keeps a record of every actor it destroyed; keys are anyone's to make
up. So the front holds the distinct spaces connected to within a minute: from one client (an IPv4 address, or an IPv6
/64), from one IPv6 /48 (a site's, which may hold 65,536 /64s: eight times a client's), and in all. A space connected to
again within the minute counts once.

IPv4 is held per address alone: addresses are scarce, and a /24 is as often a carrier's NAT, many unrelated devices, as
one site.

What it remembers, a record for each client's first connection to a space within the minute, is held to so many
(Space_Limits.tracked), and let go of as each comes to a minute old, oldest first: a few at a time as connections come,
never all at once. Past that many, connections to spaces not already remembered are turned away until older ones go.
*/

// Distinct spaces per minute: 0 for any number.
Space_Limits :: struct {
	client:  int,
	network: int,
	all:     int,
	tracked: int, // records at once, at most: 0 for SPACES_TRACKED
}

// Records at once, at most: with the maps that find them, some 55 MiB when every one is of a client, a /48 and a space
// of its own (as measured).
SPACES_TRACKED :: 1 << 17

Space_Level :: enum u8 {
	Client,
	Network,
	All,
}

Space_Refusal :: enum u8 {
	None,
	Client,
	Network,
	All,
	Full, // too many remembered
}

@(private)
Space_Pair :: struct {
	who:   Client_Address, // the client, its /48, or none for All
	space: u64,
}

@(private)
Space_Record :: struct {
	client, network: Client_Address,
	space:           u64,
	at:              time.Tick,
	new:             bit_set[Space_Level;u8], // the levels it was the first of within the minute at
}

@(private)
Space_Rate :: struct {
	mutex:   sync.Mutex,
	limits:  Space_Limits,
	key:     [16]byte, // the hash's: spaces' ids are anyone's to choose, their hashes not
	seen:    [Space_Level]map[Space_Pair]struct {},
	counts:  [Space_Level]map[Client_Address]int,
	records: queue.Queue(Space_Record), // oldest first
	told:    [Space_Refusal]time.Tick, // when each refusal was last said
}

@(private)
space_rate_make :: proc(limits: Space_Limits) -> ^Space_Rate {
	allocator := runtime.heap_allocator()
	r := new(Space_Rate, allocator)
	r.limits = limits
	if r.limits.tracked <= 0 {
		r.limits.tracked = SPACES_TRACKED
	}
	crypto.rand_bytes(r.key[:])
	for level in Space_Level {
		r.seen[level] = make(map[Space_Pair]struct {}, allocator)
		r.counts[level] = make(map[Client_Address]int, allocator)
	}
	queue.init(&r.records, allocator = allocator)
	return r
}

@(private)
space_rate_destroy :: proc(r: ^Space_Rate) {
	for level in Space_Level {
		delete(r.seen[level])
		delete(r.counts[level])
	}
	queue.destroy(&r.records)
	free(r, runtime.heap_allocator())
}

// What turns a client's connection to a space away, if anything; and whether to say so, as is done once a minute for
// each kind. Counted, if not.
@(private)
space_admit :: proc(r: ^Space_Rate, client: Client_Address, space: string, now: time.Tick) -> (refusal: Space_Refusal, say: bool) {
	sync.mutex_lock(&r.mutex)
	defer sync.mutex_unlock(&r.mutex)
	for queue.len(r.records) > 0 {
		old := queue.front_ptr(&r.records)
		if time.tick_diff(old.at, now) < time.Minute {
			break
		}
		for level in old.new {
			who := space_who(level, old.client, old.network)
			delete_key(&r.seen[level], Space_Pair{who, old.space})
			if n := r.counts[level][who] - 1; n > 0 {
				r.counts[level][who] = n
			} else {
				delete_key(&r.counts[level], who)
			}
		}
		queue.pop_front(&r.records)
	}
	hash := siphash.sum_string_1_3(space, string(r.key[:]))
	network := network_group(client)
	if (Space_Pair{client, hash}) in r.seen[.Client] {
		return .None, false // its own again: whatever else let go of it since
	}
	new: bit_set[Space_Level;u8]
	for level in Space_Level {
		if level == .Network && is_mapped(client) {
			continue // IPv4: by address alone
		}
		if (Space_Pair{space_who(level, client, network), hash}) not_in r.seen[level] {
			new += {level}
		}
	}
	limits := [Space_Level]int {
		.Client  = r.limits.client,
		.Network = r.limits.network,
		.All     = r.limits.all,
	}
	refusals := [Space_Level]Space_Refusal {
		.Client  = .Client,
		.Network = .Network,
		.All     = .All,
	}
	for level in new {
		if limits[level] > 0 && r.counts[level][space_who(level, client, network)] >= limits[level] {
			refusal = refusals[level]
			break
		}
	}
	if refusal == .None && queue.len(r.records) >= r.limits.tracked {
		refusal = .Full
	}
	if refusal != .None {
		say = r.told[refusal] == {} || time.tick_diff(r.told[refusal], now) >= time.Minute
		if say {
			r.told[refusal] = now
		}
		return
	}
	for level in new {
		who := space_who(level, client, network)
		r.seen[level][Space_Pair{who, hash}] = {}
		r.counts[level][who] += 1
	}
	queue.push_back(&r.records, Space_Record{client, network, hash, now, new})
	return .None, false
}

@(private)
space_who :: proc(level: Space_Level, client, network: Client_Address) -> Client_Address {
	switch level {
	case .Client:
		return client
	case .Network:
		return network
	case .All:
	}
	return {}
}

// Whether an address is an IPv4 one (as Client_Address holds it, mapped).
@(private)
is_mapped :: proc(a: Client_Address) -> bool {
	for i in 0 ..< 10 {
		if a[i] != 0 {
			return false
		}
	}
	return a[10] == 0xff && a[11] == 0xff
}

// An IPv6 address's /48, a site's; an IPv4 address itself.
@(private)
network_group :: proc(a: Client_Address) -> Client_Address {
	a := a
	if !is_mapped(a) {
		for &x in a[6:] {
			x = 0
		}
	}
	return a
}
