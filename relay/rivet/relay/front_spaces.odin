package zsp_rivet

import "base:runtime"
import "core:container/queue"
import "core:crypto"
import "core:crypto/siphash"
import "core:sync"
import "core:time"

Space_Limits :: struct {
	client:  int,
	network: int,
	all:     int,
	tracked: int,
}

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
	Full,
}

@(private)
Space_Pair :: struct {
	who:   Client_Address,
	space: u64,
}

@(private)
Space_Record :: struct {
	client, network: Client_Address,
	space:           u64,
	at:              time.Tick,
	new:             bit_set[Space_Level;u8],
}

@(private)
Space_Rate :: struct {
	mutex:   sync.Mutex,
	limits:  Space_Limits,
	key:     [16]byte,
	seen:    [Space_Level]map[Space_Pair]struct {},
	counts:  [Space_Level]map[Client_Address]int,
	records: queue.Queue(Space_Record),
	told:    [Space_Refusal]time.Tick,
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
		return .None, false
	}
	new: bit_set[Space_Level;u8]
	for level in Space_Level {
		if level == .Network && is_mapped(client) {
			continue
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

@(private)
is_mapped :: proc(a: Client_Address) -> bool {
	for i in 0 ..< 10 {
		if a[i] != 0 {
			return false
		}
	}
	return a[10] == 0xff && a[11] == 0xff
}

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
