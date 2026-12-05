/*
A program of another Odin project's that keeps its state in ZSP, which it has as an opm dependency (see odin.toml beside
src/, and "Using ZSP from another Odin project" in README.md): it runs a node in its own process, writes a row to the
device's local space, reads it back, and reads it again once the node has been stopped and started anew.

	opm run -- <dir>

The local space is the device's own and never synced (host/local.odin): what a program keeps of itself, as a window's
layout. A space to share is opened beside it with host.space_open, and host.host_run serves clients and peers.
*/
package main

import "core:fmt"
import "core:os"
import "libs:zsp/host"
import "libs:zsp/zsp"

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintln("usage: opm-consumer <dir>")
		os.exit(2)
	}
	dir := os.args[1]
	body := "the panel on the left, 240 wide"
	row, stamp, written := write(dir, body)
	if !written {
		fail("could not write to the local space in ", dir)
	}
	if got, ok := read(dir, row, stamp); !ok || got != body {
		fail("read back ", got, ", not ", body)
	}
	fmt.println("wrote and read back a row of the local space, across a restart:", body)
}

// A row of scope 1 with the body as its value, as bench/main.odin's put: written and committed, and kept once the node
// is let go of.
write :: proc(dir: string, body: string) -> (row: zsp.Id, stamp: zsp.Stamp, ok: bool) {
	h: host.Host
	host.host_init(&h, {dir = dir}) or_return
	defer host.host_destroy(&h)
	s := host.local_open(&h)
	if s == nil {
		return
	}
	n := &s.node
	place: [24]byte
	zsp.put_u64(place[0:], 1 << 32 | 1)
	zsp.put_u64(place[8:], 1)
	zsp.put_u64(place[16:], 1)
	row = zsp.node_id(n, 1)
	stamp = zsp.node_stamp(n)
	cells := [2]zsp.Cell{{row, zsp.PLACE, .Place, stamp, place[:]}, {row, zsp.DATA, .Value, stamp, transmute([]byte)body}}
	ok = zsp.node_write(n, cells[:])
	return
}

// The row's value as the node, started anew, has it.
read :: proc(dir: string, row: zsp.Id, stamp: zsp.Stamp) -> (body: string, ok: bool) {
	h: host.Host
	host.host_init(&h, {dir = dir}) or_return
	defer host.host_destroy(&h)
	s := host.local_open(&h)
	if s == nil {
		return
	}
	c := zsp.store_cell(&s.node.store, row, zsp.DATA, .Value, stamp) or_return
	zsp.cell_open(s.node.keys, &s.node.roster, &c) or_return
	return fmt.aprint(string(c.body)), true
}

fail :: proc(args: ..any) {
	fmt.eprintln(..args, sep = "")
	os.exit(1)
}
