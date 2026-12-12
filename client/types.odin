package client

import "core:time"
import "../zsp"

Id :: [16]byte
Device_Id :: [32]byte

Device :: struct {
	id:      Device_Id,
	subject: string,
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

Column_Kind :: enum u8 {
	String,
	Number,
	Boolean,
	Row,
	Bytes,
	Text,
	Author,
	Authors,
}

Column :: struct {
	name: string,
	slot: u8,
	kind: Column_Kind,
}

Table :: []Column

Value :: union {
	string,
	f64,
	bool,
	Id,
	[]byte,
	[]string,
}

Row :: struct {
	id:     Id,
	order:  u64,
	values: []Value,
}

State :: struct {
	rows:   []^Row,
	status: Status,
	before: int,
	after:  int,
}

Facet :: struct {
	value: Value,
	count: int,
}

Total_Value :: struct {
	name:   string,
	value:  Value,
	facets: []Facet,
}

Answer :: struct {
	rows:     []^Row,
	status:   Answer_Status,
	progress: f64,
	total:    int,
	first:    int,
	totals:   []Total_Value,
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

Outcome :: struct {
	ok:  bool,
	why: string,
}

Event :: enum u8 {
	Status,
	Devices,
	Self,
	Error,
}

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
MESSAGE_MOST :: 1 << 20
@(private)
MAX_FRAME :: zsp.MAX_FRAME
@(private)
MAX_COMMIT :: zsp.MAX_COMMIT
@(private)
SEALED, SEALED_SIGNED :: 20, 154
@(private)
MAX_OPEN :: zsp.MAX_OPEN
@(private)
MAX_CELL :: zsp.MAX_CELL
CALL_WINDOW :: 256 << 10
@(private)
WINDOW_MOST :: 16 * CALL_WINDOW
@(private)
WINDOW_QUICK :: 250 * time.Millisecond
@(private)
PIECE_BYTES :: 4096
@(private)
PIECE_MOST :: 65536 - 128
@(private)
INSERT_MOST :: 1 + 2 * (1 + 8 + 5) + 5
@(private)
PIECE_WAIT :: time.Second
@(private)
LIVE_WAIT :: 10 * time.Second
@(private)
LEAP_SECONDS :: 15 * 60
LEAD_MS :: 60 * 1000
@(private)
LINGER :: 5 * time.Second
@(private)
MAX_SERVED :: 256
@(private)
KEY_MAX :: [40]byte{0 ..< 40 = 0xff}

@(private)
NO_LONGER_WRITES :: "this client may no longer write there"
@(private)
NOT_DELIVERED :: "this client may no longer write there: what it wrote there is not delivered"
@(private)
UNCERTAIN :: "Uncertain: "
@(private)
UNDELIVERED :: "Undelivered: "

uncertain :: proc(why: string) -> bool {
	return len(why) >= len(UNCERTAIN) && why[:len(UNCERTAIN)] == UNCERTAIN
}

undelivered :: proc(why: string) -> bool {
	return len(why) >= len(UNDELIVERED) && why[:len(UNDELIVERED)] == UNDELIVERED
}

string_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .String}}
number_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Number}}
boolean_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Boolean}}
row_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Row}}
bytes_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Bytes}}
text_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Text}}
author_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Author}}
authors_column :: proc "contextless" (name: string, slot: u8) -> Column {return {name, slot, .Authors}}

column :: proc(t: Table, name: string) -> (c: Column, found: bool) {
	for x in t {
		if x.name == name {
			return x, true
		}
	}
	return
}

get :: proc(r: ^Row, t: Table, name: string) -> Value {
	for x, i in t {
		if x.name == name {
			return r.values[i] if i < len(r.values) else nil
		}
	}
	return nil
}

Field :: struct {
	name:  string,
	value: Value,
}

scope_of :: proc(id: Id) -> u32 {
	return u32(id[0]) << 24 | u32(id[1]) << 16 | u32(id[2]) << 8 | u32(id[3])
}
