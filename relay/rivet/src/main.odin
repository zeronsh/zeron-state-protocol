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
import "libs:odinlibs/async"
import "libs:rivet"
import "libs:zsp/zsp"
import sd "../disk"
import relay "../relay"

token: string

main :: proc() {
	context.logger = log.create_file_logger(os.stderr, .Info if os.get_env("LOG_DEBUG", context.temp_allocator) == "" else .Debug)
	files_before, files := relay.raise_file_limit()
	if files_before != files {
		log.infof("zsp-relay: descriptors: at most %d open, raised from %d", files, files_before)
	}
	at := os.get_env("FRONT", context.allocator)
	stop: net.TCP_Socket
	stopping := false
	if at != "" {
		stop, stopping = relay.stop_signals() // before any thread is started
	}
	secret, ok := relay.parse_key(os.get_env("RELAY_SECRET", context.allocator))
	if !ok {
		fmt.eprintln("RELAY_SECRET must be 64 hex digits: openssl rand -hex 32")
		os.exit(2)
	}
	// Every space's disk in this process shares these budgets.
	pool := sd.Pool{pages_most = relay.env_number("PAGES_KEPT"), blocks_most = relay.env_number("LOG_KEPT")}
	c := relay.Config {
		secret       = secret,
		quiet_ms     = relay.env_number("QUIET_MS"),
		quiet_tail   = u64(relay.env_number("QUIET_TAIL")),
		handshake_ms = relay.env_number("HANDSHAKE_MS"),
		unready_most = relay.env_number("UNREADY_MOST"),
		sockets_most = relay.env_number("SOCKETS_MOST"),
		pool         = &pool,
		options      = {sleep_timeout_ms = relay.env_number("SLEEP_MS")},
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
	front: relay.Front
	if at != "" {
		problem: string
		front, problem = relay.front_from_env(config, relay.public_key(secret))
		if problem != "" {
			fmt.eprintln(problem)
			os.exit(2)
		}
		front.files = files
		if stopping {
			front.stop = stop
		}
	} else {
		front.key = relay.public_key(secret)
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
