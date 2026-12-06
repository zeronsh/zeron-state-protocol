/*
A program of another Odin project's that keeps its state in ZSP, which it has as an opm dependency (see odin.toml beside
src/, and "Using ZSP from another Odin project" in README.md): it runs a node in its own process, writes a row to the
device's local space through ZSP's Odin client, reads it back, and reads it again once the node has been stopped and
started anew.

	opm run -- <dir>

The client speaks to the host in this process over its in-memory pipe, as any local client does over a WebSocket: what
it may do is what the host's authenticator says. The local space is the device's own and never synced (host/local.odin):
what a program keeps of itself, as a window's layout. A space to share is opened beside it with host.space_open, and a
client of it with client.open_in_process; host.host_run serves clients and peers.

It imports ZSP's event loop too, odinlibs' nbio, which opm fetched with ZSP, by its canonical path: one package, so that
the host's loop is the one this thread's nbio has, as in a program that also runs odinlibs' async. Two copies of nbio
would not build here (their Event_Loop two types), and would be two loops to a thread.
*/
package main

import "core:fmt"
import "core:os"
import "core:time"
import "libs:zsp/client"
import "libs:zsp/host"
import "libs:zsp/zsp"
import "pkg:github.com/zeronsh/odinlibs/nbio"

Layout := client.Table{client.string_column("panel", 16)}

// What this program says it is, to the host it embeds.
CREDENTIAL :: "the layout keeper"

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintln("usage: opm-consumer <dir>")
		os.exit(2)
	}
	dir := os.args[1]
	body := "the panel on the left, 240 wide"
	if !write(dir, body) {
		fail("could not write to the local space in ", dir)
	}
	for _ in 0 ..< 2 { // read back, and again by a node started anew
		if got, ok := read(dir); !ok || got != body {
			fail("read back ", got, ", not ", body)
		}
	}
	fmt.println("wrote and read back a row of the local space, across a restart:", body)
}

// Local clients in this process are this program alone: any other credential is refused.
authenticate :: proc(_: rawptr, s: ^zsp.Session, credential: []byte) {
	if s.role == .Open && string(credential) == CREDENTIAL {
		zsp.session_accept(s, {{scope = 0, rights = {.Read, .Write, .Call}}})
	} else {
		zsp.session_refuse(s)
	}
}

// A row of the list "layout", written, and durable before the node is let go of.
write :: proc(dir: string, body: string) -> bool {
	h: host.Host
	host.host_init(&h, {dir = dir, authenticate = authenticate}) or_return
	defer host.host_destroy(&h)
	if h.loop != nbio.current_thread_event_loop() {
		fail("the host's event loop is not the one this thread's nbio has")
	}
	c := client.local_space(&h, CREDENTIAL)
	defer client.destroy(c)
	client.wait_ready(c, 10 * time.Second) or_return
	b := body
	if written, _ := client.write(c, 1, proc(ch: ^client.Change, data: rawptr) {
		client.insert(ch, Layout, "layout", 1, {{"panel", (^string)(data)^}})
	}, &b); !written {
		return false
	}
	client.close(c) // and wait for all it wrote to be durable
	ok, _ := client.flushed(c, 10 * time.Second)
	return ok
}

// The row's value as the node, started anew, has it.
read :: proc(dir: string) -> (body: string, ok: bool) {
	h: host.Host
	host.host_init(&h, {dir = dir, authenticate = authenticate}) or_return
	defer host.host_destroy(&h)
	c := client.local_space(&h, CREDENTIAL)
	defer client.destroy(c)
	got, _ := client.fetch(c, {scope = 1, table = Layout, filter = client.in_list("layout")}, 10 * time.Second)
	if got == nil || len(got.rows) != 1 {
		return
	}
	panel, _ := client.get(got.rows[0], Layout, "panel").(string)
	return fmt.aprint(panel), true
}

fail :: proc(args: ..any) {
	fmt.eprintln(..args, sep = "")
	os.exit(1)
}
