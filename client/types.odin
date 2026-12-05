/*
ZSP's client, for Odin: what the Luau, TypeScript and Python clients are, for an Odin application.

It keeps what is on screen, live, and nothing else: windows over ordered lists, which grow in either direction, shared
between whoever observes them and let go of when nobody does; questions, answered and kept answered; editors of texts.
Writes show at once and are durable later: each says when it is, or why it never will be, or, of one said to a node that
was lost before it said, that it is Uncertain (see `uncertain`). Nothing is dropped unsaid.

It speaks to a node in one of two ways, and is the same client either way:

- in this process, to a host.Host the application embeds (`open_in_process`), through the host's in-memory pipe
  (host/inproc.odin), as any local client's session, with the credential the host's authenticator judges;
- over a WebSocket, to a zspd running beside it, with its local token (`open_websocket`).

It owns no thread. It lives on a thread with an event loop: the host's, in process, whose loop turns it; or its own,
over a WebSocket, which `turn` turns. Everything it tells, it tells there, after it has done all of its own, and at most
once a turn: observers, what is done with writes, calls. `flushed`, `fetch`, `request` and an editor's `editor_sealed`
wait, turning the loop as they do, for an application that turns it itself: never from within what the client tells.
*/
package client

import "core:time"
import "../zsp"

// A row's id: its scope (4 bytes), when it was made (4), and 8 random bytes.
Id :: [16]byte
// A device's id, its key.
Device_Id :: [32]byte

Device :: struct {
	id:      Device_Id,
	subject: string, // whom it, or this client, goes by, where a scope says
}

Status :: enum u8 {
	Loading,
	Stale,
	Ready,
	Denied,
}

Answer_Status :: enum u8 {
	Loading,
	Indexing,
	Ready,
	Stale,
	Denied,
	Faulty,
}

// What a column holds, and is read as.
Column_Kind :: enum u8 {
	String, // text, set whole: string
	Number, // f64
	Boolean, // bool
	Row, // another row: Id
	Bytes, // anything, as it was written: []byte
	Text, // collaborative text, typed in by editors (see `text`): string
	Author, // whom the last to write in the slot goes by, where the scope says: string; not written
	Authors, // everyone who wrote in the slot, a text's above all, by name, in order: []string; not written
}

Column :: struct {
	name: string,
	slot: u8, // 16 to 255
	kind: Column_Kind,
}

// The columns a row is read with. The application's, and kept as it is while anything made with it is open: rows are
// read with it, and known by it.
Table :: []Column

// What is in a column, or written there.
Value :: union {
	string,
	f64,
	bool,
	Id,
	[]byte,
	[]string,
}

// A row as it is read with a table: its id, the order of its place in the list, and a value for each column, in the
// table's order (nil where it has none). The same pointer until the row changes; valid until its observer is next told,
// or stopped.
Row :: struct {
	id:     Id,
	order:  u64,
	values: []Value,
}

State :: struct {
	rows:   []^Row,
	status: Status,
	before: int, // rows of the list that lie before these,
	after:  int, // and after
}

Facet :: struct {
	value: Value,
	count: int,
}

Total_Value :: struct {
	name:   string,
	value:  Value, // nil when there is none
	facets: []Facet, // of a facet
}

Answer :: struct {
	rows:     []^Row,
	status:   Answer_Status,
	progress: f64, // of indexing, 0 to 1
	total:    int, // rows there are in all,
	first:    int, // and how many come before these
	totals:   []Total_Value, // in the order of their names
}

Fault :: enum u8 {
	Cancelled,
	Denied,
	Unreachable,
	Unserved,
	Lost,
	Overrun,
	Busy,
}

// What a write, a barrier or a close comes to: done, durable on the node; or not, and why.
Outcome :: struct {
	ok:  bool,
	why: string, // owned by the client, valid while it is open
}

Event :: enum u8 {
	Status, // connected or not: `ready`
	Devices, // those reachable, this one first: `devices`
	Self, // this device, and whom this client goes by: `me`
	Error, // the node found fault with this client: `error`
}

// ---------------------------------------------------------------- the wire

@(private)
HELLO, ROSTER, WATCH, UNWATCH, CELLS, ACK, LIVE, SYNCED :: 1, 2, 3, 4, 7, 8, 9, 10
@(private)
PRESENCE, ERROR, SERVE, CALL, FLOW, AUTHOR :: 12, 13, 14, 15, 16, 17
@(private)
ASK, UNASK, ANSWER, FETCH :: 32, 33, 34, 35
@(private)
GRAVE, PLACE, VALUE, PIECE, BUNDLE :: u8(1), u8(2), u8(3), u8(4), u8(5)
@(private)
W_DATA, W_LIVE, W_BACK, W_ADOPT, W_COUNTS :: u8(1), u8(2), u8(4), u8(8), u8(32)
@(private)
F_DATA, F_END, F_FAULT, F_CANCEL, F_CREDIT :: u8(0), u8(1), u8(2), u8(3), u8(4)

@(private)
MESSAGE_MOST :: 1 << 20 // bytes handed to the pipe at a time
@(private)
MAX_FRAME :: zsp.MAX_FRAME // the most a node reads, or says, as one frame
@(private)
MAX_OPEN :: zsp.MAX_OPEN // a value, or an edit
@(private)
MAX_CELL :: zsp.MAX_CELL
CALL_WINDOW :: 256 << 10
@(private)
WINDOW_MOST :: 16 * CALL_WINDOW // what a receiver may credit ahead
@(private)
WINDOW_QUICK :: 250 * time.Millisecond // a window used up within this grows
@(private)
PIECE_BYTES :: 4096 // a piece is sealed at this size,
@(private)
PIECE_MOST :: 65536 - 128 // and is never more, as no live frame a node carries is;
@(private)
INSERT_MOST :: 1 + 2 * (1 + 8 + 5) + 5 // what an insertion's operation is besides its bytes, at most
@(private)
PIECE_WAIT :: time.Second // or this long after it began,
@(private)
LIVE_WAIT :: 10 * time.Second // and live text unconfirmed for this long is dropped
@(private)
LEAP_SECONDS :: 15 * 60 // a node refuses a stamp further ahead of its clock than this
@(private)
LINGER :: 5 * time.Second // a window nobody observes stays warm
@(private)
MAX_SERVED :: 256 // methods a node lets one client serve at once
@(private)
KEY_MAX :: [40]byte{0 ..< 40 = 0xff}

// Why what was written was not done, or may not have been. What begins "Uncertain: " was said to a node that may have
// taken it, and is durable or not: look before writing it again (`uncertain`). What begins "Undelivered: " was given up on
// before it was acknowledged (`undelivered`).
@(private)
NO_LONGER_WRITES :: "this client may no longer write there"
@(private)
NOT_DELIVERED :: "this client may no longer write there: what it wrote there is not delivered"
@(private)
UNCERTAIN :: "Uncertain: "
@(private)
UNDELIVERED :: "Undelivered: "

// Whether what was said of a write is that it may or may not be durable: said to a node that may have taken it, and
// never acknowledged.
uncertain :: proc(why: string) -> bool {
	return len(why) >= len(UNCERTAIN) && why[:len(UNCERTAIN)] == UNCERTAIN
}

// Whether it says that what was written was given up on before it was acknowledged.
undelivered :: proc(why: string) -> bool {
	return len(why) >= len(UNDELIVERED) && why[:len(UNDELIVERED)] == UNDELIVERED
}

// Columns, by kind.
string_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .String}}
number_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Number}}
boolean_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Boolean}}
row_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Row}}
bytes_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Bytes}}
text_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Text}}
author_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Author}}
authors_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Authors}}

// A column of a table, by name.
column :: proc(t: Table, name: string) -> (c: Column, found: bool) {
	for x in t {
		if x.name == name {
			return x, true
		}
	}
	return
}

// A row's value in a column, by the column's name: nil where it has none.
get :: proc(r: ^Row, t: Table, name: string) -> Value {
	for x, i in t {
		if x.name == name {
			return r.values[i] if i < len(r.values) else nil
		}
	}
	return nil
}

// A field of a write: a column's name, and what to put there.
Field :: struct {
	name:  string,
	value: Value,
}

// The scope a row is of.
scope_of :: proc(id: Id) -> u32 {
	return u32(id[0]) << 24 | u32(id[1]) << 16 | u32(id[2]) << 8 | u32(id[3])
}
