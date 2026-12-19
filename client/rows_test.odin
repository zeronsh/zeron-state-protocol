#+build !js
package client

import "core:encoding/hex"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "../zsp"

@(private = "file")
Heard :: struct {
	kind:  u8,
	slot:  u8,
	stamp: [16]byte,
	body:  string,
}

@(private = "file")
stamp_of :: proc(ms: u16, salt: byte) -> (s: [16]byte) {
	zsp.put_u32(s[:], 27466)
	s[4] = byte(ms >> 8)
	s[5] = byte(ms)
	for i in 8 ..< 16 {
		s[i] = salt
	}
	return
}

@(private = "file")
settled :: proc(order: []int, heard: []Heard) -> string {
	c := new(Client)
	defer free_client(c)
	id: Id
	id[3], id[7] = 1, 1
	row := row_get(c, id)
	for k in order {
		h := heard[k]
		accept(c, row, h.slot, held_make(h.kind, h.stamp, transmute([]byte)h.body, nil))
		for slot in u8(16) ..= 18 {
			text := make([dynamic]byte, context.temp_allocator)
			read_text(c, row, slot, &text)
		}
	}
	b := strings.builder_make(context.temp_allocator)
	for slot in u8(16) ..= 18 {
		cells := make([dynamic]string, context.temp_allocator)
		for h in slot_cells(slot_find(row, slot)) {
			append(&cells, fmt.tprintf("%d:%d:%s:%s", slot, h.kind, hex.encode(h.stamp[:], context.temp_allocator), hex.encode(body_of(h), context.temp_allocator)))
		}
		slice.sort(cells[:])
		text := make([dynamic]byte, context.temp_allocator)
		read_text(c, row, slot, &text)
		fmt.sbprintf(&b, "%s|%s;", strings.join(cells[:], ",", context.temp_allocator), string(text[:]))
	}
	return strings.to_string(b)
}

@(test)
cells_of_one_stamp_settle_alike :: proc(t: ^testing.T) {
	same := stamp_of(9, 's')
	early := stamp_of(4, 'b')
	bundle := strings.concatenate({"\x00\x00\x00\x01", string(early[:]), string(early[:]), "rrrrrrrr\x06\x01\x00\x00\x02go"})
	defer delete(bundle)
	heard := []Heard {
		{PIECE, 17, stamp_of(5, 'a'), "pppppppp\x01\x00\x00\x02hi"},
		{PIECE, 17, same, "qqqqqqqq\x01\x00\x00\x02yo"},
		{VALUE, 17, same, "two"},
		{VALUE, 16, same, "second"},
		{PIECE, 18, early, "rrrrrrrr\x01\x00\x00\x02go"},
		{PIECE, 18, same, "tttttttt\x01\x00\x00\x02up"},
		{BUNDLE, 18, same, bundle},
	}
	order := []int{0, 1, 2, 3, 4, 5, 6}
	iter := slice.make_permutation_iterator(order)
	defer slice.destroy_permutation_iterator(iter)
	want := strings.clone(settled(order, heard))
	defer delete(want)
	orders := 0
	for slice.permute(&iter) {
		got := settled(order, heard)
		testing.expectf(t, got == want, "cells with one stamp settle the same whatever came first, %v:\n  %s\n  %s", order, want, got)
		orders += 1
		free_all(context.temp_allocator)
	}
	testing.expect_value(t, orders, 5040)
	parts := strings.split(want, ";", context.temp_allocator)
	testing.expectf(t, strings.has_suffix(parts[0], "|second") && strings.has_suffix(parts[1], "|two") && strings.has_suffix(parts[2], "|go"), "the value, the value and the bundle are what is read: %s", want)
	testing.expectf(t, strings.count(parts[1], ",") == 0 && strings.has_prefix(parts[1], "17:3:"), "a value is kept over the pieces of its stamp and before: %s", parts[1])
	testing.expectf(t, strings.count(parts[2], ",") == 0 && strings.has_prefix(parts[2], "18:5:"), "a bundle is kept over the piece of its stamp: %s", parts[2])
}
