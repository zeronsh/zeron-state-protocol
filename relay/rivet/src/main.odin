/*
The relay as a program: it serves Rivet actors of the name zsp-relay, one for each space, to the engine it is told of.

	RIVET_ENDPOINT=http://127.0.0.1:6420 RIVET_TOKEN=dev RELAY_SECRET=$(openssl rand -hex 32) \
		RIVET_ENVOY_STATE=/var/lib/zsp-relay/envoy zsp-relay-rivet

It says the relay's key, which devices pin, on its first line. With FRONT=host:port it also takes devices' connections
itself, at ws://host:port, and passes them to the gateway with its own token (see ../relay/front.odin): the address
spaces are given then, with no token in it. Who it serves is whoever presents ACCESS_TOKEN as their credential, or anyone
if none is set: as relay/src/worker.js has it. Yours would check an account, a subscription, a JWT, in an Authenticate of
its own (see ../relay). The rest of what it reads from its environment is said in README.md.
*/
package main

import "core:crypto"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:strconv"
import "core:sys/posix"
import "core:thread"
import "libs:odinlibs/async"
import "libs:rivet"
import "libs:zsp/zsp"
import sd "../disk"
import relay "../relay"

token: string

main :: proc() {
	context.logger = log.create_file_logger(os.stderr, .Info if os.get_env("LOG_DEBUG", context.temp_allocator) == "" else .Debug)
	files_before, files := raise_file_limit()
	if files_before != files {
		log.infof("zsp-relay: descriptors: at most %d open, raised from %d", files, files_before)
	}
	at := os.get_env("FRONT", context.allocator)
	stop: net.TCP_Socket
	stopping := false
	if at != "" {
		stop, stopping = stop_signals() // before any thread is started
	}
	secret, ok := parse_secret(os.get_env("RELAY_SECRET", context.allocator))
	if !ok {
		fmt.eprintln("RELAY_SECRET must be 64 hex digits: openssl rand -hex 32")
		os.exit(2)
	}
	// Every space's disk in this process shares these budgets.
	pool := sd.Pool{pages_most = number("PAGES_KEPT"), blocks_most = number("LOG_KEPT")}
	c := relay.Config {
		secret       = secret,
		quiet_ms     = number("QUIET_MS"),
		quiet_tail   = u64(number("QUIET_TAIL")),
		handshake_ms = number("HANDSHAKE_MS"),
		unready_most = number("UNREADY_MOST"),
		sockets_most = number("SOCKETS_MOST"),
		pool         = &pool,
		options      = {sleep_timeout_ms = number("SLEEP_MS")},
	}
	token = os.get_env("ACCESS_TOKEN", context.allocator)
	if token != "" {
		c.authenticate = proc(_: rawptr, _, _: zsp.Key32, credential: []byte) -> bool {
			return crypto.compare_constant_time(credential, transmute([]byte)token) == 1
		}
	}
	registry: rivet.Registry
	relay.register(&registry, c)
	config, configured := rivet.config_from_env()
	if !configured {
		fmt.eprintln("say where the engine is: RIVET_ENDPOINT, and RIVET_TOKEN, RIVET_NAMESPACE and RIVET_POOL as it wants them")
		os.exit(2)
	}
	// The envoy's key and the actors it hosts, kept on this host's disk so that the process started after this one, were
	// it killed, has them back at once: rivet reads RIVET_ENVOY_STATE itself, and refuses a file another process holds.
	if config.state_path != "" {
		log.infof("zsp-relay: the envoy's state in %s: a process started after this one is killed has its actors back at once", config.state_path)
	} else {
		log.info("zsp-relay: no RIVET_ENVOY_STATE: a process started after this one is killed has its actors back only once the engine holds this one lost (40 s)")
	}
	key := relay.public_key(secret)
	front := relay.Front {
		engine     = config.endpoint,
		token      = config.token,
		namespace  = config.namespace,
		pool       = config.pool,
		key        = key,
		most       = number("FRONT_MOST"),
		per_client = number("FRONT_PER_CLIENT"),
		files      = files,
	}
	front.spaces_per_minute = per_minute("FRONT_SPACES_PER_MINUTE", "one client")
	front.all_spaces_per_minute = per_minute("FRONT_ALL_SPACES_PER_MINUTE", "devices in all")
	if trusted := os.get_env("FRONT_TRUSTED", context.allocator); trusted != "" {
		list, parsed := relay.parse_trusted(trusted)
		if !parsed {
			fmt.eprintln("FRONT_TRUSTED is the addresses of proxies before the front, as addresses or CIDR blocks: 10.0.0.0/8,::1, say")
			os.exit(2)
		}
		front.trusted = list
	}
	if stopping {
		front.stop = stop
	}
	if at != "" {
		listen, parsed := net.parse_endpoint(at)
		if !parsed {
			fmt.eprintln("FRONT is where the front listens, as host:port: 0.0.0.0:8787, say")
			os.exit(2)
		}
		front.listen = listen
	}
	result, failed := async.run(serve, &registry, config, front, at != "")
	if failed != nil || !result {
		os.exit(1)
	}
}

// The actors, and the front beside them should there be one: until the engine has stopped them. The first line it says
// is the relay's key, and where devices connect: where the front listens (FRONT may say port 0, for one the system
// chooses).
serve :: proc(registry: ^rivet.Registry, config: rivet.Config, front: relay.Front, fronted: bool) -> bool {
	front := front
	f: async.Task(async.Nothing)
	devices := ""
	if fronted {
		relay.front_listen(&front) or_return
		at, _ := net.bound_endpoint(front.listener)
		devices = fmt.tprintf(", devices at ws://%s", net.endpoint_to_string(at, context.temp_allocator))
		f = async.go(relay.front_serve, front)
	}
	key := front.key
	fmt.printfln("%s serving %s actors through %s (namespace %s, pool %s)%s", relay.hex(key[:]), relay.NAME, config.endpoint, config.namespace, config.pool, devices)
	err := rivet.serve(registry, config)
	if fronted {
		async.cancel(f)
		async.await(f)
	}
	if err != nil {
		log.errorf("serving ended: %s", rivet.error_string(err))
		return false
	}
	return true
}

// SIGTERM and SIGINT are taken by a thread of this program's before rivet's handler has them: the front is told, through
// the socket returned, and takes no more connections; once it says its listener is closed (or STOP_ACK_MS has passed),
// the signal is raised again, in that thread, for whatever handles it then (rivet's, which drains, once serving): so
// the front has stopped taking connections before the actors drain, and before the program can end. A signal after the
// first is raised again at once. Both are blocked here, before any other thread is started, and so in every thread but
// that one.
stop_signals :: proc() -> (stop: net.TCP_Socket, ok: bool) {
	// How long the front has to close its listener before the program goes on stopping without it.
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
			// Pending for this thread alone, and handled as this thread lets it through.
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

stop_set :: proc() -> (set: posix.sigset_t) {
	posix.sigemptyset(&set)
	posix.sigaddset(&set, .SIGTERM)
	posix.sigaddset(&set, .SIGINT)
	return
}

parse_secret :: proc(text: string) -> (secret: zsp.Key32, ok: bool) {
	if len(text) != 64 {
		return
	}
	bytes := zsp.hex_decode(transmute([]byte)text, context.temp_allocator) or_return
	copy(secret[:], bytes)
	return secret, true
}

// A setting from the environment, or 0 for its default.
// How many spaces may be connected to within a minute: 0 (the front's default) if unset, -1 for any number (0).
per_minute :: proc(name, who: string) -> int {
	text := os.get_env(name, context.temp_allocator)
	if text == "" {
		return 0
	}
	n, parsed := strconv.parse_int(text, 10)
	if !parsed || n < 0 {
		fmt.eprintfln("%s is how many spaces %s may connect to within a minute: 0 for any number", name, who)
		os.exit(2)
	}
	return n if n > 0 else -1
}

number :: proc(name: string) -> int {
	n, _ := strconv.parse_int(os.get_env(name, context.temp_allocator))
	return max(n, 0)
}
