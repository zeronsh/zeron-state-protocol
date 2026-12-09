package zsp_rivet

import "core:log"
import "core:net"
import "core:os"
import "core:strconv"
import "core:sys/posix"
import "core:thread"
import "libs:rivet"
import "libs:zsp/zsp"

front_from_env :: proc(engine: rivet.Config, key: zsp.Key32, allocator := context.allocator) -> (f: Front, problem: string) {
	at := os.get_env("FRONT", context.temp_allocator)
	listen, parsed := net.parse_endpoint(at)
	if !parsed {
		return {}, "FRONT is where the front listens, as host:port: 0.0.0.0:8787, say"
	}
	f = Front {
		listen     = listen,
		engine     = engine.endpoint,
		token      = engine.token,
		namespace  = engine.namespace,
		pool       = engine.pool,
		key        = key,
		most       = env_number("FRONT_MOST"),
		per_client = env_number("FRONT_PER_CLIENT"),
	}
	ok: bool
	f.spaces_per_minute, ok = env_per_minute("FRONT_SPACES_PER_MINUTE")
	if !ok {
		return {}, "FRONT_SPACES_PER_MINUTE is how many spaces one client may connect to within a minute: 0 for any number"
	}
	f.all_spaces_per_minute, ok = env_per_minute("FRONT_ALL_SPACES_PER_MINUTE")
	if !ok {
		return {}, "FRONT_ALL_SPACES_PER_MINUTE is how many spaces devices in all may connect to within a minute: 0 for any number"
	}
	if trusted := os.get_env("FRONT_TRUSTED", context.temp_allocator); trusted != "" {
		f.trusted, ok = parse_trusted(trusted, allocator)
		if !ok {
			return {}, "FRONT_TRUSTED is the addresses of proxies before the front, as addresses or CIDR blocks: 10.0.0.0/8,::1, say"
		}
	}
	return f, ""
}

parse_key :: proc(text: string) -> (key: zsp.Key32, ok: bool) {
	if len(text) != 64 {
		return
	}
	bytes := zsp.hex_decode(transmute([]byte)text, context.temp_allocator) or_return
	copy(key[:], bytes)
	return key, true
}

env_number :: proc(name: string) -> int {
	n, _ := strconv.parse_int(os.get_env(name, context.temp_allocator))
	return max(n, 0)
}

@(private = "file")
env_per_minute :: proc(name: string) -> (n: int, ok: bool) {
	text := os.get_env(name, context.temp_allocator)
	if text == "" {
		return 0, true
	}
	n, ok = strconv.parse_int(text, 10)
	if !ok || n < 0 {
		return 0, false
	}
	return n if n > 0 else -1, true
}

stop_signals :: proc() -> (stop: net.TCP_Socket, ok: bool) {
	STOP_ACK_MS :: 5000
	pair, made := stop_pair()
	if !made {
		log.warnf("cannot watch for SIGTERM: %s; the front takes connections until the program ends", posix.strerror(posix.errno()))
		return
	}
	set := stop_set()
	if posix.pthread_sigmask(.BLOCK, &set, nil) != .NONE {
		log.warn("cannot watch for SIGTERM; the front takes connections until the program ends")
		return
	}
	watcher := thread.create_and_start_with_poly_data(pair[1], proc(tell: posix.FD) {
		set := stop_set()
		told := false
		for {
			signal: posix.Signal
			if posix.sigwait(&set, &signal) != .NONE {
				continue
			}
			if !told {
				told = true
				one := u8(1)
				posix.write(tell, &one, 1)
				heard := posix.pollfd{fd = tell, events = {.IN}}
				if posix.poll(&heard, 1, STOP_ACK_MS) == 1 {
					posix.read(tell, &one, 1)
				}
			}
			just: posix.sigset_t
			posix.sigemptyset(&just)
			posix.sigaddset(&just, signal)
			posix.pthread_kill(posix.pthread_self(), signal)
			posix.pthread_sigmask(.UNBLOCK, &just, nil)
			posix.pthread_sigmask(.BLOCK, &just, nil)
		}
	})
	if watcher == nil {
		posix.pthread_sigmask(.UNBLOCK, &set, nil)
		return
	}
	return net.TCP_Socket(pair[0]), true
}

@(private = "file")
stop_set :: proc() -> (set: posix.sigset_t) {
	posix.sigemptyset(&set)
	posix.sigaddset(&set, .SIGTERM)
	posix.sigaddset(&set, .SIGINT)
	return
}
