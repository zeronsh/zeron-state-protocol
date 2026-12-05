--!strict
-- The client against a node made of nothing: what it says, and what it makes of what it is told.

local codec = require("../zsp/codec")
local zsp = require("../zsp")
local zsp_client = require("../zsp/client")

-- `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
if require("@lune/process").env.ZSP_FAIL then
	error("failing, as ZSP_FAIL asks")
end

local HELLO, ROSTER, WATCH, CELLS, ACK, SYNCED, ERROR = 1, 2, 3, 7, 8, 10, 13
local ANSWER, FETCH = 34, 35

type Said = { kind: number, body: string }

local function harness()
	local self = { said = {} :: { Said }, receive = nil :: any, closed = nil :: any, deferred = {} :: { any }, later = {} :: { any }, waits = {} :: { number }, timers = 0, closes = 0, connects = 0, refuse = false, throws = false, close_throws = false, sizes = {} :: { number }, partial = "", clock = function(): number
		return 1800000000
	end }
	local function run()
		while #self.deferred > 0 do
			(table.remove(self.deferred, 1) :: any)()
		end
	end
	local client = zsp.connect({
		credential = "x",
		now = function(): number
			return self.clock()
		end,
		random = function(n: number): string
			local out = {}
			for i = 1, n do
				out[i] = string.char(math.random(0, 255))
			end
			return table.concat(out)
		end,
		defer = function(f: () -> ())
			table.insert(self.deferred, f)
		end,
		after = function(seconds: number, f: () -> ())
			-- Of what is to be done later, how much is neither done nor cancelled.
			local live = true
			self.timers += 1
			table.insert(self.later, function()
				if live then
					live = false
					self.timers -= 1
					f()
				end
			end)
			table.insert(self.waits, seconds)
			return function()
				if live then
					live = false
					self.timers -= 1
				end
			end
		end,
		connect = function(receive: any, closed: any)
			if self.refuse then
				return nil -- no pipe can be had, as with no node to dial
			end
			if self.throws then
				error("no pipe here", 0) -- as a host's connect may
			end
			self.connects += 1
			self.receive, self.closed = receive, closed
			return {
				send = function(data: buffer)
					-- A stream of bytes, in pieces of no more than a mebibyte, and frames whole only once all of each has come.
					assert(buffer.len(data) <= 1048576, `a message of {buffer.len(data)} bytes`)
					table.insert(self.sizes, buffer.len(data))
					local all = self.partial .. buffer.tostring(data)
					local at = 1
					while true do
						local n, shift, p = 0, 0, at
						while p <= #all and string.byte(all, p) >= 128 do
							n += (string.byte(all, p) - 128) * 2 ^ shift
							shift += 7
							p += 1
						end
						if p > #all then
							break
						end
						n += string.byte(all, p) * 2 ^ shift
						p += 1
						if p + n - 1 > #all then
							break
						end
						local body = string.sub(all, p, p + n - 1)
						table.insert(self.said, { kind = string.byte(body), body = string.sub(body, 2) })
						at = p + n
					end
					self.partial = string.sub(all, at)
				end,
				close = function()
					self.closes += 1
					if self.close_throws then
						error("the pipe threw as it closed", 0)
					end
				end,
			}
		end,
	})
	local function tell(kind: number, body: string)
		local w = codec.writer()
		codec.put_bytes(w, string.char(kind) .. body)
		self.receive(codec.string(w))
		run()
	end
	local function greet()
		tell(ROSTER, string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32))
	end
	local function last(kind: number): Said?
		for i = #self.said, 1, -1 do
			if self.said[i].kind == kind then
				return self.said[i]
			end
		end
		return nil
	end
	local function laters()
		local due = self.later
		self.later = {}
		for _, f in due do
			f()
		end
	end
	return { client = client, self = self, run = run, tell = tell, greet = greet, last = last, laters = laters }
end

local Note = { title = zsp.string(16), body = zsp.text(17) }

local function watch_of(said: any): (number, number, string, string, number)
	local r = codec.reader(said.body)
	return codec.varint(r), codec.u8(r), codec.key(r), codec.key(r), codec.varint(r)
end

local function synced(h: any, id: number, flags: number, lo: string, hi: string, before: number?, after: number?)
	local w = codec.writer()
	codec.put_varint(w, id)
	codec.put_u8(w, flags)
	codec.put_key(w, lo)
	codec.put_key(w, hi)
	codec.put_varint(w, before or 0)
	codec.put_varint(w, after or 0)
	h.tell(SYNCED, codec.string(w))
end

-- A pipe that breaks while a page is still owed is asked for the same page, not for everything.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:window({ scope = 1, list = "a", table = Note, size = 50 }, function() end)
	h.run()
	local _, flags, _, _, limit = watch_of(h.last(WATCH))
	assert(limit == 50 and bit32.btest(flags, 4))
	h.self.closed()
	h.run()
	for _, f in h.self.later do
		f()
	end
	h.run()
	h.greet()
	_, flags, _, _, limit = watch_of(h.last(WATCH))
	assert(limit == 50 and bit32.btest(flags, 4), `asked for {limit}`)
end

-- A window begins at the end unless it is said to begin at the start, whatever its list is called.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:window({ scope = 1, list = "a/start/b", table = Note }, function() end)
	h.run()
	local _, flags = watch_of(h.last(WATCH))
	assert(bit32.btest(flags, 4), "it began at the start")
	h.client:window({ scope = 1, list = "a/end/b", table = Note, from = "start" }, function() end)
	h.run()
	_, flags = watch_of(h.last(WATCH))
	assert(not bit32.btest(flags, 4), "it began at the end")
end

-- A range said over again without a row takes it from that window and no other, and spares what is typed.
do
	local h = harness()
	h.run()
	h.greet()
	local a, b
	h.client:window({ scope = 1, list = "a", table = Note }, function(s)
		a = s
	end)
	h.client:window({ scope = 1, list = "b", table = Note }, function(s)
		b = s
	end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
		change.place(id, "b", 1, 2)
	end)
	h.run()
	local w = codec.writer()
	codec.put_varint(w, 1)
	h.tell(ACK, codec.string(w))
	local editor = h.client:text(id, Note.body)
	editor.append("hello world")
	h.run()
	assert(#a.rows == 1 and #b.rows == 1)
	local first: any = nil
	for _, s in h.self.said do
		if s.kind == WATCH and not first then
			first = s
		end
	end
	local page, _, lo, hi = watch_of(first)
	synced(h, page, 2, lo, hi)
	synced(h, page, 1, lo, hi)
	assert(#a.rows == 0, "gone from the one")
	assert(#b.rows == 1 and b.rows[1].body == "hello world", "and not from the other")
	assert(editor.read() == "hello world")
	local mine
	h.client:window({ scope = 1, list = "b", table = { other = zsp.string(16) } }, function(s)
		mine = s
	end)
	assert(mine, "another shape of row is another window")
end

-- A page a partial replica answered at once, from what it held, may end sooner once a full replica has said where it ends:
-- what the window showed beyond it is not let go of unseen, but asked for again as the page that follows.
do
	local h = harness()
	h.run()
	h.greet()
	local st
	local window = h.client:window({ scope = 1, list = "a", table = Note, size = 2 }, function(s)
		st = s
	end)
	h.run()
	for i = 1, 3 do
		h.client:write(1, function(change)
			change.insert(Note, "a", i, { title = `t{i}` })
		end)
	end
	h.run()
	local w = codec.writer()
	codec.put_varint(w, 3)
	h.tell(ACK, codec.string(w))
	local page, _, lo, hi = watch_of(h.last(WATCH))
	synced(h, page, 0, lo, hi) -- what is held: all three, to the end
	assert(#st.rows == 3)
	local keys = {}
	for i, e in window.entries() do
		keys[i] = e.key
	end
	local function watches(): { any }
		local out = {}
		for _, x in h.self.said do
			if x.kind == WATCH then
				table.insert(out, x)
			end
		end
		return out
	end
	local before = #watches()
	synced(h, page, 1, keys[1], keys[3], 0, 1) -- as a full replica says: two, and one more after
	local asked = watches()
	assert(#asked == before + 1, "the rest is asked for")
	local _, _, from = watch_of(asked[#asked])
	assert(from == keys[3], "from where the page now ends")
end

-- A window of all of a list is one page, however long: nothing of it is split, loaded or let go of as it is scrolled.
do
	local h = harness()
	h.run()
	h.greet()
	local st: any
	local all = h.client:window({ scope = 1, list = "all", table = Note, size = 0 }, function(x)
		st = x
	end)
	h.run()
	for i = 1, 10 do
		h.client:write(1, function(change)
			change.insert(Note, "all", i, { title = `t{i}` })
		end)
	end
	h.run()
	h.tell(ACK, "\10")
	local page, _, lo, hi = watch_of(h.last(WATCH))
	synced(h, page, 1, lo, hi)
	local function watches(): number
		local n = 0
		for _, x in h.self.said do
			n += if x.kind == WATCH then 1 else 0
		end
		return n
	end
	local before = watches()
	for _ = 1, 5 do
		all.visible(1, 10)
		h.run()
	end
	all.visible(1, 3)
	h.run()
	assert(watches() == before, "pages were made of it")
	assert(#st.rows == 10, "rows were let go of")
end

-- Many rows placed at once, while a follower moves or deletes one of them as it hears of it: every row is where it is held
-- to be, once, and the one deleted nowhere.
do
	for _, what in { "move", "delete" } do
		local h = harness()
		h.run()
		h.greet()
		local list = h.client:window({ scope = 1, list = "items", table = Note, size = 100 }, function() end)
		h.run()
		local first, heard = "", 0
		h.client:follow(function(id)
			heard += 1
			if heard == 1 then
				first = id
			elseif heard == 2 then
				h.client:write(1, function(change)
					if what == "move" then
						change.place(first, "items", 999)
					else
						change.delete(first)
					end
				end)
			end
		end)
		h.client:write(1, function(change)
			for i = 1, 70 do
				change.insert(Note, "items", i, { title = `r{i}` })
			end
		end)
		h.run()
		local entries = list.entries()
		local window = (next(h.client.windows) and select(2, next(h.client.windows))) :: any
		local at = 0
		for _ in window.at do
			at += 1
		end
		assert(at == #entries, "held where it is not")
		for i, e in entries do
			assert(i == 1 or entries[i - 1].key < e.key, "out of order")
			assert(window.at[e.row] == e.key, "held where it is not")
		end
		if what == "move" then
			assert(#entries == 70 and entries[70].row.id == first, "not moved")
		else
			assert(#entries == 69, "deleted, and still there")
			for _, e in entries do
				assert(e.row.id ~= first, "deleted, and still there")
			end
		end
	end
end

-- More said at once than a WebSocket of zspd's takes in one message, 8 MiB, goes in pieces, and arrives whole; and so it
-- does again on a pipe dialled anew, which would otherwise break every time it was said.
do
	local h = harness()
	h.run()
	h.greet()
	for i = 1, 12 do
		h.client:write(1, function(change)
			change.insert({ v = zsp.string(16) }, "big", i, { v = string.rep(string.char(i), 900000) })
		end)
	end
	h.run()
	local function cells(): number
		local n = 0
		for _, x in h.self.said do
			n += if x.kind == CELLS then 1 else 0
		end
		return n
	end
	assert(cells() == 12, "every write arrived whole")
	local total, most = 0, 0
	for _, n in h.self.sizes do
		total += n
		most = math.max(most, n)
	end
	assert(total > 10 * 1048576 and most <= 1048576)
	h.self.closed()
	h.run()
	for _, f in h.self.later do
		f()
	end
	h.run()
	h.greet()
	assert(cells() == 24, "and again, whole, on the next pipe")
end

-- A pipe that breaks as the first piece of a long burst is sent is sent no more of it, and the burst goes, whole, to the
-- pipe dialled next.
do
	local sends, connects = 0, 0
	local closed: any, receive: any = nil, nil
	local deferred, later = {}, {}
	local function run()
		while #deferred > 0 do
			(table.remove(deferred, 1) :: any)()
		end
	end
	local client = zsp.connect({
		credential = "x",
		now = function(): number
			return 1800000000
		end,
		random = function(n: number): string
			return string.rep("\7", n)
		end,
		defer = function(f: () -> ())
			table.insert(deferred, f)
		end,
		after = function(_: number, f: () -> ())
			table.insert(later, f)
			return function() end
		end,
		connect = function(r: any, c: any)
			connects += 1
			receive, closed = r, c
			local first = connects == 1
			return {
				send = function(data: buffer)
					sends += 1
					if first and buffer.len(data) == 1048576 then
						closed() -- as the pipe breaks, there and then
					end
				end,
				close = function() end,
			}
		end,
	})
	local function greet()
		local w = codec.writer()
		codec.put_bytes(w, string.char(ROSTER) .. string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32))
		receive(codec.string(w))
		run()
	end
	run()
	greet()
	client:write(1, function(change)
		change.insert({ v = zsp.string(16) }, "big", 1, { v = string.rep("a", 900000) })
		change.insert({ v = zsp.string(16) }, "big", 2, { v = string.rep("b", 900000) })
	end)
	assert(pcall(run), "a pipe that broke as it was sent to")
	local before = sends
	for _, f in later do
		f()
	end
	run()
	greet()
	assert(connects == 2)
	assert(sends - before >= 2, "the burst went again, to the next pipe")
end

-- A text of a row not held, that nobody can say more of than that it is not held here, as a partial replica with nobody
-- to ask who can read says: what is typed is kept, and written once it is closed, not held back for ever.
do
	local h = harness()
	h.run()
	h.greet()
	local id = "\0\0\0\1" .. "\106\11\28\45" .. "\1\2\3\4\5\6\7\8"
	local editor = h.client:text(id, Note.body)
	h.run()
	editor.append("typed offline")
	h.run()
	local fetched = h.last(FETCH)
	assert(fetched, "the row was not asked for once")
	local w = codec.writer()
	codec.put_varint(w, codec.varint(codec.reader(fetched.body)))
	codec.put_u8(w, 32) -- the last, and not settled: what is held, which is nothing
	for _ = 1, 4 do
		codec.put_varint(w, 0)
	end
	h.tell(ANSWER, codec.string(w))
	assert(editor.read() == "typed offline")
	local function cells(): number
		local n = 0
		for _, x in h.self.said do
			n += if x.kind == CELLS then 1 else 0
		end
		return n
	end
	local before = cells()
	editor.close()
	h.run()
	assert(cells() > before, "what was typed was never written")
end

-- An editor of a row not yet here, closed before it came: what is no place in any text is refused at once; an edit at a
-- place the text did not have once it came is not made, and the rest are; and the row is then let go of, and nothing
-- is left asked for its sake.
local function cell_of(row: string, kind: number, slot: number, n: number, body: string): string
	local w = codec.writer()
	codec.put(w, string.char(kind) .. row .. string.char(slot) .. string.rep("\0", 15) .. string.char(n))
	codec.put_bytes(w, body)
	return codec.string(w)
end
local function answer_fetch(h: any, row: string)
	local w = codec.writer()
	codec.put_varint(w, codec.varint(codec.reader(h.last(FETCH).body)))
	codec.put(w, "\1\1\0\1" .. row .. "\0")
	h.tell(ANSWER, codec.string(w))
end
do
	local h = harness()
	h.run()
	h.greet()
	local id = "\0\0\0\1" .. string.pack(">I4", 1800000000) .. "\1\2\3\4\5\6\7\8"
	local editor = h.client:text(id, Note.body)
	h.run()
	assert(not pcall(editor.insert, -5, "x"), "a place no text has was taken")
	assert(not pcall(editor.delete, 0, 1.5), "a place no text has was taken")
	assert(not pcall(editor.insert, 0, nil :: any), "what is not a string was typed")
	editor.insert(10, "x")
	editor.append("!")
	editor.close()
	h.tell(CELLS, "\0" .. cell_of(id, 3, 17, 2, "hello"))
	local said = #h.self.said
	answer_fetch(h, id)
	h.run()
	local row = h.client:held(id)
	assert(row and (row.held == nil or next(row.held) == nil) and row.asking == nil, "it is held for ever")
	assert(h.last(33), "and asked for for ever")
	assert(zsp.Text.read(h.client:held_text(id, 17) :: any) == "hello!", "what was typed is not what was asked")
	local written = false
	for k = said + 1, #h.self.said do
		written = written or h.self.said[k].kind == CELLS
	end
	assert(written, "and was not written")
end

-- Two editors of a row not yet here: what each does waits for it, and is done, in turn, to the text that came.
do
	local h = harness()
	h.run()
	h.greet()
	local id = "\0\0\0\1" .. string.pack(">I4", 1800000000) .. "\1\2\3\4\5\6\7\9"
	local one, two = h.client:text(id, Note.body), h.client:text(id, Note.body)
	h.run()
	for _, pair in { { one, "X" }, { two, "Y" } } do
		local editor = pair[1] :: any
		editor.delete(0, 1)
		editor.insert(2, pair[2])
	end
	h.tell(CELLS, "\0" .. cell_of(id, 3, 17, 2, "HELLO"))
	answer_fetch(h, id)
	h.run()
	assert(one.read() == "LXYLO", one.read())
	assert(two.read() == "LXYLO", two.read())
	one.close()
	two.close()
end

-- What a node refuses for good is refused here, at once, and nothing is said of it: a change bigger than one frame of a
-- node's, a text in a slot no text goes in, a value or an edit in a slot that is not a whole one, a page of a size that is
-- none, a scope that is none, a device that is none, a method of no name or of one too long.
do
	local h = harness()
	h.run()
	h.greet()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	local said = #h.self.said
	local big = { v = zsp.string(20) }
	local function refused(f: () -> ())
		assert(not pcall(f), "it was not refused")
	end
	refused(function()
		h.client:write(1, function(change)
			for i = 1, 5 do
				change.insert(big, "big", i, { v = string.rep("\0", 900000) })
			end
		end)
	end)
	refused(function()
		h.client:text(id, table.freeze({ slot = 1, text = true, is = "text", encode = tostring, decode = tostring }) :: any)
	end)
	refused(function()
		h.client:write(1, function(change)
			change.set(id, { odd = table.freeze({ slot = 16.5, text = false, is = "string", encode = tostring, decode = tostring }) } :: any, { odd = "x" })
		end)
	end)
	refused(function()
		h.client:write(1, function(change)
			change.edit(id, 17.5, function() end)
		end)
	end)
	refused(function()
		h.client:window({ scope = 1, list = "a", table = Note, size = 1.5 }, function() end)
	end)
	refused(function()
		h.client:window({ scope = -1, list = "a", table = Note }, function() end)
	end)
	refused(function()
		h.client:call(string.rep("d", 31), 1, "m", "")
	end)
	refused(function()
		h.client:call(string.rep("d", 32), 1.5, "m", "")
	end)
	refused(function()
		h.client:serve(1, "", function() end)
	end)
	refused(function()
		h.client:serve(1, string.rep("m", 256), function() end)
	end)
	refused(function()
		h.client:serve(2 ^ 32, "m", function() end)
	end)
	h.run()
	assert(#h.self.said == said, "and something was said")
end

-- An editor's pieces are no longer than a live frame a node carries, however much is typed or deleted at once: they are
-- sealed as they fill, and what is typed is all there, as typed.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:window({ scope = 1, list = "a", table = Note }, function() end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	local editor = h.client:text(id, Note.body)
	for i = 0, 3999 do
		editor.insert(if i % 2 == 0 then 0 else i // 2, if i % 2 == 0 then "a" else "b") -- spans, many
		editor.commit()
	end
	editor.append(string.rep("x", 1048576))
	h.run()
	editor.delete(0, 4000 + 524288)
	editor.close()
	h.run()
	assert(editor.read() == string.rep("x", 524288), "what was typed is not there")
	local pieces = 0
	for _, x in h.self.said do
		if x.kind == 9 then
			assert(#x.body - 16 - 1 - 8 - 16 - 3 <= 65536 - 128, `a live frame of {#x.body} bytes`)
		elseif x.kind == CELLS then
			local r = codec.reader(x.body)
			codec.varint(r)
			while r.pos < r.len do
				local tag = codec.u8(r)
				if tag < 128 then
					codec.take(r, 16)
				end
				codec.take(r, 17)
				local body = codec.bytes(r)
				if tag % 64 == 4 then
					pieces += 1
					assert(#body - 8 <= 65536 - 128, `a piece of {#body} bytes`)
				end
			end
		end
	end
	assert(pieces > 4000 + 16, "it was said in too few pieces")
end

-- The pieces of a text's slot an editor said, in order: their stamps and bodies.
local function pieces_of(h: any, slot: number): { { string } }
	local out = {}
	for _, x in h.self.said do
		if x.kind == CELLS then
			local r = codec.reader(x.body)
			codec.varint(r)
			while r.pos < r.len do
				local tag = codec.u8(r)
				if tag < 128 then
					codec.take(r, 16)
				end
				local at = codec.u8(r)
				local stamp = codec.take(r, 16)
				local body = codec.bytes(r)
				if tag % 64 == 4 and at == slot then
					table.insert(out, { stamp, body })
				end
			end
		end
	end
	return out
end

-- A piece ends where a character does, wherever what is typed or deleted at once is cut: whoever has the pieces so far
-- reads whole characters, and what they type after the last goes after a whole one. Typed in one go, a character at a
-- time, and deleted across many spans, with every place a cut can fall in one.
do
	local text = require("../zsp/text")
	local function fresh(): string
		local out = {}
		for i = 1, 8 do
			out[i] = string.char(math.random(0, 255))
		end
		return table.concat(out)
	end
	for _, one in { "é", "€", "😀" } do
		local width = #one
		for p = 0, width - 1 do
			local h = harness()
			h.run()
			h.greet()
			h.client:window({ scope = 1, list = "a", table = Note }, function() end)
			h.run()
			local id = ""
			h.client:write(1, function(change)
				id = change.insert(Note, "a", 1, { title = "t" })
			end)
			h.run()
			local editor = h.client:text(id, Note.body)
			local typed = string.rep("x", p) .. string.rep(one, math.ceil(140000 / width))
			editor.append(typed)
			editor.commit()
			local left = typed
			if p == 0 then
				-- And one at a time, each a span of its own, and all of it deleted at once.
				for _ = 1, 8000 do
					editor.insert(0, one)
				end
				editor.delete(0, #typed + 8000 * width)
				left = ""
			end
			editor.close()
			h.run()
			assert(editor.read() == left, "what was typed is not there")
			local pieces = pieces_of(h, 17)
			assert(#pieces >= (if p == 0 then 6 else 3), `said in {#pieces} pieces`)
			local t = text.new()
			local was = ""
			for i, piece in pieces do
				text.apply(t, 4, piece[1], piece[2])
				local now = text.read(t)
				assert(utf8.len(now), "a character was cut")
				if i == 1 then
					assert(#now > 0 and string.sub(typed, 1, #now) == now, "the first piece is not what was typed")
				end
				-- Who had this piece last, and typed after it, typed after a whole character, as all the rest find it.
				local other = text.new()
				for k = 1, i do
					text.apply(other, 4, pieces[k][1], pieces[k][2])
				end
				text.insert(other, text.len(other), "X", fresh)
				for k = i + 1, #pieces do
					text.apply(other, 4, pieces[k][1], pieces[k][2])
				end
				assert(utf8.len(text.read(other)), "what was typed after a piece went inside a character")
				was = now
			end
			assert(was == left)
		end
	end
end

-- A stretch of a question that cannot be asked for is refused at once, connected or not, and what was asked stands: it
-- and every other question are asked again down the next pipe, as they were. One whose asker made it nonsense since is
-- faulty, alone, and the rest are asked all the same.
do
	local ASK = 32
	local h = harness()
	h.run()
	local status = ""
	local early = h.client:ask({ scope = 1, table = Note, offset = 3, limit = 5 }, function() end)
	local mine: any = { scope = 1, table = Note, limit = 4 }
	local spoilt = h.client:ask(mine, function(x)
		status = x.status
	end)
	local later = h.client:ask({ scope = 1, table = Note, limit = 6 }, function() end)
	-- A list that is no list is refused as it is asked for, before it is said to anyone, as is a window of one.
	for _, name in { false, 5, {} } do
		assert(not pcall(function()
			h.client:window({ scope = 1, list = name :: any, table = Note }, function() end)
		end))
		assert(not pcall(function()
			h.client:ask({ scope = 1, table = Note, where = zsp.where.in_list(name :: any) }, function() end)
		end))
	end
	assert(not pcall(function()
		h.client:window({ scope = 1, list = nil :: any, table = Note }, function() end)
	end))
	assert(next(h.client.windows) == nil)
	assert(not pcall(early.move, 1, 2 ^ 64))
	local function asks(from: number): { [number]: string }
		local out = {}
		for i = from + 1, #h.self.said do
			local x = h.self.said[i]
			if x.kind == ASK then
				out[codec.varint(codec.reader(x.body))] = x.body
			end
		end
		return out
	end
	local function count(t: { [number]: string }): number
		local n = 0
		for _ in t do
			n += 1
		end
		return n
	end
	local from = #h.self.said
	h.greet()
	h.run()
	local first = asks(from)
	assert(count(first) == 3)
	assert(string.sub(first[1], -3) == "\3\5\0", "the first is not as it was asked")
	assert(not pcall(early.move, -1))
	assert(not pcall(later.move, 0.5))
	h.run()
	assert(count(asks(from)) == 3, "and a stretch that cannot be was asked for")
	mine.limit = -1
	h.self.closed()
	h.run()
	h.laters()
	h.run()
	from = #h.self.said
	h.greet()
	h.run()
	assert(h.client.ready)
	local again = asks(from)
	assert(count(again) == 2, "the rest were not asked again")
	assert(again[1] == first[1] and again[3] == first[3])
	assert(status == "faulty")
	early.move(4, 6)
	h.run()
	assert(string.sub((h.last(ASK) :: any).body, -3) == "\4\6\0")
	assert(not pcall(function()
		h.client:ask({ scope = 1, table = Note, where = zsp.where.in_list(nil :: any) }, function() end)
	end))
	assert(count(h.client.asked) == 3, "a question refused is asked")
	spoilt.stop()
	early.stop()
	later.stop()
end

-- What hears of the pipe hears all of it, whatever one of them does: one that throws does so on a turn of its own, and
-- what came after it down the pipe, the questions asked again and the others that hear, are all as they would be.
do
	local ASK = 32
	local h = harness()
	h.run()
	local heard = {}
	h.client:on("status", function(up)
		if up then
			error("a listener's own", 0)
		end
	end)
	h.client:on("status", function(up)
		table.insert(heard, tostring(up))
	end)
	h.client:ask({ scope = 1, table = Note }, function() end)
	local function frame(kind: number, body: string): string
		local w = codec.writer()
		codec.put_bytes(w, string.char(kind) .. body)
		return codec.string(w)
	end
	local chunk = frame(ROSTER, string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32)) .. frame(12, string.rep("d", 32) .. "\3who")
	local from = #h.self.said
	h.self.receive(chunk) -- the roster and what followed it, at once
	assert(h.client.ready and table.concat(heard, ",") == "false,true", `heard {table.concat(heard, ",")}`)
	assert(#h.client.devices == 1 and h.client.devices[1].subject == "who", "what came after it was lost")
	local fine, why = pcall(h.run)
	assert(not fine and why == "a listener's own", `it was {why}`)
	h.run()
	local asked = false
	for i = from + 1, #h.self.said do
		asked = asked or h.self.said[i].kind == ASK
	end
	assert(asked, "the question was not asked again")
	h.self.receive(frame(12, ""))
	assert(#h.client.devices == 0, "the pipe was not read on")
end

-- Code told of anything is told after all this client does of its own, each alone: what one throws it throws on a turn of
-- its own, and leaves nothing half done, nor anyone else untold. And whatever else is thrown while a frame is read, as by a
-- host, the pipe is read on from the frame after, on a turn of its own, rather than losing the rest.
local function frame_of(kind: number, body: string): string
	local w = codec.writer()
	codec.put_bytes(w, string.char(kind) .. body)
	return codec.string(w)
end
local function synced_of(id: number, lo: string, hi: string): string
	local w = codec.writer()
	codec.put_varint(w, id)
	codec.put_u8(w, 1)
	codec.put_key(w, lo)
	codec.put_key(w, hi)
	codec.put_varint(w, 0)
	codec.put_varint(w, 0)
	return frame_of(SYNCED, codec.string(w))
end
local function cell_of(row: string, kind: number, slot: number, n: number, body: string): string
	local w = codec.writer()
	codec.put(w, string.char(kind) .. row .. string.char(slot) .. string.rep("\0", 15) .. string.char(n))
	codec.put_bytes(w, body)
	return codec.string(w)
end
-- Runs what was put off, and says how many of those threw.
local function thrown(h: any, what: string): number
	local n = 0
	while true do
		local fine, why = pcall(h.run)
		if fine then
			return n
		end
		assert(string.find(tostring(why), what, 1, true), `it was {why}`)
		n += 1
	end
end
local DEVICE = string.rep("d", 32)
do
	-- A follower that throws: every row is put where it goes, and every other follower hears of each, whether the rows
	-- came down the pipe or were written here.
	local h = harness()
	h.run()
	h.greet()
	local shown = 0
	local win = h.client:window({ scope = 1, list = "a", table = Note }, function(st)
		shown = #st.rows
	end)
	h.run()
	local heard = 0
	h.client:follow(function()
		error("a follower's own", 0)
	end)
	h.client:follow(function()
		heard += 1
	end)
	local tag = h.client:_tag(1, "a")
	local function placed(n: number): string
		return cell_of("\0\0\0\1" .. string.rep("\7", 11) .. string.char(n), 2, 1, n, tag .. string.rep("\0", 7) .. string.char(n))
	end
	h.self.receive(frame_of(CELLS, "\0" .. placed(1) .. placed(2)))
	assert(#win.entries() == 2, "the rows were not put where they go")
	assert(heard == 2, "a follower was not told")
	h.client:write(1, function(change)
		change.insert(Note, "a", 9, { title = "w" })
	end)
	assert(#win.entries() == 3 and heard == 3)
	assert(thrown(h, "a follower's own") == 3)
	assert(shown == 3)
end
do
	-- A call told it is lost that throws: every other call is told, the windows and questions are stale, "status" is told,
	-- and the pipe is dialled again.
	local h = harness()
	h.run()
	h.greet()
	local up = true
	h.client:on("status", function(x)
		up = x
	end)
	local status = ""
	h.client:window({ scope = 1, list = "a", table = Note }, function(st)
		status = st.status
	end)
	h.run()
	local page, _, lo, hi = watch_of(h.last(WATCH))
	h.self.receive(synced_of(page, lo, hi))
	h.run()
	assert(status == "ready")
	local one, two = h.client:call(DEVICE, 1, "m", "x"), h.client:call(DEVICE, 1, "m", "x")
	one.on_fault = function()
		error("a call's own", 0)
	end
	local fault = ""
	two.on_fault = function(f)
		fault = f
	end
	h.run()
	local waits = #h.self.waits
	h.self.closed()
	assert(fault == "lost" and not up, `told {fault} and {up}`)
	assert(#h.self.waits == waits + 1, "the pipe was not dialled again")
	assert(thrown(h, "a call's own") == 1)
	assert(status == "stale")
	h.laters()
	h.run()
	assert(h.self.connects == 2)
end
do
	-- An observer that throws: every other observer, window and question is told, now and later; and a client closed
	-- while one would throw is closed whole, its pipe let go of and what was asked once answered.
	local ASK = 32
	local h = harness()
	h.run()
	h.greet()
	local throwing = false
	local second, other, answered = 0, 0, 0
	h.client:window({ scope = 1, list = "a", table = Note }, function()
		if throwing then
			error("an observer's own", 0)
		end
	end)
	h.client:window({ scope = 1, list = "a", table = Note }, function()
		second += 1
	end)
	h.client:window({ scope = 1, list = "b", table = Note }, function()
		other += 1
	end)
	h.client:ask({ scope = 1, table = Note }, function()
		answered += 1
	end)
	h.run()
	local pages = {}
	for _, x in h.self.said do
		if x.kind == WATCH then
			table.insert(pages, { watch_of(x) })
		end
	end
	local ask_id = codec.varint(codec.reader((h.last(ASK) :: any).body))
	second, other, answered, throwing = 0, 0, 0, true
	local w = codec.writer()
	codec.put_varint(w, ask_id)
	codec.put_u8(w, 1)
	for _ = 1, 4 do
		codec.put_varint(w, 0)
	end
	local answer = frame_of(ANSWER, codec.string(w))
	for round = 1, 2 do
		local chunk = {}
		for _, p in pages do
			table.insert(chunk, synced_of(p[1], p[3], p[4]))
		end
		h.self.receive(table.concat(chunk) .. answer)
		assert(thrown(h, "an observer's own") == 1)
		assert(second == round and other == round and answered == round, `told {second} {other} {answered}`)
	end
	local fetched = false
	coroutine.wrap(function()
		h.client:fetch({ scope = 1, table = Note })
		fetched = true
	end)()
	h.run()
	h.self.receive(synced_of(pages[1][1], pages[1][3], pages[1][4]))
	local closes = h.self.closes
	h.client:close()
	assert(h.self.closes == closes + 1, "the pipe was not let go of")
	assert(h.self.timers == 0, "something was left to be done later")
	assert(thrown(h, "an observer's own") == 2) -- as it was when closed, and once its pipe was let go of
	assert(fetched, "what was asked once was not answered")
end
do
	-- A reader of a call that throws keeps nothing: what came is credited back, so the call goes on.
	local FLOW = 16
	local h = harness()
	h.run()
	h.greet()
	local call = h.client:call(DEVICE, 1, "m", "x")
	call.on_data = function()
		error("a reader's own", 0)
	end
	h.run()
	local function flow(kind: number, body: string): string
		local w = codec.writer()
		codec.put_varint(w, 1 * 2 + 1)
		codec.put_u8(w, kind)
		return frame_of(FLOW, codec.string(w) .. body)
	end
	local from = #h.self.said
	h.self.receive(flow(0, string.rep("x", 1000)) .. flow(0, string.rep("y", 10)))
	assert(thrown(h, "a reader's own") == 2)
	local credited = 0
	for i = from + 1, #h.self.said do
		local x = h.self.said[i]
		if x.kind == FLOW then
			local r = codec.reader(x.body)
			if codec.varint(r) == 2 and codec.u8(r) == 4 then
				credited += codec.varint(r)
			end
		end
	end
	assert(credited == 1010, "what came was not credited back")
end
do
	-- Whoever waits for a write that throws: every write acknowledged is let go of, whoever waits for each is told, and
	-- none of them is said again down the next pipe.
	local h = harness()
	h.run()
	h.greet()
	local told = 0
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "one" })
	end, function()
		error("a waiter's own", 0)
	end)
	h.client:write(1, function(change)
		change.insert(Note, "a", 2, { title = "two" })
	end, function()
		told += 1
	end)
	h.run()
	local w = codec.writer()
	codec.put_varint(w, 2)
	h.self.receive(frame_of(ACK, codec.string(w)))
	assert(#h.client.pending == 0, "what was acknowledged is pending still")
	assert(thrown(h, "a waiter's own") == 1)
	assert(told == 1, "whoever waited for the second was not told")
	h.self.closed()
	h.run()
	h.laters()
	h.run()
	local from = #h.self.said
	h.greet()
	for i = from + 1, #h.self.said do
		assert(h.self.said[i].kind ~= CELLS, "what was acknowledged was said again")
	end
end
do
	-- What a host throws while a frame is read: the pipe is read on from the frame after it.
	local CALL = 15
	local h = harness()
	h.run()
	h.greet()
	local served = 0
	h.client:serve(1, "m", function()
		served += 1
	end)
	local function call_of(id: number): string
		local w = codec.writer()
		codec.put_varint(w, id)
		codec.put(w, string.rep("d", 32))
		codec.put_varint(w, 1)
		codec.put_bytes(w, "m")
		codec.put_bytes(w, "")
		return frame_of(CALL, codec.string(w) .. "x")
	end
	h.self.clock = function(): number
		error("a host's own", 0)
	end
	local fine, why = pcall(h.self.receive, call_of(1) .. frame_of(12, string.rep("d", 32) .. "\3who"))
	assert(not fine and why == "a host's own", `it was {why}`)
	h.self.clock = function(): number
		return 1800000000
	end
	h.run()
	assert(#h.client.devices == 1, "what came after it was lost")
	h.self.receive(call_of(2) .. frame_of(12, ""))
	assert(h.client.ready and #h.client.devices == 0 and served == 1 and h.self.closes == 0, "the pipe was not read on")
end
-- Nothing is told to what was stopped, cancelled or closed since, even while others are being told, nor told as it was
-- once it is otherwise.
do
	-- An observer that closes the client: the rest hear of it as it is then, once, and never as it was.
	local h = harness()
	h.run()
	h.greet()
	local log: { string } = {}
	h.client:on("status", function(up)
		table.insert(log, `status {up}`)
	end)
	local armed = false
	for _, name in { "one", "two" } do
		h.client:window({ scope = 1, list = "a", table = Note }, function(st)
			table.insert(log, `{name} {st.status}`)
			if armed and st.status == "ready" then
				armed = false
				h.client:close()
				table.insert(log, "closed")
			end
		end)
	end
	h.client:window({ scope = 1, list = "b", table = Note }, function(st)
		table.insert(log, `other {st.status}`)
	end)
	h.run()
	local chunk = {}
	for _, x in h.self.said do
		if x.kind == WATCH then
			local id, _, lo, hi = watch_of(x)
			table.insert(chunk, synced_of(id, lo, hi))
		end
	end
	table.clear(log)
	armed = true
	h.self.receive(table.concat(chunk))
	h.run()
	local closed = table.find(log, "closed") :: number
	assert(closed, table.concat(log, ","))
	local seen: { [string]: boolean } = {}
	for i, line in log do
		assert(not seen[line], `{line} twice: {table.concat(log, ",")}`)
		seen[line] = true
		if i > closed then
			assert(string.sub(line, -5) ~= "ready" or line == "other ready", `{line} after it closed: {table.concat(log, ",")}`)
		end
	end
	assert(seen["other stale"] and (seen["one stale"] and seen["two stale"]), table.concat(log, ","))
end
do
	-- A listener of "status" that closes the client: the rest are told it is down, not that it is up.
	local h = harness()
	h.run()
	local log: { string } = {}
	local function listener(up: boolean, name: string)
		table.insert(log, `{name} {up}`)
		if up then
			h.client:close()
		end
	end
	-- Whichever is told first closes the client; the other is told it is down.
	h.client:on("status", function(up)
		listener(up, "a")
	end)
	h.client:on("status", function(up)
		listener(up, "b")
	end)
	h.greet()
	h.run()
	local trues = 0
	for _, line in log do
		if string.find(line, "true", 1, true) then
			trues += 1
		end
	end
	assert(trues == 1, `told {table.concat(log, ",")}`)
	assert(string.find(log[#log], "false", 1, true), `told {table.concat(log, ",")}`)
end
do
	-- Observers, listeners and followers stopped by one told before them are not told; and followers are told nothing more
	-- of what a frame says once one of them closes the client.
	local h = harness()
	h.run()
	h.greet()
	local armed = false
	local told = { 0, 0 }
	local handles: { any } = {}
	for i = 1, 2 do
		handles[i] = h.client:window({ scope = 1, list = "a", table = Note }, function()
			if armed then
				told[i] += 1
				handles[3 - i].stop() -- whichever is told first stops the other
			end
		end)
	end
	local heard = 0
	local offs: { () -> () } = {}
	for i = 1, 2 do
		offs[i] = h.client:on("status", function(up)
			if not up then
				heard += 1
				offs[3 - i]()
			end
		end)
	end
	h.run()
	heard = 0
	local id, _, lo, hi = watch_of(h.last(WATCH))
	armed = true
	h.self.receive(synced_of(id, lo, hi))
	h.run()
	assert(told[1] + told[2] == 1, `told {told[1]} and {told[2]}`)
	local followed = 0
	local unfollow = function() end
	h.client:follow(function()
		followed += 1
		unfollow()
		if followed == 1 then
			h.client:close()
		end
	end)
	unfollow = h.client:follow(function()
		followed += 100
	end)
	local tag = h.client:_tag(1, "a")
	local function placed(n: number): string
		return cell_of("\0\0\0\1" .. string.rep("\7", 11) .. string.char(n), 2, 1, n, tag .. string.rep("\0", 7) .. string.char(n))
	end
	h.self.receive(frame_of(CELLS, "\0" .. placed(1) .. placed(2) .. placed(3)))
	h.run()
	assert(followed == 1, `followed {followed}`)
	assert(heard == 1, `{heard} heard it was down`)
end
do
	-- A call that could not be made is told so on a turn of its own, unless it is cancelled first; and a client closed
	-- first tells it then, as it does every call it had.
	local h = harness()
	h.run()
	local told: { string } = {}
	local one = h.client:call(DEVICE, 1, "m", "x")
	one.on_fault = function(f)
		table.insert(told, `one {f}`)
	end
	one.cancel()
	local two = h.client:call(DEVICE, 1, "m", "x")
	two.on_fault = function(f)
		table.insert(told, `two {f}`)
	end
	h.run()
	assert(table.concat(told, ",") == "two unreachable", table.concat(told, ","))
	h.self.closed() -- and with no pipe to let go of, as while one is dialled again
	h.run()
	local three = h.client:call(DEVICE, 1, "m", "x")
	three.on_fault = function(f)
		table.insert(told, `three {f}`)
	end
	h.client:close()
	assert(table.concat(told, ",") == "two unreachable,three unreachable", "it was not told as the client closed")
	h.run()
	assert(#told == 2, "it was told again")
end
do
	-- Nor is a call that is lost told so once cancelled by another told first.
	local h = harness()
	h.run()
	h.greet()
	local told: { string } = {}
	local calls = { h.client:call(DEVICE, 1, "m", "x"), h.client:call(DEVICE, 1, "m", "x") }
	for i = 1, 2 do
		calls[i].on_fault = function(f)
			table.insert(told, `{i} {f}`)
			calls[3 - i].cancel() -- whichever is told first
		end
	end
	h.run()
	h.self.closed()
	h.run()
	assert(#told == 1, table.concat(told, ","))
end
do
	-- What waits for this client and is let be by whoever ran it, closed or cancelled, is let be by this client too.
	local h = harness()
	h.run()
	h.greet()
	local waiting = coroutine.create(function()
		h.client:fetch({ scope = 1, table = Note })
	end)
	coroutine.resume(waiting)
	h.run()
	coroutine.close(waiting)
	local w = codec.writer()
	codec.put_varint(w, codec.varint(codec.reader((h.last(FETCH) :: any).body)))
	codec.put_u8(w, 1)
	for _ = 1, 4 do
		codec.put_varint(w, 0)
	end
	h.self.receive(frame_of(ANSWER, codec.string(w)))
	h.run()
	local asking = coroutine.create(function()
		h.client:request(DEVICE, 1, "m", "x")
	end)
	coroutine.resume(asking)
	coroutine.close(asking)
	h.client:close()
	h.run()
end
do
	-- A window stopped, and let go of, asks for nothing more of what it was stopped on.
	local h = harness()
	h.run()
	h.greet()
	local win = h.client:window({ scope = 1, list = "a", table = Note, size = 2 }, function() end)
	h.run()
	local id, _, lo, hi = watch_of(h.last(WATCH))
	local w = codec.writer()
	codec.put_varint(w, id)
	codec.put_u8(w, 1)
	codec.put_key(w, lo)
	codec.put_key(w, hi)
	codec.put_varint(w, 5)
	codec.put_varint(w, 5)
	h.self.receive(frame_of(SYNCED, codec.string(w)))
	h.run()
	win.stop()
	h.laters()
	h.run()
	local from = #h.self.said
	win.load_after()
	win.load_before()
	win.visible(1, 2)
	h.run()
	assert(#h.self.said == from, "a window let go of asked for more")
end
do
	-- Questions asked meanwhile, as by code that waited for one asked once, are asked once each.
	local ASK = 32
	local h = harness()
	h.run()
	for _ = 1, 5 do
		h.client:ask({ scope = 1, table = Note }, function() end)
	end
	for _ = 1, 5 do
		coroutine.wrap(function()
			h.client:fetch({ scope = 99, table = Note })
			for _ = 1, 10 do
				h.client:ask({ scope = 1, table = Note }, function() end)
			end
		end)()
	end
	local from = #h.self.said
	h.greet()
	h.run()
	local counts: { [number]: number } = {}
	local n = 0
	for i = from + 1, #h.self.said do
		local x = h.self.said[i]
		if x.kind == ASK then
			local id = codec.varint(codec.reader(x.body))
			if not counts[id] then
				n += 1
			end
			counts[id] = (counts[id] or 0) + 1
		end
	end
	assert(n == 55, `{n} were asked`)
	for id, k in counts do
		assert(k == 1, `question {id} was asked {k} times`)
	end
end
do
	-- What waited for this client goes on on a turn of its own, as a promise kept: and what it throws then is thrown,
	-- rather than lost with the thread.
	local h = harness()
	h.run()
	h.greet()
	local went = false
	coroutine.wrap(function()
		h.client:fetch({ scope = 1, table = Note })
		went = true
		error("a waiter's own", 0)
	end)()
	h.run()
	local w = codec.writer()
	codec.put_varint(w, codec.varint(codec.reader((h.last(FETCH) :: any).body)))
	codec.put_u8(w, 1)
	for _ = 1, 4 do
		codec.put_varint(w, 0)
	end
	h.self.receive(frame_of(ANSWER, codec.string(w)))
	assert(not went, "it went on in the middle of what this client did")
	assert(thrown(h, "a waiter's own") == 1)
	assert(went)
end
do
	-- Nor is one asked meanwhile by this client itself, as for an editor's row that nothing shows once its question is
	-- denied on the pipe come up.
	local ASK = 32
	local h = harness()
	h.run()
	local function roster(scopes: { number }): string
		local out = string.rep("\0", 8)
		for _, n in scopes do
			out ..= string.char(n) .. "\7" .. string.rep("k", 32)
		end
		return out
	end
	h.tell(ROSTER, roster({ 1, 2 }))
	h.client:ask({ scope = 2, table = Note }, function() end)
	h.run()
	local row = "\0\0\0\1" .. string.rep("\7", 12)
	local w = codec.writer()
	codec.put_varint(w, codec.varint(codec.reader((h.last(ASK) :: any).body)))
	codec.put_u8(w, 1)
	codec.put_varint(w, 1)
	codec.put_varint(w, 0)
	codec.put_varint(w, 1)
	codec.put(w, row)
	codec.put_varint(w, 0)
	h.tell(ANSWER, codec.string(w))
	local editor = h.client:text(row, Note.body)
	h.run()
	h.self.closed()
	h.run()
	h.laters()
	h.run()
	local from = #h.self.said
	h.tell(ROSTER, roster({ 1 }))
	local counts: { [number]: number } = {}
	local n = 0
	for i = from + 1, #h.self.said do
		local x = h.self.said[i]
		if x.kind == ASK then
			local id = codec.varint(codec.reader(x.body))
			if not counts[id] then
				n += 1
			end
			counts[id] = (counts[id] or 0) + 1
		end
	end
	assert(n == 1, "the editor's row was not asked for")
	for id, k in counts do
		assert(k == 1, `question {id} was asked {k} times`)
	end
	editor.close()
end

-- A row an editor has open that moves within its window, or from one window to another, is never without one to show
-- it: no question is asked for it, as one would be once nothing shows it.
do
	local ASK, UNASK = 32, 33
	local h = harness()
	h.run()
	h.greet()
	h.client:window({ scope = 1, list = "a", table = Note }, function() end)
	h.client:window({ scope = 1, list = "b", table = Note }, function() end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 10, { title = "t" })
	end)
	h.run()
	local editor = h.client:text(id, Note.body)
	h.run()
	local from = #h.self.said
	h.client:write(1, function(change)
		change.place(id, "a", 20)
	end)
	h.run()
	h.client:write(1, function(change)
		change.place(id, "b", 1)
	end)
	h.run()
	for i = from + 1, #h.self.said do
		local kind = h.self.said[i].kind
		assert(kind ~= ASK and kind ~= FETCH, `said {kind}`)
	end
	assert(next(h.client.asked) == nil)
	-- And one that goes from every window is asked for, while it is open.
	h.client:write(1, function(change)
		change.place(id, "c", 1)
	end)
	h.run()
	assert(h.last(ASK) and next(h.client.asked) ~= nil)
	editor.close()
	h.run()
	assert(h.last(UNASK))
end

-- An editor of a row held for nothing but what this client wrote in another of its columns waits, as for one not held at
-- all, for the row: what it does is done to the text the row has.
do
	local h = harness()
	h.run()
	h.greet()
	local id = "\0\0\0\1" .. string.pack(">I4", 1800000000) .. "\1\2\3\4\5\6\10\11"
	h.client:write(1, function(change)
		change.set(id, Note, { title = "t" })
	end)
	h.run()
	local editor = h.client:text(id, Note.body)
	h.run()
	editor.delete(0, 5)
	editor.insert(0, "HELLO!")
	h.tell(CELLS, "\0" .. cell_of(id, 3, 17, 2, "hello"))
	answer_fetch(h, id)
	h.run()
	assert(editor.read() == "HELLO!", editor.read())
	editor.close()
end

-- Writing nothing is still done; clearing a text says so.
do
	local h = harness()
	h.run()
	h.greet()
	local done = 0
	h.client:write(1, function() end, function()
		done += 1
	end)
	h.run()
	assert(done == 1)
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t", body = "x" })
	end)
	h.run()
	local before = #h.self.said
	h.client:write(1, function(change)
		change.set(id, Note, { body = "" })
	end)
	h.run()
	assert(#h.self.said > before and (h.last(CELLS) :: any), "said")
	assert(not pcall(function()
		h.client:write(1, function(change)
			change.set(id, Note, { title = string.rep("x", 1048576) })
		end)
	end), "too much is refused before it is written")
end

-- Nonsense from the pipe ends the pipe and nothing else: a length longer than any frame's, a frame of nothing, a frame cut
-- short, a varint of more bytes than any. And it is as lost as any pipe: dialled again, and all is as it was.
do
	for _, nonsense in { string.rep("\128", 310) .. "\0", "\0", "\3\2\0\0", "\12\8" .. string.rep("\129", 10) .. "\1" } do
		local h = harness()
		h.run()
		h.greet()
		h.self.receive(nonsense)
		assert(h.self.closes == 1, "the pipe was not let go of")
		assert(not h.client.ready, "and it is not connected")
		h.laters()
		h.run()
		assert(h.self.connects == 2, "dialled again")
		h.greet()
		assert(h.client.ready)
		local call = h.client:call(string.rep("d", 32), 1, "m", "")
		assert(not pcall(call.send, string.rep("x", 262145)), "a message too big for any window is refused at once")
	end
	-- What does not decode is said to be so, as nothing else is: so that it is told from a fault of the reader's own.
	local function malformed(f: (codec.Reader) -> any, bytes: string): boolean
		local fine, why = pcall(f, codec.reader(bytes))
		return not fine and why == codec.Malformed
	end
	assert(malformed(codec.varint, string.rep("\129", 200) .. "\1"), "a varint of more than ten bytes")
	assert(malformed(codec.varint, string.rep("\255", 7) .. "\16"), "a varint beyond 2^53")
	assert(not malformed(codec.varint, string.rep("\255", 7) .. "\15"), "and not one below it")
	assert(malformed(codec.key, string.char(50) .. string.rep("A", 50)), "a key longer than 40 bytes")
	assert(malformed(codec.u8, ""), "a byte that is not there")
	local w = codec.writer()
	codec.put(w, string.rep("x", 120))
	assert(not pcall(codec.put_varint, w, 2 ^ 56), "no varint is written of what none is read as")
	codec.put_varint(w, 2 ^ 53 - 1)
	assert(codec.varint({ buf = w.buf, pos = 120, len = w.pos }) == 2 ^ 53 - 1)
end

-- What a pipe says after it was let go of, as by whoever was told of an error, is not heard: a client that was closed is
-- not connected again by a roster that followed.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:on("error", function()
		h.client:close()
	end)
	local function frame(kind: number, body: string): string
		local w = codec.writer()
		codec.put_bytes(w, string.char(kind) .. body)
		return codec.string(w)
	end
	h.self.receive(frame(ERROR, "\4") .. frame(ROSTER, string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32)))
	h.run()
	assert(not h.client.ready, "connected by what was said after it was closed")
end

-- A cell no node could have sent is nonsense, and ends the pipe rather than be looked through: a bundle that says it holds
-- more stamps than it has, or is too short to say how many; a placement too short to say where; a value where only
-- placements go. What came before it is shown, as it is held.
do
	local function cell(row: string, kind: number, slot: number, n: number, body: string): string
		local w = codec.writer()
		codec.put(w, string.char(kind) .. row .. string.char(slot) .. string.rep("\0", 15) .. string.char(n))
		codec.put_bytes(w, body)
		return codec.string(w)
	end
	for _, bad in {
		function(row: string): string
			return cell(row, 4, 17, 2, string.rep("p", 8)) .. cell("", 5 + 128, 17, 3, "\128\0\0\0")
		end,
		function(row: string): string
			return cell(row, 5, 17, 3, "ab")
		end,
		function(row: string): string
			return cell(row, 2, 1, 3, string.rep("t", 10))
		end,
		function(row: string): string
			return cell(row, 3, 3, 3, "x")
		end,
	} do
		local h = harness()
		h.run()
		h.greet()
		local seen: any
		h.client:window({ scope = 1, list = "a", table = Note }, function(st)
			seen = st
		end)
		h.run()
		local one, two = "\0\0\0\1" .. string.rep("1", 12), "\0\0\0\1" .. string.rep("2", 12)
		h.tell(CELLS, "\0" .. cell(one, 2, 1, 1, h.client:_tag(1, "a") .. codec.u64(1)) .. bad(two))
		assert(h.self.closes == 1, "the pipe was not let go of")
		assert(#seen.rows == 1, "what came before it was not shown")
	end
end

-- A client that is closed leaves nothing to be done later, whatever was to be: a window to let go of, a piece to seal,
-- live text to give up on. What an editor had typed is said first, sealed.
do
	local h = harness()
	h.run()
	h.greet()
	local list = h.client:window({ scope = 1, list = "a", table = Note }, function() end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	local editor = h.client:text(id, Note.body)
	editor.append("typed")
	h.run()
	-- Live text, which is given up on if never sealed.
	h.tell(9, id .. "\17" .. string.rep("v", 8) .. "\0" .. string.rep("\0", 16) .. "\1\0\0\2hi")
	list.stop()
	assert(h.self.timers >= 3, `{h.self.timers} things to do`)
	local function cells(): number
		local n = 0
		for _, x in h.self.said do
			n += if x.kind == CELLS then 1 else 0
		end
		return n
	end
	local before = cells()
	h.client:close()
	assert(h.self.timers == 0, "something was left to be done")
	assert(cells() == before + 1, "what was typed was not said")
end

-- A node that refuses this client, or speaks another language, closes it: questions asked once are answered as far as
-- they got, and nothing is left to be done later, nor dialled again.
do
	for _, code in { 2, 3 } do
		local h = harness()
		h.run()
		h.greet()
		local got: any = nil
		coroutine.wrap(function()
			got = h.client:fetch({ scope = 1, table = Note })
		end)()
		h.run()
		h.tell(ERROR, string.char(code))
		assert(got and got.status == "loading", "what was asked once was never answered")
		assert(not h.client.ready and h.self.timers == 0, "something was left to be done")
		h.laters()
		h.run()
		assert(h.self.connects == 1, "and it was dialled again")
	end
end

-- A call made before the node has said what this client may do cannot be made, and is told so as it was when it was
-- made, though the node says it before the call is told.
do
	local h = harness()
	h.run()
	local call = h.client:call(string.rep("d", 32), 1, "m", "")
	local fault = ""
	call.on_fault = function(f)
		fault = f
	end
	h.greet()
	assert(fault == "unreachable", `told {fault}`)
end

-- A client that is closed is not connected, says so, and what it was calling is lost, at once: whether or not its host
-- says the pipe closed, as this one does not.
do
	local h = harness()
	h.run()
	h.greet()
	local told = {}
	h.client:on("status", function(up)
		table.insert(told, tostring(up))
	end)
	local call = h.client:call(string.rep("d", 32), 1, "m", "x")
	local fault = ""
	call.on_fault = function(f)
		fault = f
	end
	h.run()
	h.client:close()
	h.run()
	assert(not h.client.ready, "it is connected")
	assert(table.concat(told :: any, " ") == "true false", "and does not say otherwise")
	assert(fault == "lost", `what it was calling is {fault}`)
	h.laters()
	h.run()
	assert(h.self.connects == 1, "and it dials again")
end

-- One function that observes, hears or follows twice is two that do: stopping one leaves the other.
do
	local h = harness()
	h.run()
	h.greet()
	local heard, seen, followed = 0, 0, 0
	local function hear()
		heard += 1
	end
	local function see()
		seen += 1
	end
	local function follow()
		followed += 1
	end
	local stop_hearing = h.client:on("error", hear)
	h.client:on("error", hear)
	local one = h.client:window({ scope = 1, list = "a", table = Note }, see)
	h.client:window({ scope = 1, list = "a", table = Note }, see)
	local stop_following = h.client:follow(follow)
	h.client:follow(follow)
	h.run()
	stop_hearing()
	one.stop()
	stop_following()
	heard, seen, followed = 0, 0, 0
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "t" })
	end)
	h.tell(ERROR, "\4")
	h.run()
	assert(heard == 1 and seen == 1 and followed == 1, `heard {heard}, seen {seen}, followed {followed}`)
end

-- What is sent for an answer waits for it, and what another answer shows outlives the one that stops.
do
	local ASK, UNASK, ANSWER = 32, 33, 34
	local h = harness()
	h.run()
	h.greet()
	local function row(id: string, n: number): string
		local w = codec.writer()
		codec.put_u8(w, 3) -- a value, and a row first named
		codec.put(w, id)
		codec.put_u8(w, 16)
		codec.put(w, string.rep("\0", 15) .. string.char(n))
		codec.put_bytes(w, "title " .. n)
		return codec.string(w)
	end
	local function answer(id: number, ids: { string })
		local w = codec.writer()
		codec.put_varint(w, id)
		codec.put_u8(w, 1)
		codec.put_varint(w, #ids)
		codec.put_varint(w, 0)
		codec.put_varint(w, #ids)
		codec.put(w, table.concat(ids))
		codec.put_varint(w, 0)
		h.tell(ANSWER, codec.string(w))
	end
	local function flags(id: number, f: number)
		h.tell(ANSWER, string.char(id, f) .. if f == 8 then "\42" else "")
	end
	local one, two = string.rep("1", 16), string.rep("2", 16)
	local a, b
	local first = h.client:ask({ scope = 1, table = Note }, function(s)
		a = s
	end)
	local second = h.client:ask({ scope = 1, table = Note, where = zsp.where.is("title", "x"), limit = 7 }, function(s)
		b = s
	end)
	h.run()
	assert(a.status == "loading" and h.last(ASK))
	flags(1, 8)
	assert(a.status == "indexing" and a.progress == 0.42)
	h.tell(CELLS, "\0" .. row(one, 1) .. row(two, 2))
	assert(#a.rows == 0)
	answer(1, { one })
	assert(a.status == "ready" and #a.rows == 1 and a.rows[1].title == "title 1" and a.total == 1)
	assert(h.client.rows[two] == nil, "what no answer shows is not held")
	local was = a
	h.tell(CELLS, "\0" .. row(one, 9))
	assert(a ~= was and a.rows[1].title == "title 9", "and what one does is kept up")
	first.stop()
	h.run()
	assert(h.last(UNASK))
	answer(2, { one }) -- the node says this before it knows, so it does not send the row
	assert(b.rows[1].title == "title 9")
	flags(1, 16)
	assert(b.rows[1].title == "title 9" and h.client.rows[one])
	-- Asked again down a new pipe, and over what was.
	h.self.closed()
	h.run()
	assert(b.status == "stale" and #b.rows == 1)
	local before = #h.self.said
	for _, f in h.self.later do
		f()
	end
	h.run()
	h.greet()
	local again = 0
	for i = before + 1, #h.self.said do
		again += if h.self.said[i].kind == ASK then 1 else 0
	end
	assert(again == 1)
	second.move(7)
	h.run()
	local r = codec.reader((h.last(ASK) :: any).body)
	assert(codec.varint(r) == 2 and string.sub((h.last(ASK) :: any).body, -3) == "\7\7\0")
	flags(2, 2)
	assert(b.status == "denied" and #b.rows == 0 and next(h.client.rows) == nil)
	second.stop()
	second.stop()
	flags(2, 16)
	assert(next(h.client.asked) == nil)
	-- One that is stopped is not asked again when it might have been.
	local third = h.client:ask({ scope = 1, table = Note }, function(s)
		a = s
	end)
	flags(3, 2)
	third.stop()
	h.run()
	local said = #h.self.said
	local function scopes(...: number)
		local w = codec.writer()
		codec.put(w, string.rep("\0", 8))
		for _, scope in { ... } do
			codec.put_varint(w, scope)
			codec.put(w, "\7" .. string.rep("k", 32))
		end
		h.tell(ROSTER, codec.string(w))
	end
	scopes(1)
	for i = said + 1, #h.self.said do
		assert(h.self.said[i].kind ~= ASK)
	end
	flags(3, 17)
	assert(next(h.client.asked) == nil)
	-- One that needs to read what cannot be is denied, and asked once it can.
	local w = zsp.where
	local joined = h.client:ask({ scope = 1, table = Note, where = w.refers("title", 2, w.in_list("inbox"), Note) }, function(s)
		a = s
	end)
	h.run()
	assert(a.status == "denied")
	said = #h.self.said
	scopes(1, 2)
	h.run()
	assert(h.self.said[#h.self.said].kind == ASK and #h.self.said == said + 1)
	joined.stop()
	flags(4, 16)
	-- A question that makes no sense here is an error here.
	assert(not pcall(function()
		h.client:ask({ scope = 1, table = Note, where = zsp.where.is("nothing", 1) }, function() end)
	end))
	assert(next(h.client.asked) == nil)
	-- What is asked once is answered once, down whichever pipe, and let go of.
	local got: any
	local function fetch()
		coroutine.wrap(function()
			got = h.client:fetch({ scope = 1, table = Note })
		end)()
		h.run()
	end
	fetch()
	local FETCH = 35
	assert(not got and h.last(FETCH))
	local id = codec.varint(codec.reader((h.last(FETCH) :: any).body))
	flags(id, 8)
	assert(not got)
	h.self.closed()
	h.run()
	before = #h.self.said
	for _, f in h.self.later do
		f()
	end
	h.run()
	h.greet()
	assert(h.self.said[#h.self.said].kind == FETCH)
	h.tell(CELLS, "\0" .. row(one, 4))
	do
		local w = codec.writer()
		codec.put_varint(w, id)
		codec.put(w, "\33\1\0\1" .. one .. "\0")
		h.tell(ANSWER, codec.string(w))
	end
	assert(got.status == "ready" and got.rows[1].title == "title 4" and got.total == 1)
	assert(h.client.rows[one] == nil and h.client.asked[id] == nil)
	got = nil
	fetch()
	flags(id + 1, 2)
	assert(got.status == "denied" and #got.rows == 0)
	coroutine.wrap(function()
		got = h.client:fetch({ scope = 5, table = Note })
	end)()
	assert(got.status == "denied")
	-- A scope that cannot be read is known to be.
	h.client:ask({ scope = 5, table = Note }, function(s)
		a = s
	end)
	assert(a.status == "denied")
end

-- Whose a row is, is shown and can be asked about; and when it is another's after all, or by another name, so shown.
do
	local AUTHOR, CALL, SERVE, ASK = 17, 15, 14, 32
	local Signed = { title = zsp.string(16), by = zsp.author(16), body = zsp.text(17), writers = zsp.authors(17) }
	local h = harness()
	h.run()
	assert(string.sub(h.self.said[1].body, 1, 2) == "\1\4", "it wants to be told")
	h.tell(ROSTER, string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32) .. "\2\135" .. string.rep("k", 32))
	local me: any
	h.client:on("self", function(who)
		me = who
	end)
	h.tell(AUTHOR, "\0" .. string.rep("d", 32) .. "\2me")
	assert(me.subject == "me" and me.id == string.rep("d", 32))
	local shown: any, plain: any
	h.client:window({ scope = 2, list = "a", table = Signed }, function(s)
		shown = s
	end)
	h.client:window({ scope = 1, list = "a", table = Signed }, function(s)
		plain = s
	end)
	h.run()
	local mine, theirs = "", ""
	h.client:write(2, function(change)
		mine = change.insert(Signed, "a", 1, { title = "t" })
	end)
	h.client:write(1, function(change)
		theirs = change.insert(Signed, "a", 1, { title = "t" })
	end)
	h.run()
	assert(shown.rows[1].by == "me" and #shown.rows[1].writers == 0)
	assert(plain.rows[1].by == nil, "where nobody is told, neither is this")
	local editor = h.client:text(mine, Signed.body)
	editor.append("typed")
	editor.close()
	h.run()
	assert(shown.rows[1].writers[1] == "me")
	-- And in a document: whose its title and its text are, by name, not what is in them.
	local doc = zsp.mirror.open(h.client, {
		scope = 2,
		name = "signed",
		schema = zsp.mirror.map({ title = zsp.string(16), by = zsp.author(16), body = zsp.text(17), writers = zsp.authors(17) }),
	})
	h.run()
	doc.set({ title = "t", body = "typed" })
	h.run()
	local st = doc.state()
	assert(st.title == "t" and st.body == "typed")
	assert(st.by == "me", `the title is mine, not {tostring(st.by)}`)
	assert(#st.writers == 1 and st.writers[1] == "me", "and the text")
	doc.stop()
	assert(not pcall(function()
		h.client:write(2, function(change)
			change.set(mine, Signed, { by = "you" })
		end)
	end))

	local row = "\0\0\0\2" .. string.rep("r", 12)
	local function cell(kind: number, slot: number, n: number, body: string, author: string): string
		local w = codec.writer()
		codec.put(w, string.char(kind + 64) .. row .. string.char(slot) .. string.rep("\0", 15) .. string.char(n))
		codec.put_bytes(w, body)
		codec.put(w, author)
		return codec.string(w)
	end
	local function send(a: string, b: string)
		h.tell(CELLS, "\0" .. cell(2, 1, 1, h.client:_tag(2, "a") .. codec.u64(2), a) .. cell(3, 16, 2, "theirs", b) .. cell(3, 17, 3, "x", a) .. cell(4, 17, 4, codec.u64(1) .. "\1\0\0\1y", b))
	end
	h.tell(AUTHOR, "\1" .. string.rep("e", 32) .. "\3zoe")
	h.tell(AUTHOR, "\2" .. string.rep("e", 32) .. "\3ann")
	send("\1", "\2")
	assert(shown.rows[2].by == "ann" and table.concat(shown.rows[2].writers, " ") == "ann zoe")
	local before = shown.rows[2]
	send("\1", "\2")
	assert(shown.rows[2] == before, "nothing has changed")
	h.tell(AUTHOR, "\3" .. string.rep("e", 32) .. "\9ann smith")
	send("\1", "\3")
	assert(shown.rows[2].by == "ann smith" and table.concat(shown.rows[2].writers, " ") == "ann smith zoe")
	h.tell(AUTHOR, "\4" .. string.rep("f", 32) .. "\0")
	send("\4", "\4")
	assert(shown.rows[2].by == nil and #shown.rows[2].writers == 0, "a device that is nobody's")

	h.client:ask({ scope = 2, table = Signed, where = zsp.where.begins("by", "an"), order = { "-by" }, totals = { whose = { "facet", "by" } } }, function() end)
	h.run()
	local asked = (h.last(ASK) :: any).body
	assert(string.find(asked, "\6\10\16\2an", 1, true) and string.find(asked, "\0\1\10\16\0", 1, true) and string.find(asked, "\5\10\16\100", 1, true))

	local caller: any
	h.client:serve(2, "m", function(call)
		caller = call.subject
	end)
	h.run()
	h.tell(CALL, "\1" .. string.rep("e", 32) .. "\2\1m\3zoehello")
	assert(caller == "zoe")
	h.client:call(string.rep("e", 32), 2, "m", "hello")
	h.run()
	assert(string.sub((h.last(CALL) :: any).body, -9) == "\1m\0\3hello", "and for whom is not for it to say; its urgency is 3")
	assert(h.last(SERVE))
end

-- What a change types in a text, in a scope that says whose things are, is this client's at once, as what it sets is.
do
	local Signed = { title = zsp.string(16), by = zsp.author(16), body = zsp.text(17), writers = zsp.authors(17) }
	local h = harness()
	h.run()
	h.tell(ROSTER, string.rep("\0", 8) .. "\2\135" .. string.rep("k", 32))
	h.tell(17, "\0" .. string.rep("d", 32) .. "\2me")
	local seen: any
	h.client:window({ scope = 2, list = "a", table = Signed }, function(x)
		seen = x
	end)
	h.run()
	h.client:write(2, function(change)
		local id = change.insert(Signed, "a", 1, { title = "t" })
		change.edit(id, Signed.body.slot, function(t, fresh)
			zsp.Text.insert(t, 0, "typed", fresh)
		end)
	end)
	h.run()
	local row = seen.rows[1]
	assert(row.body == "typed" and row.by == "me")
	assert(#row.writers == 1 and row.writers[1] == "me", "what was typed is nobody's until the node says")
end

-- What a roster has made unlawful goes from the rows it was in, as they are said over again; and no more than that.
do
	local ANSWER = 34
	local h = harness()
	h.run()
	h.greet()
	local shown: any, found: any
	h.client:window({ scope = 1, list = "a", table = Note }, function(s)
		shown = s
	end)
	h.client:ask({ scope = 1, table = Note }, function(s)
		found = s
	end)
	h.run()
	local one, two = "\0\0\0\1" .. string.rep("1", 12), "\0\0\0\1" .. string.rep("2", 12)
	local function cell(row: string, kind: number, slot: number, n: number, body: string): string
		local w = codec.writer()
		codec.put(w, string.char(kind) .. row .. string.char(slot) .. string.rep("\0", 15) .. string.char(n))
		codec.put_bytes(w, body)
		return codec.string(w)
	end
	local function place(row: string): string
		return cell(row, 2, 1, 1, h.client:_tag(1, "a") .. codec.u64(1))
	end
	local function piece(n: number, ...: string): string
		local names, out = {}, {}
		for i, s in { ... } do
			table.insert(names, string.rep("\0", 15) .. string.char(n + i))
			table.insert(out, "\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0" .. string.char(n + i) .. codec.u64(n + i) .. string.char(4 + #s) .. "\1\0\0" .. string.char(#s) .. s)
		end
		return "\0\0\0" .. string.char(#names) .. table.concat(names) .. table.concat(out)
	end
	local function answer(...: string)
		h.tell(ANSWER, "\1\1" .. string.char(select("#", ...)) .. "\0" .. string.char(select("#", ...)) .. table.concat({ ... }) .. "\0")
	end
	h.tell(CELLS, "\0" .. place(one) .. cell(one, 3, 16, 2, "kept") .. cell(one, 3, 17, 3, "gone"))
	h.tell(CELLS, "\0" .. place(two) .. cell(two, 3, 16, 2, "gone") .. cell(two, 5, 17, 9, piece(4, "a", "b")))
	answer(one, two)
	assert(#shown.rows == 2 and #found.rows == 2 and shown.rows[1].body == "gone" and #shown.rows[2].body == 2)
	local page, _, lo, hi = watch_of(h.last(WATCH))
	synced(h, page, 1, lo, hi)
	-- A range, from its beginning.
	synced(h, page, 2, lo, hi)
	h.tell(CELLS, "\0" .. place(one) .. cell(one, 3, 16, 2, "kept"))
	h.tell(CELLS, "\0" .. place(two) .. cell(two, 3, 16, 2, "gone") .. cell(two, 5, 17, 9, piece(4, "a", "b")))
	synced(h, page, 1, lo, hi)
	assert(shown.rows[1].title == "kept" and shown.rows[1].body == "" and shown.rows[2].title == "gone")
	-- An answer, when what may be read has changed. One that says nothing over again says nothing of what is gone.
	h.greet()
	answer(one, two)
	assert(found.rows[2].title == "gone")
	h.greet()
	h.tell(CELLS, "\0" .. place(two) .. cell(two, 5, 17, 9, piece(4, "a")))
	h.tell(CELLS, "\0" .. place(one) .. cell(one, 3, 16, 2, "kept"))
	answer(one, two)
	assert(found.rows[2].title == nil and found.rows[2].body == "a" and found.rows[1].title == "kept", "and of some of it, only that")
	h.tell(CELLS, "\0" .. cell(one, 3, 17, 8, "new"))
	answer(one, two)
	assert(found.rows[1].title == "kept" and found.rows[1].body == "new", "it is as it was before from then on")
end

-- A change is all or nothing: one that fails partway leaves nothing of itself, here or anywhere.
do
	local h = harness()
	h.greet()
	local shown: any
	h.client:window({ scope = 1, list = "a", table = Note }, function(st)
		shown = st
	end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "kept", body = "hello" })
	end)
	h.run()
	assert(#shown.rows == 1 and shown.rows[1].body == "hello")
	local said = #h.self.said
	local ok, why = pcall(function()
		h.client:write(1, function(change)
			change.set(id, Note, { title = "changed" })
			change.edit(id, 17, function(t, fresh)
				zsp.Text.insert(t, 0, "oh, ", fresh)
			end)
			change.delete(id)
			change.insert(Note, "a", 2, { title = "new" })
			error("not after all")
		end)
	end)
	assert(not ok and string.find(tostring(why), "not after all", 1, true), "what went wrong is said")
	h.run()
	assert(#shown.rows == 1, `{#shown.rows} rows, not the one there was`)
	assert(shown.rows[1].title == "kept" and shown.rows[1].body == "hello", "it is as it was")
	for k = said + 1, #h.self.said do
		assert(h.self.said[k].kind ~= CELLS, "and nothing of it was sent")
	end
	-- And what is written after is written as if it never was.
	h.client:write(1, function(change)
		change.edit(id, 17, function(t, fresh)
			zsp.Text.insert(t, 5, "!", fresh)
		end)
	end)
	h.run()
	assert(shown.rows[1].body == "hello!", shown.rows[1].body)

	-- What an editor typed and had not yet sealed is its own: a change that fails after touching that text does not take
	-- it back, here or anywhere.
	local editor = h.client:text(id, Note.body)
	editor.insert(6, "typed")
	local before = #h.self.said
	assert(not pcall(function()
		h.client:write(1, function(change)
			change.set(id, Note, { body = "written over" })
			error("not after all")
		end)
	end))
	h.run()
	assert(shown.rows[1].body == "hello!typed", `the typing is kept: {shown.rows[1].body}`)
	local sent = false
	for k = before + 1, #h.self.said do
		sent = sent or h.self.said[k].kind == CELLS
	end
	assert(sent, "and sent, as typing is")
	-- And so when another slot of the row was touched first.
	editor.insert(11, "more")
	assert(not pcall(function()
		h.client:write(1, function(change)
			change.set(id, Note, { title = "other" })
			change.set(id, Note, { body = "written over" })
			error("not after all")
		end)
	end))
	h.run()
	assert(shown.rows[1].body == "hello!typedmore", `the typing is kept when another slot was touched first: {shown.rows[1].body}`)
	editor.close()
	h.run()
	assert(shown.rows[1].body == "hello!typedmore", shown.rows[1].body)

	-- A value that cannot be read as its column's kind is no value, and all else is shown as ever.
	local Strict = { title = zsp.string(16), body = zsp.text(17), n = zsp.custom(18, function(v: any): string
		return tostring(v)
	end, function(s: string): any
		return assert(tonumber(s), "not a number")
	end) }
	local strict: any
	h.client:window({ scope = 1, list = "a", table = Strict }, function(st)
		strict = st
	end)
	h.client:write(1, function(change)
		change.set(id, { raw = zsp.string(18) }, { raw = "twelve" })
	end)
	h.run()
	assert(strict.rows[1].n == nil and strict.rows[1].title == "kept", "what is not a number is nothing")
	assert(shown.rows[1].title == "kept", "and the rest goes on")

	-- A bundle whose piece runs past its end: what does not fit is not read, and nothing else is the worse for it.
	local w = codec.writer()
	codec.put(w, "\0\0\0\0") -- no pieces before
	codec.put(w, string.rep("\254", 15) .. "\9") -- a piece's stamp, later than anything,
	codec.put(w, string.rep("\7", 8)) -- its name,
	codec.put_varint(w, 100) -- and a hundred bytes of it, of which there are three
	codec.put(w, "abc")
	local body = codec.string(w)
	local c = codec.writer()
	codec.put_u8(c, 5)
	codec.put(c, id)
	codec.put_u8(c, 17)
	codec.put(c, string.rep("\254", 14) .. "\1\1")
	codec.put_bytes(c, body)
	h.tell(CELLS, "\0" .. codec.string(c))
	assert(shown.rows[1].body == "hello!typedmore", "the text is as it was")
end

-- What a node would refuse, and end the pipe for, never leaves the client, and throws where it is asked for: a row of
-- another scope, whatever this client may do there; one made later than any clock may yet say; a cell where a column made
-- by hand puts one that no node takes; a place no row goes in. Nothing of the change is done.
do
	local h = harness()
	h.run()
	h.tell(ROSTER, string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32) .. "\2\1" .. string.rep("k", 32) .. "\3\7" .. string.rep("k", 32))
	h.client:window({ scope = 1, list = "a", table = Note }, function() end)
	h.run()
	local mine = ""
	h.client:write(1, function(change)
		mine = change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	local theirs, other = "\0\0\0\2" .. string.pack(">I4", 1800000000) .. "12345678", "\0\0\0\3" .. string.pack(">I4", 1800000000) .. "12345678"
	local said = #h.self.said
	-- What is held of the rows, cell by cell.
	local function held(): string
		local out = {}
		for _, id in { mine, theirs, other } do
			local row = h.client:held(id)
			table.insert(out, if row then "row" else "none")
			for slot = 0, if row then 255 else -1 do
				for _, c in zsp_client.cells(row :: any, slot) do
					table.insert(out, `{slot}:{c.stamp}`)
				end
			end
		end
		table.sort(out)
		return table.concat(out, ",")
	end
	local function refused(scope: number, f: (any) -> (), why: string)
		local before = held()
		local fine, err = pcall(function()
			h.client:write(scope, f)
		end)
		assert(not fine and string.find(tostring(err), why, 1, true), `refused for {err}, not {why}`)
		assert(held() == before, "something of it was done")
	end
	for _, case in { { 1, theirs }, { 1, other }, { 3, mine } } do
		local scope, id = case[1] :: number, case[2] :: string
		refused(scope, function(change)
			change.set(id, Note, { title = "x" })
		end, "another scope")
		refused(scope, function(change)
			change.place(id, "a", 2)
		end, "another scope")
		refused(scope, function(change)
			change.delete(id)
		end, "another scope")
		refused(scope, function(change)
			change.edit(id, 17, function(t, fresh)
				zsp.Text.insert(t, 0, "x", fresh)
			end)
		end, "another scope")
	end
	local later = "\0\0\0\1" .. string.pack(">I4", 1800000000 + 15 * 60 + 1) .. "12345678"
	refused(1, function(change)
		change.set(later, Note, { title = "x" })
	end, "made later")
	refused(1, function(change)
		change.set(mine, { odd = table.freeze({ slot = 3, text = false, is = "string", encode = tostring, decode = tostring }) } :: any, { odd = "x" })
	end, "slot 3")
	refused(1, function(change)
		change.place(mine, "a", 2, 0)
	end, "slots 1 to 15")
	refused(1, function(change)
		change.place(mine, "a", -1)
	end, "whole number")
	refused(1, function(change)
		change.set("short", Note, { title = "x" })
	end, "16 bytes")
	local editor = h.client:text(theirs, Note.body)
	assert(not pcall(editor.append, "x"), "typed where it may not write")
	editor.close()
	h.run()
	for k = said + 1, #h.self.said do
		assert(h.self.said[k].kind ~= CELLS, "and something was written")
	end
	assert(h.client:held(later) == nil, "and is held")
	-- A row made a little later than this client's clock, as by a device whose clock runs ahead, is written at a stamp
	-- no earlier than it was made.
	local soon = "\0\0\0\1" .. string.pack(">I4", 1800000060) .. "12345678"
	h.client:write(1, function(change)
		change.set(soon, Note, { title = "x" })
	end)
	h.run()
	local written = (h.last(CELLS) :: Said).body
	assert(codec.from_u64(string.sub(written, 20, 27)) >= 1800000060000 * 65536, "it was written before it was made")
end

-- What was written where this client may no longer write, since it was written, is not said again to the next pipe:
-- a node would refuse it, and this client with it, for good.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:window({ scope = 1, list = "a", table = Note }, function() end)
	h.run()
	h.self.closed()
	h.run()
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "offline" })
	end)
	h.run()
	h.laters()
	h.run()
	local said = #h.self.said
	h.tell(ROSTER, string.rep("\0", 8) .. "\1\5" .. string.rep("k", 32)) -- read and call, and no more
	for k = said + 1, #h.self.said do
		assert(h.self.said[k].kind ~= CELLS, "it was said")
	end
	h.self.closed()
	h.run()
	h.laters()
	h.run()
	h.greet()
	for k = said + 1, #h.self.said do
		assert(h.self.said[k].kind ~= CELLS, "it was said once it might be")
	end
end

-- A pipe the node found fault with is dialled again later and later, as what this client says it would say again; one
-- that was well, soon.
do
	local h = harness()
	h.run()
	local waits = {}
	for _ = 1, 5 do
		h.greet()
		h.tell(ERROR, "\1")
		h.self.closed()
		h.run()
		table.insert(waits, h.self.waits[#h.self.waits])
		h.laters()
		h.run()
	end
	assert(table.concat(waits, " ") == "0.1 0.2 0.4 0.8 1.6", `it was dialled again at once: {table.concat(waits, " ")}`)
	h.greet()
	h.self.closed()
	h.run()
	assert(h.self.waits[#h.self.waits] == 0.1, "and was slow to after a pipe that was well")
end

-- A change that edits a row not held, and fails, leaves nothing held of it; and one that writes over what an editor has
-- typed and not sealed writes over it here as at the node, where what the editor typed comes first.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:window({ scope = 1, list = "a", table = Note }, function() end)
	h.run()
	local unheld = "\0\0\0\1" .. string.pack(">I4", 1800000000) .. "unheld!!"
	assert(not pcall(function()
		h.client:write(1, function(change)
			change.edit(unheld, 17, function(t, fresh)
				zsp.Text.insert(t, 0, "x", fresh)
			end)
			error("not after all")
		end)
	end))
	assert(h.client:held(unheld) == nil, "what failed left a row held")
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t", body = "start" })
	end)
	h.run()
	local editor = h.client:text(id, Note.body)
	editor.append(" typed")
	h.client:write(1, function(change)
		change.set(id, Note, { body = "over" })
	end)
	h.run()
	assert(editor.read() == "over", `what was written over is {editor.read()}`)
	local cells = 0
	for _, c in zsp_client.cells(h.client:held(id) :: any, 17) do
		cells += 1
		assert(c.kind == 3, "what was typed outlived what was written over it")
	end
	assert(cells == 1)
	editor.close()
end

-- Before the scope is known every map's id is nothing: two maps are not taken for one another meanwhile.
do
	local h = harness()
	local m = zsp.mirror
	local doc = m.open(h.client, {
		scope = 1,
		name = "early",
		schema = m.map({ a = m.map({ x = zsp.string(16) }), b = m.map({ y = zsp.number(17) }) }),
	})
	h.run()
	local st = doc.state()
	assert(not rawequal(st.a, st.b), "a and b are not one map")
	doc.stop()
end

-- How many letters may be wrong is a whole number: a part of one is not another flag.
do
	local ask = require("../zsp/ask")
	local function asked(how: any): string
		return (ask.write({ scope = 1, table = Note, where = zsp.where.matches("title", "x", how) }, function()
			return string.rep("\0", 16)
		end))
	end
	assert(asked({ typos = 1.5 }) == asked({ typos = 1 }), "one and a half is one")
	assert(asked({ typos = 1.5 }) ~= asked({ typos = 1, inside = true }), "and not one inside words")
end

-- Typing in a long text, anywhere in it, looks at a few of its spans, however many it has: where a place is, is found by
-- way of blocks of them, not by counting them all. What is counted is how often whether a span is dead is asked.
do
	local Text = zsp.Text
	local seed = 7
	local function rnd(n: number): number
		seed = (seed * 16807) % 2147483647
		return seed % n
	end
	local n = 0
	local function fresh(): string
		n += 1
		return string.pack(">I8", n)
	end
	local t: any = Text.new()
	for k = 1, 32000 do
		Text.insert(t, rnd(Text.len(t) + 1), "a", fresh)
		Text.close(t, string.pack(">I8I8", k * 65536, k))
	end
	local asked = 0
	local function count(s: any)
		local dead = s.dead
		s.dead = nil
		setmetatable(s, {
			__index = function(_, k)
				if k == "dead" then
					asked += 1
					return dead
				end
				return nil
			end,
			__newindex = function(x, k, v)
				if k == "dead" then
					dead = v
				else
					rawset(x, k, v)
				end
			end,
		})
	end
	for _, b in t.blocks or { { spans = t.spans } } do
		for _, s in b.spans do
			count(s)
		end
	end
	for _ = 1, 2000 do
		Text.insert(t, Text.len(t), "x", fresh)
	end
	local at = Text.len(t) // 2
	for k = 0, 1999 do
		Text.insert(t, at + k, "y", fresh)
	end
	for _ = 1, 1000 do
		Text.delete(t, at + 1000, 1, fresh)
	end
	for _ = 1, 2000 do
		Text.insert(t, rnd(Text.len(t) + 1), "z", fresh)
		Text.delete(t, rnd(Text.len(t)), 1, fresh)
	end
	assert(asked / 9000 < 100, `{asked / 9000} spans looked at for each of 9000 edits of a text of {Text.len(t)} bytes`)

end

-- What a document has read of what is gone is let go of: it keeps what is there, however much has come and gone.
do
	local h = harness()
	h.run()
	h.greet()
	local m = zsp.mirror
	local Step = m.map({ n = zsp.number(16) })
	local Task = m.map({
		title = zsp.string(16),
		steps = m.list(17, Step),
		tags = m.record(zsp.string(16)),
		plan = m.tree(18, m.map({ label = zsp.string(16) })),
		meta = m.map({ note = zsp.string(16), marks = m.list(17, m.map({ label = zsp.string(16) })), more = m.map({ x = zsp.string(16) }) }),
	})
	local Doc = m.map({
		tasks = m.list(18, Task),
		outline = m.tree(19, m.map({ name = zsp.string(16) })),
		people = m.record(Task),
		nest = m.tree(20, m.map({ name = zsp.string(16), inner = m.tree(17, m.map({ v = zsp.string(16) })) })),
	})
	local doc: any = m.open(h.client, { scope = 1, name = "churn", schema = Doc })
	-- And one that only watches: it writes nothing, and so never has a write to tidy up after.
	local watcher: any = m.open(h.client, { scope = 1, name = "churn", schema = Doc })
	h.run()
	local seq = 0
	local function acked()
		local w = codec.writer()
		seq += 1
		codec.put_varint(w, 1000000) -- everything written so far is durable
		h.tell(ACK, codec.string(w))
	end
	local function full(round: number): any
		local tasks, outline, people, nest = {}, {}, {}, {}
		for i = 1, 40 do
			tasks[i] = {
				title = `t{round}.{i}`,
				steps = { { n = 1 }, { n = 2 } },
				tags = { a = "x", b = "y" },
				plan = { { label = "r", children = { { label = "c1" } } } },
				meta = if i % 2 == 0 then { note = "n", marks = { { label = "m" } } } else {}, -- some maps within never written
			}
			outline[i] = { name = `n{round}.{i}`, children = { { name = "leaf" } } }
			people[`p{i}`] = { title = `who {round}`, steps = { { n = round } } } -- the same keys, which keep their rows
			nest[i] = { name = `o{i}`, inner = { { v = "r", children = { { v = "c1" } } } }, children = {} } -- a tree within a tree
		end
		return { tasks = tasks, outline = outline, people = people, nest = nest }
	end
	local most: { [string]: number } = {}
	local stray: { string } = {}
	for round = 1, 6 do
		doc.set(full(round))
		h.run()
		acked()
		assert(#doc.state().tasks == 40 and #doc.state().outline == 40, "all of it is there")
		-- A node given another child, so that the order of what hangs from it is read.
		doc.update(function(d)
			for _, task in d.tasks do
				table.insert(task.plan[1].children, { label = "c2" })
			end
			for _, node in d.nest do
				table.insert(node.inner[1].children, { v = "c2" })
			end
		end)
		h.run()
		acked()
		-- Rows that say they are in a field of the document no schema has, as a writer who minds nothing may write: made, and
		-- deleted below.
		local raw = zsp.custom(255, function(v)
			return v
		end, function(v)
			return v
		end)
		local root = doc.state().id
		h.client:write(1, function(change)
			for i = 1, 5 do
				local field = `stray {round}.{i}`
				stray[i] = change.insert({ ["\0where"] = raw }, "mirror/churn", 0, {
					["\0where"] = root .. string.char(#field) .. field .. "\1" .. string.rep("m", 12),
				})
			end
		end)
		h.run()
		acked()
		-- Half of what holds anything deleted on its own first, as another might: what was in it is let go of next.
		h.client:write(1, function(change)
			for i, task in doc.state().tasks do
				if i % 2 == 0 then
					change.delete(task.id)
				end
			end
		end)
		h.run()
		acked()
		h.client:write(1, function(change)
			for _, id in stray do
				change.delete(id)
			end
		end)
		doc.set({ tasks = {}, outline = {}, people = {}, nest = {} })
		h.run()
		acked()
		assert(#doc.state().tasks == 0 and #doc.state().outline == 0, "and then none of it")
		for who, d in { doc = doc, watcher = watcher } do
			for name, n in d._sizes() do
				local k = who .. " " .. name
				if round == 2 then
					most[k] = n
				elseif round > 2 then
					assert(n <= most[k], `{k} grows with what came and went: {n} after round {round}, {most[k]} after round 2`)
				end
			end
		end
	end
	-- No more than of what is held: the document's rows, and those of keys let go of, which keep theirs to be set again.
	local held = 0
	for _ in h.client.rows do
		held += 1
	end
	for who, d in { doc = doc, watcher = watcher } do
		for name, n in d._sizes() do
			assert(n <= 2 * held + 8, `{who} {name} keeps {n} things for {held} rows held`)
		end
	end
	watcher.stop()
	doc.stop()
end

-- A place is in slots 1 to 15: one written in slot 0, where only a deletion is, is nonsense, and ends the pipe; the row
-- stays where it was put.
do
	local h = harness()
	h.run()
	h.greet()
	local state: any = nil
	h.client:window({ scope = 1, list = "a", table = Note }, function(s)
		state = s
	end)
	h.run()
	local id = string.pack(">I4I4", 1, 1) .. string.rep("z", 8)
	local function cells(slot: number, n: number): string
		local w = codec.writer()
		codec.put_varint(w, 0)
		codec.put_u8(w, 2)
		codec.put(w, id)
		codec.put_u8(w, slot)
		codec.put(w, string.pack(">I4I2I2", 27466, n, 0) .. string.rep("s", 8))
		codec.put_bytes(w, h.client:_tag(1, "a") .. codec.u64(1))
		return codec.string(w)
	end
	h.tell(CELLS, cells(1, 1))
	assert(state and #state.rows == 1, "a place in slot 1 is one")
	h.tell(CELLS, cells(0, 2))
	assert(h.self.closes == 1, "the pipe was not let go of")
	assert(#state.rows == 1, "and the row was let go of")
end

-- What a node could have sent but would not keep is passed over, as it would be, and is the end of nothing here. (What no
-- node could have sent ends the pipe: see above.)
do
	local h = harness()
	h.run()
	h.greet()
	local state: any = nil
	h.client:window({ scope = 1, list = "a", table = Note }, function(s)
		state = s
	end)
	h.run()
	local tag = h.client:_tag(1, "a")
	local n = 0
	local function frame(cells: { { id: string, kind: number, slot: number, body: string } }): string
		local w = codec.writer()
		codec.put_varint(w, 0)
		for _, c in cells do
			n += 1
			codec.put_u8(w, c.kind)
			codec.put(w, c.id)
			codec.put_u8(w, c.slot)
			codec.put(w, string.pack(">I4I2I2", 27466, n, 0) .. string.rep("s", 8))
			codec.put_bytes(w, c.body)
		end
		return codec.string(w)
	end
	local function row(k: number): string
		return string.pack(">I4I4", 1, 1) .. string.rep(string.char(64 + k), 8)
	end
	-- Places in another scope's list, or the graveyard.
	h.tell(CELLS, frame({ { id = row(4), kind = 2, slot = 1, body = string.pack(">I4", 2) .. string.sub(tag, 5) .. codec.u64(1) } }))
	h.tell(CELLS, frame({ { id = row(5), kind = 2, slot = 1, body = string.pack(">I4", 1) .. string.rep("\0", 12) .. codec.u64(1) } }))
	assert(#state.rows == 0, "none of those is a place")
	-- Bundles that hold no stamps, or hold them out of order.
	local piece = string.rep("p", 8) .. "\1" .. string.rep("\0", 12) .. "\2hi"
	local s1 = string.pack(">I4I2I2", 27466, n + 2, 0) .. string.rep("s", 8)
	h.tell(CELLS, frame({
		{ id = row(6), kind = 2, slot = 1, body = tag .. codec.u64(1) },
		{ id = row(6), kind = 4, slot = 17, body = piece },
	}))
	for _, body in { string.pack(">I4", 0), string.pack(">I4", 2) .. s1 .. s1 } do
		h.tell(CELLS, frame({ { id = row(6), kind = 5, slot = 17, body = body } }))
	end
	assert(#state.rows == 1, "the row with a place is there")
	local kept = zsp_client.cells(h.client:held(row(6)), 17)
	assert(#kept == 1 and kept[1].kind == 4, "and its piece, which no such bundle takes away")
	assert(h.self.closes == 0, "and the pipe is as it was")
end

-- Nonsense in cells, too, ends the pipe and nothing else, as it does in TypeScript: a cell of the row before it with no row
-- before it, a length of more than ten bytes, a cell that runs past the end of its message.
for _, body in { "\0" .. string.char(2 + 128, 1) .. string.rep("\0", 16) .. "\0", "\0" .. "\2" .. string.rep("r", 16) .. "\1" .. string.rep("\0", 16) .. string.rep("\128", 160) .. "\0", "\0" .. "\2" .. string.rep("r", 16) .. "\1" .. string.rep("\0", 16) .. "\40abc" } do
	local h = harness()
	h.run()
	h.greet()
	local rows = 0
	for _ in h.client.rows do
		rows += 1
	end
	h.tell(CELLS, body)
	assert(h.self.closes == 1, "the pipe is let go of")
	local after = 0
	for id in h.client.rows do
		assert(#id == 16, "and no row is made of nothing")
		after += 1
	end
end

-- A length may be padded, to ten bytes and no more (SPEC.md 2): what says where a row is, with more, says nothing.
do
	local h = harness()
	h.run()
	h.greet()
	local m = zsp.mirror
	local Doc = m.map({ items = m.list(18, m.map({ n = zsp.number(16) })) })
	local doc: any = m.open(h.client, { scope = 1, name = "padded", schema = Doc })
	h.run()
	doc.set({ items = { { n = 1 } } })
	h.run()
	local id = doc.state().items[1].id
	local body = string.sub(zsp_client.latest(h.client:held(id), 255) :: string, 18)
	assert(string.byte(body, 17) == 5, "the field's length is one byte")
	local raw = zsp.custom(255, function(v)
		return v
	end, function(v)
		return v
	end)
	local function said(length: string)
		h.client:write(1, function(change)
			change.set(id, { ["\0where"] = raw }, { ["\0where"] = string.sub(body, 1, 16) .. length .. string.sub(body, 18) })
		end)
		h.run()
	end
	said("\133" .. string.rep("\128", 8) .. "\0")
	assert(#doc.state().items == 1, "ten bytes are five")
	said("\133" .. string.rep("\128", 9) .. "\0")
	assert(#doc.state().items == 0, "eleven are nothing")
	doc.stop()
end

-- Of two moves that make a loop, the later is undone: a node's word on where it is, said again as it was, is later, and
-- what is shown follows it, as it does for whoever reads it all afresh.
do
	local h = harness()
	h.run()
	h.greet()
	local m = zsp.mirror
	local Doc = m.map({ outline = m.tree(19, m.map({ name = zsp.string(16) })) })
	local doc: any = m.open(h.client, { scope = 1, name = "loop", schema = Doc })
	h.run()
	doc.set({ outline = { { name = "a" }, { name = "b" } } })
	h.run()
	local a, b = doc.state().outline[1].id, doc.state().outline[2].id
	local function where_of(id: string): string
		return string.sub(zsp_client.latest(h.client:held(id), 255) :: string, 18)
	end
	local wa, wb = where_of(a), where_of(b)
	local raw = zsp.custom(255, function(v)
		return v
	end, function(v)
		return v
	end)
	local function said(id: string, body: string)
		h.client:write(1, function(change)
			change.set(id, { ["\0where"] = raw }, { ["\0where"] = body })
		end)
		h.run()
	end
	-- Each under the other, by a marker that is nowhere, and back where it was should that be undone.
	local head = string.sub(wa, 1, 25)
	local function under(parent: string, back: string): string
		return head .. parent .. string.rep("x", 12) .. string.rep("\0", 16) .. string.sub(back, 42, 53)
	end
	local under_b = under(b, wa)
	said(a, under_b)
	said(b, under(a, wb))
	assert(#doc.state().outline == 1 and doc.state().outline[1].id == b, "b, which moved later, is back where it was")
	said(a, under_b)
	local fresh: any = m.open(h.client, { scope = 1, name = "loop", schema = Doc })
	h.run()
	assert(fresh.state().outline[1].id == a, "a, said again, moved later")
	assert(doc.state().outline[1].id == a, "and so it is in the document as it was open")
	fresh.stop()
	doc.stop()
end

-- Whose a cell is, is the cell's: two of one row with the same stamp in two slots, as two writers may have, are each their
-- own writer's; and a place said over again as gone takes whose it was with it.
do
	local AUTHOR = 17
	local h = harness()
	h.run()
	h.greet()
	h.tell(AUTHOR, "\1" .. string.rep("e", 32) .. "\3zoe")
	h.tell(AUTHOR, "\2" .. string.rep("e", 32) .. "\3ann")
	local T = { a = zsp.string(16), b = zsp.string(17), wa = zsp.author(16), wb = zsp.author(17) }
	local first: any, second: any = nil, nil
	h.client:window({ scope = 1, list = "a", table = T }, function(s)
		first = s
	end)
	h.client:window({ scope = 1, list = "b", table = T }, function(s)
		second = s
	end)
	h.run()
	local id = string.pack(">I4I4", 1, 1) .. string.rep("w", 8)
	local function stamp(n: number): string
		return string.pack(">I4I2I2", 27466, n, 0) .. string.rep("s", 8)
	end
	local function cell(w: any, kind: number, slot: number, n: number, body: string, who: number)
		codec.put_u8(w, kind + 64)
		codec.put(w, id)
		codec.put_u8(w, slot)
		codec.put(w, stamp(n))
		codec.put_bytes(w, body)
		codec.put_varint(w, who)
	end
	local w = codec.writer()
	codec.put_varint(w, 0)
	cell(w, 2, 1, 1, h.client:_tag(1, "a") .. codec.u64(1), 1)
	cell(w, 2, 2, 1, h.client:_tag(1, "b") .. codec.u64(1), 2)
	cell(w, 3, 16, 2, "x", 1)
	cell(w, 3, 17, 2, "y", 2)
	h.tell(CELLS, codec.string(w))
	assert(first.rows[1].wa == "zoe" and first.rows[1].wb == "ann", "each is its own writer's")
	w = codec.writer()
	codec.put_varint(w, 0)
	cell(w, 3, 17, 3, "z", 2)
	h.tell(CELLS, codec.string(w))
	assert(first.rows[1].wa == "zoe" and first.rows[1].wb == "ann", "and stays so when the other is written over")
	-- The first window's range said over again without the row: its place there is gone, and whose that was.
	local page, lo, hi = nil, nil, nil
	for _, said in h.self.said do
		if said.kind == WATCH and not page then
			page, _, lo, hi = watch_of(said)
		end
	end
	synced(h, page, 2, lo, hi)
	synced(h, page, 1, lo, hi)
	assert(#first.rows == 0 and #second.rows == 1, "gone from the one, and not from the other")
	for key in h.client:held(id).authors or {} do
		assert(string.byte(key) ~= 1, "and nothing is kept of whose its place in slot 1 was")
	end
end

-- In a scope that says whose what is written is, a text edited in a change is this client's; and so is what it types, once
-- sealed, which whoever shows the row is told, though the text is as it was.
do
	local AUTHOR = 17
	local h = harness()
	h.run()
	h.tell(ROSTER, string.rep("\0", 8) .. "\1" .. string.char(7 + 128) .. string.rep("k", 32))
	h.tell(AUTHOR, "\0" .. string.rep("d", 32) .. "\2me")
	local T = { body = zsp.text(17), by = zsp.author(17) }
	local state: any = nil
	h.client:window({ scope = 1, list = "a", table = T }, function(s)
		state = s
	end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(T, "a", 1, {})
	end)
	h.run()
	h.client:write(1, function(change)
		change.edit(id, 17, function(t, fresh)
			zsp.Text.insert(t, 0, "hi", fresh)
		end)
	end)
	h.run()
	assert(state.rows[1].body == "hi" and state.rows[1].by == "me", "an edit in a change is whose the change is")
	local typing = h.client:text(id, T.body)
	h.run()
	typing.insert(0, ">")
	h.run()
	local told = 0
	h.client:window({ scope = 1, list = "a", table = T }, function(s)
		told += 1
		state = s
	end)
	told = 0
	for _, f in table.clone(h.self.later) do
		f() -- the piece is sealed once a second has passed
	end
	h.run()
	assert(told > 0, "whoever shows the row is told")
	assert(state.rows[1].body == ">hi" and state.rows[1].by == "me", "and the text is whose it is")
	typing.close()
end

-- A row let go of while it was out of a document is not deleted, and when it is held again, saying nothing that can be read
-- of where it is, what is in it is not let go of, as what was in a row deleted is.
do
	local h = harness()
	h.run()
	h.greet()
	local m = zsp.mirror
	local Task = m.map({ title = zsp.string(16), steps = m.list(17, m.map({ n = zsp.number(16) })) })
	local Doc = m.map({ title = zsp.string(16), tasks = m.list(18, Task) })
	local doc: any = m.open(h.client, { scope = 1, name = "away", schema = Doc })
	h.run()
	local function acked()
		local w = codec.writer()
		codec.put_varint(w, 1000000)
		h.tell(ACK, codec.string(w))
	end
	doc.set({ title = "t", tasks = { { title = "a", steps = { { n = 1 } } } } })
	h.run()
	acked()
	local task = doc.state().tasks[1].id
	local step = doc.state().tasks[1].steps[1].id
	-- Out of the document's list, and let go of from memory.
	h.client:write(1, function(change)
		change.place(task, "elsewhere", 0)
	end)
	h.run()
	acked()
	assert(h.client:held(task) == nil, "let go of")
	doc._mark(task) -- read again, as mirror.ask has a row read: it is not held, and so as good as gone
	doc._refresh()
	-- Back, saying nothing of where it is that can be read.
	local raw = zsp.custom(255, function(v)
		return v
	end, function(v)
		return v
	end)
	h.client:write(1, function(change)
		change.place(task, "mirror/away", 0)
		change.set(task, { ["\0where"] = raw }, { ["\0where"] = "nonsense" })
	end)
	h.run()
	acked()
	doc.set({ title = "u", tasks = {} })
	h.run()
	local held = h.client:held(step)
	assert(held and not held.dead, "what is in it is not deleted")
end

-- Whoever follows rows may write as it hears of them, while many come at once: what it deletes goes, what it makes comes,
-- and what was there stays.
do
	local h = harness()
	h.run()
	h.greet()
	local state: any = nil
	h.client:window({ scope = 1, list = "a", table = Note }, function(s)
		state = s
	end)
	h.run()
	local innocent = ""
	h.client:write(1, function(change)
		innocent = change.insert(Note, "a", 0, { title = "innocent" })
	end)
	h.run()
	local w = codec.writer()
	codec.put_varint(w, 0)
	local ids = {}
	for i = 1, 70 do
		ids[i] = string.pack(">I4I4", 1, 1) .. string.pack(">I8", i)
		codec.put_u8(w, 2)
		codec.put(w, ids[i])
		codec.put_u8(w, 1)
		codec.put(w, string.pack(">I4I2I2", 27466, i, 0) .. string.rep("s", 8))
		codec.put_bytes(w, h.client:_tag(1, "a") .. codec.u64(i))
	end
	local heard, made = 0, 0
	local stop = h.client:follow(function(id: string)
		if id == innocent then
			return
		end
		heard += 1
		if heard == 2 then
			h.client:write(1, function(change)
				change.delete(ids[1])
			end)
		elseif heard == 3 then
			h.client:write(1, function(change)
				for i = 1, 65 do
					change.insert(Note, "a", 100 + i, { title = `made {i}` })
					made += 1
				end
			end)
		end
	end)
	h.tell(CELLS, codec.string(w))
	stop()
	h.run()
	assert(#state.rows == 1 + 69 + made, `all of it is there: {#state.rows}`)
	local seen = {}
	for i, row in state.rows do
		assert(row.id ~= ids[1], "but what was deleted")
		assert(not seen[row.id], "each once")
		seen[row.id] = true
		if i > 1 then
			assert(state.rows[i - 1].order <= row.order, "in order")
		end
	end
	assert(seen[innocent], "and what was there stays")
end

-- An item that shared a marker with one before it, which is then deleted, shares it with nothing: writing the list again
-- leaves it where it is, rather than give it a marker of its own it no longer needs.
do
	local h = harness()
	h.run()
	h.greet()
	local m = zsp.mirror
	local Doc = m.map({ items = m.list(18, m.map({ n = zsp.number(16) })) })
	local doc: any = m.open(h.client, { scope = 1, name = "shared", schema = Doc })
	h.run()
	doc.set({ items = { { n = 1 }, { n = 2 }, { n = 3 } } })
	h.run()
	local items = doc.state().items
	local first, second = items[1].id, items[2].id
	if second < first then
		first, second = second, first -- the later by id is the one that shares
	end
	local function where_of(id: string): string
		return zsp_client.latest(h.client:held(id), 255) :: string
	end
	local raw = zsp.custom(255, function(v)
		return v
	end, function(v)
		return v
	end)
	h.client:write(1, function(change)
		change.set(second, { ["\0where"] = raw }, { ["\0where"] = string.sub(where_of(first), 18) })
	end)
	h.run()
	h.client:write(1, function(change)
		change.delete(first)
	end)
	h.run()
	assert(#doc.state().items == 2, "two are left")
	local was = where_of(second)
	local list = table.clone(doc.state().items)
	for i, item in list do
		if item.id ~= second then
			local changed = table.clone(item)
			changed.n += 10
			list[i] = changed
		end
	end
	doc.set({ items = list })
	h.run()
	assert(where_of(second) == was, "what shares nothing now is left where it is")
	doc.stop()
end

-- A change that fails undoes what it did, but not what an editor had open in a row it touched, which it seals first: that
-- stands, and is shown, with whose it is.
do
	local AUTHOR = 17
	local h = harness()
	h.run()
	h.tell(ROSTER, string.rep("\0", 8) .. "\1" .. string.char(7 + 128) .. string.rep("k", 32))
	h.tell(AUTHOR, "\0" .. string.rep("d", 32) .. "\2me")
	local T = { title = zsp.string(16), body = zsp.text(17), by = zsp.author(17) }
	local state: any = nil
	h.client:window({ scope = 1, list = "a", table = T }, function(s)
		state = s
	end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(T, "a", 1, { title = "t" })
	end)
	h.run()
	local typing = h.client:text(id, T.body)
	h.run()
	typing.insert(0, "abc")
	h.run()
	assert(state.rows[1].body == "abc" and state.rows[1].by == nil, "typed, and not yet sealed")
	local fine = pcall(function()
		h.client:write(1, function(change)
			change.set(id, T, { title = "t2" })
			error("changed my mind")
		end)
	end)
	assert(not fine)
	h.run()
	assert(state.rows[1].title == "t" and state.rows[1].body == "abc", "the change is undone")
	assert(state.rows[1].by == "me", "and what was typed is sealed, and shown as whose it is")
	typing.close()
end

-- An edit of a row not held, in a change that fails, leaves nothing held.
do
	local h = harness()
	h.run()
	h.greet()
	local ghost = string.pack(">I4I4", 1, 1) .. string.rep("g", 8)
	local fine = pcall(function()
		h.client:write(1, function(change)
			change.edit(ghost, 16, function(t, fresh)
				zsp.Text.insert(t, 0, "hello", fresh)
				error("boom")
			end)
		end)
	end)
	assert(not fine)
	assert(h.client:held(ghost) == nil, "nothing is held of it")
end

-- A cell said again with less of it, as a node says one whose writer may no longer have written all of it, is of the same
-- kind: another kind with the same stamp is no shorter bundle, nor makes one that names what came after it.
do
	local h = harness()
	h.run()
	h.greet()
	local T = { body = zsp.text(17) }
	local state: any = nil
	h.client:window({ scope = 1, list = "a", table = T }, function(s)
		state = s
	end)
	h.run()
	local id = string.pack(">I4I4", 1, 1) .. string.rep("b", 8)
	local function stamp(n: number): string
		return string.pack(">I4I2I2", 27466, n, 0) .. string.rep("s", 8)
	end
	local function frame(kind: number, slot: number, n: number, body: string): string
		local w = codec.writer()
		codec.put_varint(w, 0)
		codec.put_u8(w, kind)
		codec.put(w, id)
		codec.put_u8(w, slot)
		codec.put(w, stamp(n))
		codec.put_bytes(w, body)
		return codec.string(w)
	end
	local ops = "\1\0\0\2ab"
	h.tell(CELLS, frame(2, 1, 1, h.client:_tag(1, "a") .. codec.u64(1)))
	h.tell(CELLS, frame(4, 17, 2, string.rep("p", 8) .. ops))
	-- A bundle of that piece, then a value with the bundle's stamp that would name a piece still to come.
	h.tell(CELLS, frame(5, 17, 3, string.pack(">I4", 1) .. stamp(2) .. stamp(2) .. string.rep("p", 8) .. string.char(#ops) .. ops))
	h.tell(CELLS, frame(3, 17, 3, string.pack(">I4", 1) .. stamp(9)))
	h.tell(CELLS, frame(4, 17, 9, string.rep("q", 8) .. "\1\0\0\5hello"))
	assert(string.find(state.rows[1].body, "hello", 1, true), "what came after is not taken for bundled")
	assert(string.find(state.rows[1].body, "ab", 1, true), "and what was is there")
	-- And of anything but a bundle, another body for what is held is no news (SPEC.md 4), whatever its length.
	local Titled = { title = zsp.string(16) }
	local titled: any = nil
	h.client:window({ scope = 1, list = "a", table = Titled }, function(s)
		titled = s
	end)
	h.run()
	h.tell(CELLS, frame(3, 16, 20, "kept"))
	h.tell(CELLS, frame(3, 16, 20, "else"))
	h.tell(CELLS, frame(3, 16, 20, "longer than it"))
	assert(titled.rows[1].title == "kept", "a value said again otherwise is as it was first said")
end

-- A change that edits nothing still has what editors had open sealed, and shown; and of a row not held, leaves nothing held.
do
	local AUTHOR = 17
	local h = harness()
	h.run()
	h.tell(ROSTER, string.rep("\0", 8) .. "\1" .. string.char(7 + 128) .. string.rep("k", 32))
	h.tell(AUTHOR, "\0" .. string.rep("d", 32) .. "\2me")
	local T = { body = zsp.text(17), by = zsp.author(17) }
	local state: any = nil
	h.client:window({ scope = 1, list = "a", table = T }, function(s)
		state = s
	end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(T, "a", 1, {})
	end)
	h.run()
	local typing = h.client:text(id, T.body)
	h.run()
	typing.insert(0, "hi")
	h.run()
	h.client:write(1, function(change)
		change.edit(id, 18, function() end)
	end)
	h.run()
	assert(state.rows[1].body == "hi" and state.rows[1].by == "me", "sealed, and shown")
	typing.close()
	local ghost = string.pack(">I4I4", 1, 1) .. string.rep("h", 8)
	h.client:write(1, function(change)
		change.edit(ghost, 17, function() end)
	end)
	h.run()
	assert(h.client:held(ghost) == nil, "nothing is held of a row not held that nothing was written in")
end

-- A message that ends in nonsense leaves nothing held of what it began.
do
	local h = harness()
	h.run()
	h.greet()
	local ghost = string.pack(">I4I4", 1, 1) .. string.rep("n", 8)
	h.tell(CELLS, "\0" .. "\3" .. ghost)
	assert(h.self.closes == 1, "the pipe is let go of")
	assert(h.client:held(ghost) == nil, "and nothing is held of the row it began")
end

-- A place said again in a shape no node keeps, while a range is said over again, is not said: the row goes from the range,
-- as in TypeScript.
do
	local h = harness()
	h.run()
	h.greet()
	local state: any = nil
	h.client:window({ scope = 1, list = "a", table = Note }, function(s)
		state = s
	end)
	h.run()
	local id = string.pack(">I4I4", 1, 1) .. string.rep("y", 8)
	local function place(body: string): string
		local w = codec.writer()
		codec.put_varint(w, 0)
		codec.put_u8(w, 2)
		codec.put(w, id)
		codec.put_u8(w, 1)
		codec.put(w, string.pack(">I4I2I2", 27466, 1, 0) .. string.rep("s", 8))
		codec.put_bytes(w, body)
		return codec.string(w)
	end
	h.tell(CELLS, place(h.client:_tag(1, "a") .. codec.u64(1)))
	assert(#state.rows == 1)
	local page, lo, hi = nil, nil, nil
	for _, said in h.self.said do
		if said.kind == WATCH then
			page, _, lo, hi = watch_of(said)
		end
	end
	synced(h, page, 1, lo, hi)
	synced(h, page, 2, lo, hi)
	h.tell(CELLS, place(string.pack(">I4", 2) .. string.sub(h.client:_tag(1, "a"), 5) .. codec.u64(1))) -- in another scope's list
	synced(h, page, 1, lo, hi)
	assert(#state.rows == 0, "what was not said is gone")
end

-- ---------------------------------------------------------------- calls

-- Calls against a node made of nothing, which plays the device called and whoever calls this client: what the client
-- says, what it makes of what it is told, and that it credits only what is done with, so that a reader that never reads
-- holds no more than its window.

local CALL, FLOW, AUTHOR = 15, 16, 17
local F_DATA, F_END, F_FAULT, F_CANCEL, F_CREDIT = 0, 1, 2, 3, 4
local WINDOW = 262144
local DEVICE = string.rep("d", 32)

-- A call as the other end sees it: one the client made, or one made of it.
type Remote = {
	id: number,
	device: string,
	scope: number,
	method: string,
	urgency: number,
	first: string,
	granted: number, -- what it may send yet
	got: { string }, -- what the client sent, in order
	taken: number, -- of those, looked at
	credited: number, -- all the client has credited
	ended: boolean, -- the client said End
	cancelled: boolean,
	fault: number?, -- the client faulted it, with this code
	over: boolean, -- this side said End or faulted
	side: number, -- what this end speaks as: 1 for a call the client made, 0 for one made of it
}

local function remote(id: number, side: number): Remote
	return {
		id = id,
		device = DEVICE,
		scope = 0,
		method = "",
		urgency = -1,
		first = "",
		granted = WINDOW,
		got = {},
		taken = 0,
		credited = 0,
		ended = false,
		cancelled = false,
		fault = nil,
		over = false,
		side = side,
	}
end

local function call_harness()
	local self = {
		receive = nil :: any,
		closed = nil :: any,
		deferred = {} :: { () -> () },
		remotes = {} :: { Remote },
		mine = {} :: { [number]: Remote }, -- calls the client made, by id
		theirs = {} :: { [number]: Remote }, -- calls made of the client, by id
		calls = 0, -- frames that opened one
		pumps = {} :: { () -> boolean },
		clock = 1800000000,
	}
	local function said(kind: number, r: codec.Reader)
		if kind == CALL then
			self.calls += 1
			local c = remote(codec.varint(r), 1)
			c.device = codec.take(r, 32)
			c.scope = codec.varint(r)
			c.method = codec.bytes(r)
			assert(codec.bytes(r) == "", "for whom is for the node to say")
			c.urgency = codec.u8(r)
			c.first = codec.rest(r)
			table.insert(self.remotes, c)
			self.mine[c.id] = c
		elseif kind == FLOW then
			local tag = codec.varint(r)
			local flow = codec.u8(r)
			local c = if tag % 2 == 0 then self.mine[tag // 2] else self.theirs[tag // 2]
			assert(c, "a flow of a call there is none of")
			if flow == F_DATA then
				table.insert(c.got, codec.rest(r))
			elseif flow == F_CREDIT then
				local n = codec.varint(r)
				c.granted += n
				c.credited += n
			elseif flow == F_END then
				assert(not c.ended, "End said twice")
				c.ended = true
			elseif flow == F_CANCEL then
				c.cancelled = true
			elseif flow == F_FAULT then
				c.fault = codec.u8(r)
			end
		end
	end
	local client = zsp.connect({
		credential = "x",
		now = function(): number
			return self.clock
		end,
		random = function(n: number): string
			return string.rep("r", n)
		end,
		defer = function(f: () -> ())
			table.insert(self.deferred, f)
		end,
		after = function(_: number, _f: () -> ())
			return function() end
		end,
		connect = function(receive: any, closed: any)
			self.receive, self.closed = receive, closed
			return {
				send = function(data: buffer)
					local r = codec.reader(data)
					while r.pos < r.len do
						local b = codec.reader(codec.bytes(r))
						said(codec.u8(b), b)
					end
				end,
				close = function() end,
			}
		end,
	})
	local h = {}
	-- Runs what was put off, and whatever plays the other end, until nothing more happens.
	function h.run()
		while true do
			local moved = false
			while #self.deferred > 0 do
				(table.remove(self.deferred, 1) :: () -> ())()
				moved = true
			end
			for _, pump in table.clone(self.pumps) do
				if pump() then
					moved = true
				end
			end
			if not moved then
				return
			end
		end
	end
	function h.tell(kind: number, body: string)
		local w = codec.writer()
		codec.put_bytes(w, string.char(kind) .. body)
		self.receive(codec.string(w))
	end
	function h.greet()
		h.tell(ROSTER, string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32))
		h.tell(AUTHOR, "\0" .. string.rep("m", 32) .. "\3ann")
		h.run()
	end
	local function flow(r: Remote, kind: number, payload: string)
		local w = codec.writer()
		codec.put_varint(w, r.id * 2 + r.side)
		codec.put_u8(w, kind)
		codec.put(w, payload)
		h.tell(FLOW, codec.string(w))
	end
	-- What the other end says: only what it has credit for.
	function h.reply(r: Remote, message: string)
		assert(not r.over, "said after the end")
		assert(#message <= r.granted, `overrun: {#message} with {r.granted} granted`)
		r.granted -= #message
		flow(r, F_DATA, message)
	end
	function h.finish(r: Remote)
		r.over = true
		flow(r, F_END, "")
	end
	function h.fault(r: Remote, code: number)
		r.over = true
		flow(r, F_FAULT, string.char(code))
	end
	function h.cancel(r: Remote)
		r.over = true
		flow(r, F_CANCEL, "")
	end
	function h.credit(r: Remote, n: number)
		local w = codec.writer()
		codec.put_varint(w, n)
		flow(r, F_CREDIT, codec.string(w))
	end
	-- Someone calls the client, as the node passes a call on: with no urgency, which was the caller's to say.
	function h.call_in(id: number, scope: number, method: string, subject: string, first: string): Remote
		local c = remote(id, 0)
		c.scope, c.method, c.first = scope, method, first
		c.granted -= #first
		self.theirs[id] = c
		local w = codec.writer()
		codec.put_varint(w, id)
		codec.put(w, DEVICE)
		codec.put_varint(w, scope)
		codec.put_bytes(w, method)
		codec.put_bytes(w, subject)
		codec.put(w, first)
		h.tell(CALL, codec.string(w))
		return c
	end
	-- The next of what the client sent that has not been looked at.
	function h.next(r: Remote): string?
		if r.taken < #r.got then
			r.taken += 1
			return r.got[r.taken]
		end
		return nil
	end
	function h.last(method: string?): Remote
		for i = #self.remotes, 1, -1 do
			if not method or self.remotes[i].method == method then
				return self.remotes[i]
			end
		end
		error(`no call of {method}`)
	end
	function h.pump(f: () -> boolean)
		table.insert(self.pumps, f)
	end
	-- Runs f as a coroutine, as an application would, and says whether it is done and what it returned.
	function h.spawn(f: () -> ...any): { done: boolean, values: { any } }
		local out = { done = false, values = {} :: { any } }
		local thread = coroutine.create(function()
			out.values = table.pack(f())
			out.done = true
		end)
		local ok, why = coroutine.resume(thread)
		assert(ok, why)
		return out
	end
	h.client = client
	h.self = self
	return h
end

-- What on_data keeps is not credited until it is done with; what it is done with is, at once.
do
	local h = call_harness()
	h.greet()
	local call = h.client:call(DEVICE, 1, "m", "hi")
	local got = 0
	call.on_data = function(d: string)
		got += #d
		return false
	end
	h.run()
	local r = h.last("m")
	assert(r.first == "hi" and r.device == DEVICE and r.scope == 1)
	local piece = string.rep("x", 65536)
	for _ = 1, 4 do
		h.reply(r, piece)
	end
	h.run()
	assert(got == WINDOW and r.granted == 0 and r.credited == 0, "nothing kept is credited")
	assert(not pcall(h.reply, r, "x"), "and the other end can send no more")
	call.consumed(65536)
	h.run()
	assert(r.credited == 65536 and r.granted == 65536)
	call.on_data = nil -- told to nobody: done with
	h.reply(r, piece)
	h.run()
	assert(r.credited == 2 * 65536)
end

-- A reader that keeps up has its window grown, to 4 MiB ahead and no more.
do
	local h = call_harness()
	h.greet()
	local call = h.client:call(DEVICE, 1, "m", "")
	local got = 0
	call.on_data = function(d: string)
		got += #d
	end
	h.run()
	local r = h.last("m")
	local piece = string.rep("y", 65536)
	for _ = 1, 400 do
		h.reply(r, piece)
		h.run()
	end
	assert(got == 400 * 65536)
	assert(r.credited - got == 16 * WINDOW - WINDOW, `ahead by {r.credited - got}`)
	-- One that is slow does not.
	local slow = h.client:call(DEVICE, 1, "m", "")
	slow.on_data = function() end
	h.run()
	local s = h.last("m")
	for _ = 1, 40 do
		h.reply(s, piece)
		h.self.clock += 1
		h.run()
	end
	assert(s.credited == 40 * 65536, `credited {s.credited}`)
end

-- What is sent waits for credit, and room says how much may go at once.
do
	local h = call_harness()
	h.greet()
	local call = h.client:call(DEVICE, 1, "m", string.rep("f", 1000))
	assert(call.room() == WINDOW - 1000, "the first message counts")
	local roomed = 0
	call.on_room = function()
		roomed += 1
	end
	for _ = 1, 5 do
		call.send(string.rep("z", 65536))
	end
	h.run()
	local r = h.last("m")
	assert(#r.got == 3 and call.room() == 0)
	call.finish()
	h.run()
	assert(not r.ended, "End waits behind what waits for credit")
	h.credit(r, 200000)
	h.run()
	assert(#r.got == 5 and r.ended and roomed == 1)
end

-- The other end sends all it may, as fast as it may; a reader that never reads holds no more than its window, and one
-- that reads slowly is given no more than it reads. Then each end says it is done, in turn.
do
	local h = call_harness()
	h.greet()
	local call = h.client:call(DEVICE, 1, "m", "hello")
	local got, ended, faulted = 0, false, false
	call.on_data = function(d: string)
		got += #d
		return false -- a reader that never reads
	end
	call.on_end = function()
		ended = true
	end
	call.on_fault = function()
		faulted = true
	end
	call.send("what speaks first need not wait") -- for an answer, before it
	h.run()
	local r = h.last("m")
	assert(r.first == "hello" and h.next(r) == "what speaks first need not wait")
	local sent = 0
	h.pump(function(): boolean
		if r.over or r.granted == 0 or sent >= 8 * WINDOW then
			return false
		end
		local n = math.min(r.granted, 65536)
		h.reply(r, string.rep("s", n))
		sent += n
		return true
	end)
	h.run()
	assert(got == WINDOW and sent == got, `held {got}`)
	h.self.clock += 1 -- slowly: its window stays as it is
	call.consumed(got)
	h.run()
	assert(got == 2 * WINDOW, `held {got}`)
	call.on_data = nil
	call.consumed(WINDOW)
	h.run()
	assert(sent == 8 * WINDOW)
	-- Half-closed each way, in turn: the call is over once both have said so.
	h.finish(r)
	h.run()
	assert(ended and not r.ended and h.client.calls[r.id], "theirs is done, and not mine")
	call.send("still")
	call.finish()
	h.run()
	assert(h.next(r) == "still" and r.ended and h.client.calls[r.id] == nil and not faulted)
	call.send("too late")
	h.run()
	assert(h.next(r) == nil, "nothing is sent after the end")
end

-- A request: every message that came, put together however it was divided; or nil and why not.
do
	local h = call_harness()
	h.greet()
	local run = h.spawn(function()
		return h.client:request(DEVICE, 1, "list", "docs")
	end)
	h.run()
	local r = h.last("list")
	assert(r.first == "docs" and r.ended, "asked, with nothing more to say")
	h.reply(r, "one, ")
	h.reply(r, "two, ")
	h.reply(r, "three")
	assert(not run.done)
	h.finish(r)
	h.run()
	assert(run.done and run.values[1] == "one, two, three" and run.values[2] == nil)
	assert(h.client.calls[r.id] == nil, "and let go of")
	for code, why in { "denied", "unreachable", "unserved", "lost", "overrun", "busy" } do
		run = h.spawn(function()
			return h.client:request(DEVICE, 1, "list", "")
		end)
		h.run()
		h.reply(h.last("list"), "partly")
		h.fault(h.last("list"), code)
		h.run()
		assert(run.done and run.values[1] == nil and run.values[2] == why, `{code} is {why}, not {run.values[2]}`)
	end
	run = h.spawn(function()
		return h.client:request(DEVICE, 1, "list", "")
	end)
	h.run()
	h.cancel(h.last("list"))
	h.run()
	assert(run.done and run.values[1] == nil and run.values[2] == "cancelled")
	-- Before there is a pipe, there is nobody to ask.
	local h2 = call_harness()
	run = h2.spawn(function()
		return h2.client:request(DEVICE, 1, "list", "")
	end)
	h2.run()
	assert(run.done and run.values[1] == nil and run.values[2] == "unreachable" and h2.self.calls == 0)
	-- And a first message too big for any window is overrun, and never sent.
	run = h.spawn(function()
		return h.client:request(DEVICE, 1, "list", string.rep("x", WINDOW + 1))
	end)
	local calls = h.self.calls
	h.run()
	assert(run.done and run.values[2] == "overrun" and h.self.calls == calls)
end

-- How urgent a call is, is the caller's to say, 0 to 7: 3 if it says nothing. What is not one of those is refused at
-- once, and nothing is sent.
do
	local h = call_harness()
	h.greet()
	h.client:call(DEVICE, 1, "m", "")
	h.run()
	assert(h.last("m").urgency == 3)
	for _, u in { 0, 1, 6, 7 } do
		h.client:call(DEVICE, 1, "m", "x", { urgency = u })
		h.run()
		assert(h.last("m").urgency == u and h.last("m").first == "x", `urgency {u}`)
	end
	h.client:call(DEVICE, 1, "m", "", {})
	h.run()
	assert(h.last("m").urgency == 3)
	local run = h.spawn(function()
		return h.client:request(DEVICE, 1, "q", "y", { urgency = 6 })
	end)
	h.run()
	local r = h.last("q")
	assert(r.urgency == 6 and r.first == "y")
	h.reply(r, "z")
	h.finish(r)
	h.run()
	assert(run.values[1] == "z")
	local calls = h.self.calls
	for _, u in { 8, -1, 1.5, 0 / 0, math.huge, "1" :: any, true :: any } do
		assert(not pcall(function()
			h.client:call(DEVICE, 1, "m", "", { urgency = u })
		end), `urgency {tostring(u)} is refused`)
		assert(not pcall(function()
			h.client:request(DEVICE, 1, "m", "", { urgency = u })
		end), `and by request: {tostring(u)}`)
	end
	h.run()
	assert(h.self.calls == calls, "and nothing was sent")
end

-- Calls made of the client: the handler is given the call, its first message and whom its caller goes by; it answers as
-- far as it is credited; what it is sent is credited as it is done with; a method nobody serves is unserved.
do
	local h = call_harness()
	h.greet()
	local served: any, first: string?, held = nil, nil, {}
	local stop = h.client:serve(1, "echo", function(call, data)
		served, first = call, data
		call.on_data = function(d: string)
			table.insert(held, d)
			return false
		end
	end)
	h.run()
	local r = h.call_in(5, 1, "echo", "zoe", "hello")
	h.run()
	assert(first == "hello" and served.subject == "zoe" and served.method == "echo" and served.device == DEVICE)
	assert(r.credited == 5, "the first message is always taken")
	h.reply(r, string.rep("i", 1000))
	h.run()
	assert(#held == 1 and r.credited == 5, "what is kept is not credited")
	served.consumed(1000)
	h.run()
	assert(r.credited == 1005)
	for _ = 1, 5 do
		served.send(string.rep("o", 65536))
	end
	served.finish()
	h.run()
	assert(#r.got == 4 and not r.ended, "no more than its credit")
	h.credit(r, 65536)
	h.run()
	assert(#r.got == 5 and r.ended)
	h.finish(r)
	h.run()
	assert(h.client.answers[5] == nil, "over both ways, and let go of")
	-- Cancelled by the caller: told so, and nothing more goes.
	local why: string? = nil
	r = h.call_in(6, 1, "echo", "", "")
	h.run()
	served.on_fault = function(f: string)
		why = f
	end
	h.cancel(r)
	h.run()
	assert(why == "cancelled" and h.client.answers[6] == nil)
	served.send("gone")
	h.run()
	assert(#r.got == 0)
	-- Another scope, another method, or one no longer served: unserved.
	for i, c in { { scope = 2, method = "echo" }, { scope = 1, method = "other" } } do
		r = h.call_in(10 + i, c.scope, c.method, "", "x")
		h.run()
		assert(r.fault == 3, `{c.scope}/{c.method} is unserved`)
	end
	stop()
	h.run()
	r = h.call_in(20, 1, "echo", "", "x")
	h.run()
	assert(r.fault == 3, "no longer served")
end

-- The pipe breaks: every call, made or answered, is lost to it; and what is served is served again down the next one.
do
	local h = call_harness()
	h.greet()
	local faults: { string } = {}
	local made = h.client:call(DEVICE, 1, "m", "")
	made.on_fault = function(f: string)
		table.insert(faults, "made " .. f)
	end
	h.client:serve(1, "echo", function(call)
		call.on_fault = function(f: string)
			table.insert(faults, "answered " .. f)
		end
	end)
	h.run()
	h.call_in(1, 1, "echo", "", "")
	h.run()
	h.self.closed()
	h.run()
	table.sort(faults)
	assert(table.concat(faults, ", ") == "answered lost, made lost", table.concat(faults, ", "))
	assert(next(h.client.calls) == nil and next(h.client.answers) == nil)
end
-- ---------------------------------------------------------------- what is written, as a client ends

-- The cells a client said, of every frame of Cells from the given one on: by what kind each is.
local function cells_said(h: any, from: number?): { { seq: number, kinds: { number } } }
	local out = {}
	for i = (from or 0) + 1, #h.self.said do
		local x = h.self.said[i]
		if x.kind == CELLS then
			local r = codec.reader(x.body)
			local seq = codec.varint(r)
			local kinds = {}
			while r.pos < r.len do
				local kind = codec.u8(r)
				table.insert(kinds, kind % 128)
				if kind < 128 then
					codec.take(r, 16)
				end
				codec.u8(r)
				codec.take(r, 16)
				codec.bytes(r)
			end
			table.insert(out, { seq = seq, kinds = kinds })
		end
	end
	return out
end
local function ack(h: any, seq: number)
	local w = codec.writer()
	codec.put_varint(w, seq)
	h.tell(ACK, codec.string(w))
end
-- What a yielding call comes to, called in a coroutine of its own: nil while it waits.
local function waited(f: () -> (boolean, string?)): { any }
	local out: { any } = {}
	coroutine.wrap(function()
		local ok, why = f()
		out.ok, out.why, out.done = ok, why, true
	end)()
	return out
end
local PIECE_KIND, VALUE_KIND = 4, 3
local function kinds_of(sent: { { seq: number, kinds: { number } } }): string
	local parts = {}
	for _, x in sent do
		table.insert(parts, table.concat(x.kinds, "+"))
	end
	return table.concat(parts, ",")
end

-- A client closed while its pipe is down, as while zspd starts again or a relay blinks: what an editor typed is sealed all
-- the same, and what it wrote, and the piece, are kept, the client dialling again to deliver them; and it lets go of the
-- pipe once they are acknowledged, flushed() saying so then.
do
	local h = harness()
	h.run()
	h.greet()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	ack(h, 1)
	local editor = h.client:text(id, Note.body)
	editor.append("typed as the pipe went")
	h.run()
	h.self.closed()
	h.run()
	h.client:write(1, function(change)
		change.set(id, Note, { title = "u" })
	end)
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	assert(not flushed.done, "said to be flushed with what it wrote undelivered")
	h.laters() -- dialled again
	h.run()
	assert(h.self.connects == 2, "a client closed with what it wrote undelivered did not dial again")
	local from = #h.self.said
	h.greet()
	h.run()
	local sent = cells_said(h, from)
	assert(kinds_of(sent) == `{VALUE_KIND},{PIECE_KIND}`, "what it wrote and what was typed were not delivered: " .. kinds_of(sent))
	assert(h.self.closes == 0, "the pipe was let go of before what it carried was acknowledged")
	ack(h, sent[2].seq)
	h.run()
	assert(flushed.done and flushed.ok, tostring(flushed.why))
	assert(h.self.closes == 1, "the pipe was not let go of once all was acknowledged")
	assert(h.self.timers == 0, "a client closed keeps something awake")
end

-- One closed with nothing to deliver lets go of its pipe at once, as before; and flushed() does not wait.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:close()
	assert(h.self.closes == 1, "the pipe was not let go of at once")
	local flushed = waited(function()
		return h.client:flushed()
	end)
	assert(flushed.done and flushed.ok)
end

-- And one closed with what it wrote never to be acknowledged says so, rather than nothing: with no node to dial, or a scope
-- it may no longer write in once the pipe is up again. Said before the pipe went, it may be durable: it is Uncertain.
for _, why in { "no node", "no right" } do
	local h = harness()
	h.run()
	h.greet()
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	h.self.closed()
	h.run()
	if why == "no node" then
		h.self.refuse = true
	end
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	if why == "no right" then
		h.laters()
		h.run()
		h.tell(ROSTER, string.rep("\0", 8) .. "\1\1" .. string.rep("k", 32)) -- read only
	end
	h.run()
	assert(flushed.done and flushed.ok == false and type(flushed.why) == "string", `{why}: flushed() did not say it failed`)
	assert(zsp.uncertain(flushed.why), `{why}: flushed() did not say it may not be durable: {flushed.why}`)
	assert(h.self.timers == 0, `{why}: a client closed keeps something awake`)
end

-- A client closed with a write unacknowledged, whose pipe throws as it is let go of once that write is acknowledged:
-- flushed() says so, rather than waiting for ever, and nothing is thrown into the host's turn.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	h.self.close_throws = true
	local fine, thrown = pcall(function()
		local w = codec.writer()
		codec.put_varint(w, 1000000)
		h.tell(ACK, codec.string(w))
		h.run()
	end)
	assert(fine, `letting go of the pipe of a client closed threw at nobody: {thrown}`)
	assert(flushed.done and flushed.ok == false and string.find(tostring(flushed.why), "threw as it closed", 1, true), `flushed() was not told what the pipe threw: {flushed.why}`)
	assert(h.self.timers == 0, "a client closed whose pipe threw as it was let go of keeps something awake")
end

-- And one whose pipe says nonsense, as a frame longer than any, and throws as it is let go of for it: flushed() says so,
-- nothing is thrown into the pipe's own turn, and the client dials no more.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	h.self.close_throws = true
	local fine, thrown = pcall(function()
		h.self.receive(string.rep("\128", 6))
		h.run()
		h.laters()
		h.run()
	end)
	assert(fine, `nonsense from the pipe of a client closed threw at nobody: {thrown}`)
	assert(flushed.done and flushed.ok == false and string.find(tostring(flushed.why), "threw as it closed", 1, true), `flushed() was not told what the pipe threw: {flushed.why}`)
	assert(zsp.uncertain(flushed.why), `what was said, and may be durable, was said to have failed: {flushed.why}`)
	assert(h.self.connects == 1, "a client closed whose pipe threw as it was let go of dialled again")
	assert(h.self.timers == 0, "a client closed whose pipe threw as it was let go of keeps something awake")
end

-- A client closed with a write unacknowledged, whose pipe is lost, dials again for it as it would open: and should asking
-- for the pipe throw then, as a host's connect may, flushed() says so, rather than the timer it was dialled by throwing it
-- at nobody; and the client is ended, nothing kept awake.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	h.self.closed()
	h.run()
	h.self.throws = true
	local fine, thrown = pcall(function()
		h.laters()
		h.run()
	end)
	assert(fine, `dialling again for a client closed threw at nobody: {thrown}`)
	assert(flushed.done and flushed.ok == false and string.find(tostring(flushed.why), "no pipe here", 1, true), `flushed() was not told what the pipe threw: {flushed.why}`)
	assert(zsp.uncertain(flushed.why), `what was said, and may be durable, was said to have failed: {flushed.why}`)
	assert(h.self.timers == 0, "a client closed, its pipe throwing as it dialled again, keeps something awake")
end

-- What was written and failed, or may not have been durable, is taken back from what is shown, and what it wrote over or
-- killed is had again as the node has it: a set over a row, a row inserted, and a row deleted, refused as the right to
-- write ends before they are said, refused by the node's Ack, or Uncertain as the pipe goes before the Ack, leave the
-- window as the node has it, not as they would have made it. What else is pending stays.
for _, how in { "before said", "refused by its Ack", "uncertain" } do
	local h = harness()
	h.run()
	h.greet()
	local st: any = nil
	h.client:window({ scope = 1, list = "a", table = Note }, function(x)
		st = x
	end)
	h.run()
	local r1, r2 = "\0\0\0\1" .. string.rep("1", 12), "\0\0\0\1" .. string.rep("2", 12)
	local function titles(): string
		local out = {}
		for _, r in st.rows do
			table.insert(out, tostring(r.title))
		end
		return table.concat(out, ",")
	end
	-- As the node has them, whenever it is asked.
	local function truth()
		local page, _, lo, hi = watch_of(h.last(WATCH))
		local cells = ""
		for i, row in { r1, r2 } do
			cells ..= cell_of(row, 2, 1, 1, h.client:_tag(1, "a") .. codec.u64(i)) .. cell_of(row, 3, 16, 2, if i == 1 then "real-1" else "alive-2")
		end
		h.tell(CELLS, "\0" .. cells)
		synced(h, page, 1, lo, hi)
	end
	truth()
	assert(titles() == "real-1,alive-2", titles())
	local function watches(): number
		local n = 0
		for _, x in h.self.said do
			if x.kind == WATCH then
				n += 1
			end
		end
		return n
	end
	local before = watches()
	h.client:write(1, function(change)
		change.set(r1, Note, { title = "GHOST" })
		change.insert(Note, "a", 3, { title = "PHANTOM" })
		change.delete(r2)
	end)
	local kept = false
	h.client:write(1, function(change)
		change.insert(Note, "a", 4, { title = "kept" })
	end, function()
		kept = true
	end)
	if how == "before said" then
		local w = codec.writer() -- the roster, heard before the writes are said
		codec.put_bytes(w, string.char(ROSTER) .. string.rep("\0", 8) .. "\1\5" .. string.rep("k", 32))
		h.self.receive(codec.string(w))
		h.run()
	else
		h.run()
		assert(#cells_said(h) == 2)
		assert(titles() == "GHOST,PHANTOM,kept", `shown at once, as written: {titles()}`)
		if how == "refused by its Ack" then
			h.tell(ACK, "\1\1") -- the first refused, the second yet to be acknowledged
		else
			h.self.closed()
			h.run()
			h.laters()
			h.run()
			h.tell(ROSTER, string.rep("\0", 8) .. "\1\5" .. string.rep("k", 32)) -- read and call, as the pipe comes up again
		end
	end
	if how ~= "uncertain" then
		assert(watches() > before, `{how}: the window was not had again`)
	end
	truth()
	local want = if how == "refused by its Ack" then "real-1,alive-2,kept" else "real-1,alive-2"
	assert(titles() == want, `{how}: shown as {titles()}, not as the node has it`)
	assert(not kept)
end

-- And what else is pending in a row a refused write wrote over or killed is shown again as written, not lost with it.
do
	local h = harness()
	h.run()
	h.greet()
	local st: any = nil
	h.client:window({ scope = 1, list = "a", table = Note }, function(x)
		st = x
	end)
	h.run()
	local r1 = "\0\0\0\1" .. string.rep("1", 12)
	local function truth()
		local page, _, lo, hi = watch_of(h.last(WATCH))
		h.tell(CELLS, "\0" .. cell_of(r1, 2, 1, 1, h.client:_tag(1, "a") .. codec.u64(1)) .. cell_of(r1, 3, 16, 2, "real-1"))
		synced(h, page, 1, lo, hi)
	end
	truth()
	h.client:write(1, function(change)
		change.set(r1, Note, { title = "mine" })
	end)
	h.run() -- said, and not yet acknowledged
	h.client:write(1, function(change)
		change.delete(r1)
	end)
	local w = codec.writer() -- and the roster, heard before the delete is said
	codec.put_bytes(w, string.char(ROSTER) .. string.rep("\0", 8) .. "\1\5" .. string.rep("k", 32))
	h.self.receive(codec.string(w))
	h.run()
	truth()
	assert(#st.rows == 1 and st.rows[1].title == "mine", "what is pending under what was refused was lost with it")
end

-- What was said to a pipe that went before the node acknowledged it may be durable, the node having taken it: should it
-- never be acknowledged, as the next pipe says the client may no longer write there, says the client is refused, or the
-- roster narrows before it is said again, it is Uncertain, never said to have failed. What was never said to a pipe is
-- plainly never durable.
for _, how in { "revoked as it dials", "revoked before said again", "refused as it dials" } do
	for _, said in { true, false } do
		local h = harness()
		h.run()
		h.greet()
		if not said then
			h.self.closed() -- written as the pipe is down
			h.run()
		end
		local wrote = false
		h.client:write(1, function(change)
			change.insert(Note, "a", 1, { title = "t" })
		end, function()
			wrote = true
		end)
		h.run()
		assert(#cells_said(h) == (if said then 1 else 0))
		if said then
			h.self.closed() -- and the pipe goes before the node acknowledges it
			h.run()
		end
		h.laters()
		h.run()
		local from = #h.self.said
		if how == "revoked as it dials" then
			h.tell(ROSTER, string.rep("\0", 8) .. "\1\1" .. string.rep("k", 32)) -- read only
		elseif how == "refused as it dials" then
			h.tell(ERROR, "\2")
		else
			-- Said again as the pipe comes up, and then, heard with it before that is sent, read only.
			local w = codec.writer()
			codec.put_bytes(w, string.char(ROSTER) .. string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32))
			codec.put_bytes(w, string.char(ROSTER) .. string.rep("\0", 8) .. "\1\1" .. string.rep("k", 32))
			h.self.receive(codec.string(w))
		end
		h.run()
		assert(#cells_said(h, from) == 0, `{how}: it was said again`)
		h.client:close()
		local flushed = waited(function()
			return h.client:flushed()
		end)
		h.run()
		assert(not wrote, `{how}: a write never acknowledged was said to be durable`)
		assert(flushed.done and flushed.ok == false, `{how}: flushed() was not told`)
		if said then
			assert(zsp.uncertain(flushed.why), `{how}: what the node may have taken was said to have failed: {flushed.why}`)
		else
			assert(not zsp.uncertain(flushed.why), `{how}: what was never said was said to be Uncertain: {flushed.why}`)
		end
	end
end

-- And what an editor typed before its row was here, the client closed at once after: it is typed in the row as it is
-- looked for, as far as that got, and sealed, and delivered.
do
	local h = harness()
	h.run()
	h.greet()
	local editor = h.client:text("\0\0\0\1" .. "\106\11\28\45" .. "\1\2\3\4\5\6\7\8", Note.body)
	editor.append("typed before the row was here")
	h.run()
	h.client:close()
	h.run()
	local sent = cells_said(h)
	assert(kinds_of(sent) == tostring(PIECE_KIND), "what was typed was not delivered: " .. kinds_of(sent))
	assert(h.self.closes == 0)
	ack(h, sent[1].seq)
	h.run()
	assert(h.self.closes == 1)
end

-- A change of nothing is a barrier, done once everything written before it is acknowledged, not before; and an editor's
-- sealed() yields until what it typed is.
do
	local h = harness()
	h.run()
	h.greet()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
	end)
	local barrier = false
	h.client:write(1, function() end, function()
		barrier = true
	end)
	h.run()
	assert(not barrier, "a change of nothing was done before what was written before it was acknowledged")
	ack(h, 1)
	h.run()
	assert(barrier)
	local editor = h.client:text(id, Note.body)
	h.run()
	local fetched = h.last(FETCH) :: any
	local w = codec.writer()
	codec.put_varint(w, codec.varint(codec.reader(fetched.body)))
	codec.put_u8(w, 32)
	for _ = 1, 4 do
		codec.put_varint(w, 0)
	end
	h.tell(ANSWER, codec.string(w))
	editor.append("x")
	local sealed = waited(function()
		return editor.sealed()
	end)
	h.run()
	assert(not sealed.done, "sealed() did not wait for what it sealed to be acknowledged")
	local sent = cells_said(h)
	ack(h, sent[#sent].seq)
	h.run()
	assert(sealed.done and sealed.ok)
	local flushed = waited(function()
		return h.client:flushed()
	end)
	assert(flushed.done and flushed.ok, "flushed() with nothing to wait for waited")
end

-- A client closed while the node it speaks to does not come back, which nobody can tell from one that will: it goes on
-- trying, nothing dropped, until flushed() gives up after so long, when it says how much was never delivered, and the
-- client dials no more. sealed() given up on says so too.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	h.self.closed()
	h.run()
	h.client:close()
	h.run()
	assert(h.self.connects == 2, "it did not dial again to deliver what it wrote")
	local flushed = waited(function()
		return h.client:flushed(30)
	end)
	h.run()
	assert(not flushed.done, "flushed() said so while it was still trying")
	h.laters() -- thirty seconds on
	h.run()
	assert(flushed.done and flushed.ok == false and string.find(flushed.why, "2 cells of 1 rows", 1, true), tostring(flushed.why))
	-- Said to a node, on both pipes, and never acknowledged: it may be durable, and so it is said, not that it was not done.
	assert(zsp.uncertain(flushed.why) and not zsp.undelivered(flushed.why), `given up on, what was said was said to be {flushed.why}`)
	assert(h.self.closes == 1, "the pipe was not let go of once it was given up on")
	h.laters()
	h.run()
	assert(h.self.connects == 2, "it dialled again once given up on")
	assert(h.self.timers == 0, "a client given up on keeps something awake")
end

-- A text sealed in a scope this client may no longer write in, its right to taken away as it typed: it is not delivered,
-- and sealed() and flushed() say so, never that it is durable; and nothing is sent of it.
do
	local h = harness()
	h.run()
	h.greet()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	ack(h, 1)
	local editor = h.client:text(id, Note.body)
	h.run()
	local fetched = h.last(FETCH) :: any
	local w = codec.writer()
	codec.put_varint(w, codec.varint(codec.reader(fetched.body)))
	codec.put_u8(w, 32)
	for _ = 1, 4 do
		codec.put_varint(w, 0)
	end
	h.tell(ANSWER, codec.string(w))
	editor.append("typed as the right went")
	h.run()
	local from = #h.self.said
	h.tell(ROSTER, string.rep("\0", 8) .. "\1\1" .. string.rep("k", 32)) -- read only, now
	local sealed = waited(function()
		return editor.sealed()
	end)
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	assert(#cells_said(h, from) == 0, "what may not be written was sent")
	assert(sealed.done and sealed.ok == false, "sealed() said what was never delivered was durable")
	assert(flushed.done and flushed.ok == false, "flushed() said all the client wrote was delivered")
end

-- What a fetch of a row is answered with, as a partial replica with nobody to ask answers it: what is held, nothing.
local function fetched_nothing(h: any)
	local w = codec.writer()
	codec.put_varint(w, codec.varint(codec.reader((h.last(FETCH) :: any).body)))
	codec.put_u8(w, 32)
	for _ = 1, 4 do
		codec.put_varint(w, 0)
	end
	h.tell(ANSWER, codec.string(w))
end

-- And what such a text sealed is taken back from the row, as any write refused is: what is shown of it, by the editor
-- and in the window, is what the node holds, and nothing typed is said to be there that never will be.
do
	local h = harness()
	h.run()
	h.greet()
	local st: any = nil
	h.client:window({ scope = 1, list = "a", table = Note }, function(x)
		st = x
	end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	ack(h, 1)
	local editor = h.client:text(id, Note.body)
	h.run()
	editor.append("real")
	editor.commit()
	h.run()
	local sent = cells_said(h)
	ack(h, sent[#sent].seq)
	h.run()
	editor.append(" GHOST") -- typed, and yet to be sealed,
	h.tell(ROSTER, string.rep("\0", 8) .. "\1\1" .. string.rep("k", 32)) -- as it may no longer write there
	local sealed = waited(function()
		return editor.sealed()
	end)
	h.run()
	assert(sealed.done and sealed.ok == false, "a commit of what was never delivered said it was durable")
	assert(editor.read() == "real", `what was sealed and refused stays in the text: {editor.read()}`)
	assert(st.rows[1] and st.rows[1].body == "real", "what was sealed and refused stays in the window")
end

-- A text a piece of which was said before the pipe went, and may be durable, and another sealed after, never said, both
-- refused as the next pipe says it may no longer write there: what waits on the text is told it is Uncertain, not that
-- it plainly failed, for some of it may have been done.
do
	local h = harness()
	h.run()
	h.greet()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	ack(h, 1)
	local editor = h.client:text(id, Note.body)
	h.run()
	fetched_nothing(h)
	h.run()
	editor.append("one")
	editor.commit()
	h.run() -- said
	h.self.closed() -- and the pipe goes before it is acknowledged
	h.run()
	editor.append(" two")
	editor.commit() -- sealed with no pipe, never said
	h.run()
	h.laters()
	h.run()
	h.tell(ROSTER, string.rep("\0", 8) .. "\1\1" .. string.rep("k", 32)) -- read only, as the pipe comes up
	local sealed = waited(function()
		return editor.sealed()
	end)
	h.run()
	assert(sealed.done and sealed.ok == false and zsp.uncertain(sealed.why), `the editor was told it plainly failed: {sealed.why}`)
end

-- A row sent afresh, as a page is had again, written by this client meanwhile and acknowledged before the page is all
-- sent: the page does not say what this client wrote, as a node never says back what it was written, so what was
-- acknowledged is kept, durable as it is, not taken to be gone.
do
	local h = harness()
	h.run()
	h.greet()
	local st: any = nil
	h.client:window({ scope = 1, list = "a", table = Note }, function(x)
		st = x
	end)
	h.run()
	local r0 = "\0\0\0\1" .. string.rep("0", 12)
	local function said()
		h.tell(CELLS, "\0" .. cell_of(r0, 2, 1, 1, h.client:_tag(1, "a") .. codec.u64(1)) .. cell_of(r0, 3, 16, 2, "before"))
	end
	local page, _, lo, hi = watch_of(h.last(WATCH))
	said()
	synced(h, page, 1, lo, hi)
	assert(st.rows[1].title == "before")
	h.self.closed()
	h.run()
	h.laters()
	h.run()
	h.greet() -- and the page is asked for afresh
	page, _, lo, hi = watch_of(h.last(WATCH))
	said() -- the first of it
	local durable = false
	h.client:write(1, function(change)
		change.set(r0, Note, { title = "ACKED-DURABLE" })
	end, function()
		durable = true
	end)
	h.run()
	local sent = cells_said(h)
	ack(h, sent[#sent].seq) -- acknowledged before the rest of the page
	h.run()
	assert(durable)
	synced(h, page, 1, lo, hi)
	assert(#st.rows == 1 and st.rows[1].title == "ACKED-DURABLE", `what was acknowledged was let go of as the page ended: {st.rows[1] and st.rows[1].title}`)
end

-- And a row a page sent afresh no longer holds, moved away meanwhile, which this client wrote to and had acknowledged as
-- it was being sent: it leaves the page, and nothing else of it is lost, what an editor has in it least of all.
do
	local h = harness()
	h.run()
	h.greet()
	local Noted = { title = Note.title, body = Note.body, note = zsp.string(18) }
	local st: any = nil
	h.client:window({ scope = 1, list = "a", table = Noted }, function(x)
		st = x
	end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Noted, "a", 1, { title = "KEEP-ME" })
	end)
	h.run()
	local sent = cells_said(h)
	ack(h, sent[#sent].seq)
	local editor = h.client:text(id, Noted.body)
	h.run()
	editor.append("base text")
	editor.commit()
	h.run()
	sent = cells_said(h)
	ack(h, sent[#sent].seq)
	h.run()
	local page, _, lo, hi = watch_of(h.last(WATCH))
	synced(h, page, 1, lo, hi)
	assert(#st.rows == 1 and st.rows[1].title == "KEEP-ME")
	h.self.closed()
	h.run()
	h.laters()
	h.run()
	h.greet() -- the page asked for afresh, which, the row moved away meanwhile, will not hold it
	page, _, lo, hi = watch_of(h.last(WATCH))
	h.client:write(1, function(change)
		change.set(id, Noted, { note = "ACKED" })
	end)
	h.run()
	sent = cells_said(h)
	ack(h, sent[#sent].seq) -- before the page is all said
	h.run()
	synced(h, page, 1, lo, hi)
	h.run()
	assert(#st.rows == 0, "a row no longer in the page was kept in it")
	assert(editor.read() == "base text", `what was had in the row was let go of with its place: {editor.read()}`)
end

-- The questions of a scope had again, as something written there is taken back, are all ended before any is asked again:
-- a node sends a row whole only to a question none still asked shows it to, and two may show the same row.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:ask({ scope = 1, table = Note, where = zsp.where.in_list("a") }, function() end)
	h.client:ask({ scope = 1, table = Note, where = zsp.where.in_list("a"), limit = 5 }, function() end)
	h.run()
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "t" })
	end)
	local from = #h.self.said
	local w = codec.writer() -- the roster, heard before the write is said
	codec.put_bytes(w, string.char(ROSTER) .. string.rep("\0", 8) .. "\1\5" .. string.rep("k", 32))
	h.self.receive(codec.string(w))
	h.run()
	local order = {}
	for i = from + 1, #h.self.said do
		local kind = h.self.said[i].kind
		if kind == 32 or kind == 33 then
			table.insert(order, if kind == 32 then "ask" else "unask")
		end
	end
	assert(table.concat(order, ",") == "unask,unask,ask,ask", `a question was asked again while another that shows its rows was still asked: {table.concat(order, ",")}`)
end

-- An editor of a row of scope 2, as fetched, for the tests after.
local function editing(h: any): any
	local function both(rights: string)
		h.tell(ROSTER, string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32) .. "\2" .. rights .. string.rep("k", 32))
	end
	both("\7")
	local id = ""
	h.client:write(2, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	ack(h, 1)
	local editor = h.client:text(id, Note.body)
	h.run()
	local fetched = h.last(FETCH) :: any
	local w = codec.writer()
	codec.put_varint(w, codec.varint(codec.reader(fetched.body)))
	codec.put_u8(w, 32)
	for _ = 1, 4 do
		codec.put_varint(w, 0)
	end
	h.tell(ANSWER, codec.string(w))
	return editor, both
end

-- A text refused in one scope, as the client closes, never cuts short the delivery of what it wrote in another, with its
-- pipe up or down: the pipe is kept until that is acknowledged, and flushed() then says what was refused.
for _, up in { true, false } do
	local h = harness()
	h.run()
	local editor, both = editing(h)
	editor.append("typed as the right went")
	h.run()
	both("\1") -- read only, now, in the editor's scope
	local sealed = waited(function()
		return editor.sealed()
	end)
	local wrote = false
	h.client:write(1, function(change)
		change.insert(Note, "a", 2, { title = "u" })
	end, function()
		wrote = true
	end)
	h.run()
	assert(sealed.done and sealed.ok == false)
	if not up then
		h.self.closed()
		h.run()
	end
	local closes, connects = h.self.closes, h.self.connects
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	assert(not flushed.done and h.self.closes == closes, `{up}: the pipe was let go of with what was written in a scope it may write in unacknowledged`)
	if not up then
		assert(h.self.connects == connects + 1)
		both("\1")
	end
	local sent = cells_said(h)
	ack(h, sent[#sent].seq)
	h.run()
	assert(wrote, `{up}: what was written where it may write was not delivered`)
	assert(flushed.done and flushed.ok == false and string.find(flushed.why, "no longer write", 1, true), `{up}: {flushed.why}`)
	assert(h.self.closes == closes + 1)
end

-- And a text refused as the pipe came up again, sealed while it was down, is told so by its editor for as long as it is
-- asked, whatever else was told it first.
do
	local h = harness()
	h.run()
	local editor, both = editing(h)
	editor.append("typed as the pipe went")
	h.run()
	h.self.closed()
	h.run()
	local first = waited(function()
		return editor.sealed()
	end)
	h.run()
	h.laters()
	h.run()
	both("\1") -- read only, as the pipe comes up
	h.run()
	assert(first.done and first.ok == false, "sealed() said what was refused was durable")
	local again = waited(function()
		return editor.sealed()
	end)
	h.run()
	assert(again.done and again.ok == false, "sealed() asked again said what was refused was durable")
end

-- flushed() called as a close waits for an editor's row to come is told however the close then ends: with nothing to
-- deliver, or refused for good.
for _, how in { "nothing typed", "refused" } do
	local h = harness()
	h.run()
	h.greet()
	local editor = h.client:text("\0\0\0\1" .. "\106\11\28\45" .. "\1\2\3\4\5\6\7\8", Note.body)
	if how == "refused" then
		editor.append("typed before the row was here")
	end
	h.run()
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	if how == "refused" then
		h.tell(ERROR, "\2")
	end
	local fetched = h.last(FETCH) :: any
	local w = codec.writer()
	codec.put_varint(w, codec.varint(codec.reader(fetched.body)))
	codec.put_u8(w, 32)
	for _ = 1, 4 do
		codec.put_varint(w, 0)
	end
	h.tell(ANSWER, codec.string(w))
	h.run()
	assert(flushed.done, `{how}: flushed() was never told how the close ended`)
	assert(flushed.ok == (how == "nothing typed"), `{how}: {flushed.why}`)
end

-- A right to write in one scope ends while what was written there, and in another, is yet to be said: what is there fails
-- at once, and is never said, for a node would refuse it; the rest is said, and delivered, and the client goes on.
do
	local h = harness()
	h.run()
	local function both(one: string)
		h.tell(ROSTER, string.rep("\0", 8) .. "\1" .. one .. string.rep("k", 32) .. "\2\7" .. string.rep("k", 32))
	end
	both("\7")
	local one, two = false, false
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "one" })
	end, function()
		one = true
	end)
	h.client:write(2, function(change)
		change.insert(Note, "a", 1, { title = "two" })
	end, function()
		two = true
	end)
	local from = #h.self.said
	both("\5") -- read and call in scope 1, and no more, before either was said
	local sent = cells_said(h, from)
	assert(#sent == 1 and sent[1].seq == 2, "what may no longer be written was said, or what may was not")
	ack(h, 2)
	h.run()
	assert(two and not one, `delivered: {one}, {two}`)
	assert(h.client.ready and h.self.closes == 0, "the client was let go of")
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	assert(flushed.done and flushed.ok == false and string.find(flushed.why, "no longer write", 1, true), `{flushed.why}`)
end

-- What was said in a scope this client may no longer write in, its right having ended on the way, the node refuses, and
-- names it in the Ack, by its sequence: never durable, and so told; what was written elsewhere, acknowledged with it, is
-- delivered.
do
	local h = harness()
	h.run()
	h.tell(ROSTER, string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32) .. "\2\7" .. string.rep("k", 32))
	local one, two = false, false
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "one" })
	end, function()
		one = true
	end)
	h.client:write(2, function(change)
		change.insert(Note, "a", 1, { title = "two" })
	end, function()
		two = true
	end)
	h.run()
	local sent = cells_said(h)
	assert(#sent == 2 and sent[1].seq == 1 and sent[2].seq == 2)
	h.tell(ACK, "\2\1") -- all up to 2, but for 1
	h.run()
	assert(two and not one, `delivered: {one}, {two}`)
	assert(h.client.ready and h.self.closes == 0, "the client was let go of")
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	assert(flushed.done and flushed.ok == false and string.find(flushed.why, "no longer write", 1, true), `{flushed.why}`)
end

-- A row written, said, and written and said again, its right to write there ending between the two, as the node then says:
-- what the node took before that is durable, and is told so, though the same row was refused after it under the same Ack.
-- Neither the roster nor the Ack says it failed: the roster cannot tell what the node took of what was said before it, and
-- the Ack names what it refused, not its rows. Only what was refused fails.
for _, order in { "roster first", "ack first" } do
	local h = harness()
	h.run()
	h.greet()
	local id = "\0\0\0\1" .. string.pack(">I4", 1800000000) .. "\1\2\3\4\5\6\10\11"
	local before, after = false, false
	h.client:write(1, function(change)
		change.set(id, Note, { title = "in time" })
	end, function()
		before = true
	end)
	h.run()
	h.client:write(1, function(change)
		change.set(id, Note, { title = "too late" })
	end, function()
		after = true
	end)
	h.run()
	local sent = cells_said(h)
	assert(#sent == 2 and sent[1].seq == 1 and sent[2].seq == 2, "both said, before the client heard")
	local function revoke()
		h.tell(ROSTER, string.rep("\0", 8) .. "\1\5" .. string.rep("k", 32)) -- read and call in scope 1, and no more
	end
	if order == "roster first" then
		revoke()
		h.run()
		assert(not before and not after, "what was said was told durable before its Ack")
		assert(#h.client.pending == 2, `{order}: what was said was let go of before its Ack: {#h.client.pending} left`)
	end
	h.tell(ACK, "\2\2") -- both, the second refused
	if order == "ack first" then
		revoke()
	end
	h.run()
	assert(before, `{order}: what the node took was not said to be durable`)
	assert(not after, `{order}: what the node refused was said to be durable`)
	assert(h.client.ready and h.self.closes == 0, "the client was let go of")
	h.client:close()
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	assert(flushed.done and flushed.ok == false and string.find(flushed.why, "no longer write", 1, true), `{order}: {flushed.why}`)
end

-- A client closed and given up on as it dials again to deliver what it wrote says nothing on the pipe it dialled: not even
-- what it framed before it was given up on.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	h.self.closed()
	h.run()
	h.client:close() -- which dials at once, to deliver it
	local flushed = waited(function()
		return h.client:flushed(1)
	end)
	local from = #h.self.said
	h.laters() -- and gives up before it has said anything
	h.run()
	assert(flushed.done and flushed.ok == false, "flushed() said what was given up on was delivered")
	assert(#h.self.said == from, `a client given up on said {#h.self.said - from} frames more`)
end

-- A client a node refuses for good, with what an editor typed before its row was here still to be sealed: it never dials
-- again, and flushed() says it never delivered it.
do
	local h = harness()
	h.run()
	h.greet()
	local editor = h.client:text("\0\0\0\1" .. "\106\11\28\45" .. "\1\2\3\4\5\6\7\8", Note.body)
	editor.append("typed before the row was here")
	h.run()
	h.tell(ERROR, "\2")
	local flushed = waited(function()
		return h.client:flushed()
	end)
	h.run()
	h.laters()
	h.run()
	assert(h.self.connects == 1, "a client refused for good dialled again")
	assert(flushed.done and flushed.ok == false, "flushed() said all it wrote was delivered")
end

-- Two clients that hear what each other writes, as a node would send it; and a way to make one's writing later than the
-- other's, at the same time, by writing as much more elsewhere first.
local function pair()
	local a, b = harness(), harness()
	for _, h in { a, b } do
		h.run()
		h.greet()
	end
	local told = { [a] = 0, [b] = 0 }
	local function share()
		for _, from in { a, b } do
			local to = if from == a then b else a
			for i = told[from] + 1, #from.self.said do
				local x = from.self.said[i]
				if x.kind == CELLS then
					local r = codec.reader(x.body)
					codec.varint(r)
					to.tell(CELLS, "\0" .. codec.rest(r))
				end
			end
			told[from] = #from.self.said
		end
	end
	return a, b, share
end
-- How many rows a client deleted, in what it said from `since` on.
local function graves(h: any, since: number): number
	local n = 0
	for i = since + 1, #h.self.said do
		local x = h.self.said[i]
		if x.kind == CELLS then
			local r = codec.reader(x.body)
			codec.varint(r)
			while r.pos < r.len do
				local tag = codec.u8(r)
				if tag < 128 then
					codec.take(r, 16)
				end
				codec.u8(r)
				codec.take(r, 16)
				codec.bytes(r)
				if tag % 64 == 1 then
					n += 1
				end
			end
		end
	end
	return n
end
local function later(h: any)
	for _ = 1, 30 do
		h.client:write(1, function(change)
			change.insert({ n = zsp.number(16) }, "elsewhere", 0, { n = 1 })
		end)
	end
	h.run()
end

-- A text not given where the document has not come yet is not written: an empty one over it, newer, would wipe what
-- another typed in it meanwhile.
do
	local m = zsp.mirror
	local Doc = m.map({ title = zsp.string(16), notes = zsp.text(17) })
	local a, b, share = pair()
	local da: any = m.open(a.client, { scope = 1, name = "unheard", schema = Doc })
	local db: any = m.open(b.client, { scope = 1, name = "unheard", schema = Doc })
	a.run()
	b.run()
	da.set({ notes = "what a typed" })
	a.run()
	later(b)
	db.set({ title = "hello" }) -- b has heard nothing of the document
	b.run()
	share()
	assert(da.state().title == "hello")
	assert(da.state().notes == "what a typed", "what a typed was wiped by what b did not say")
	assert(db.state().notes == "what a typed")
	da.stop()
	db.stop()
end

-- A key of a record within a key let go of is let go of as a key is, not deleted, which would be for ever: so that it can
-- be set again, in the change that sets its key again or any after.
do
	local m = zsp.mirror
	local Doc = m.map({ title = zsp.string(16), outer = m.record(m.map({ inner = m.record(zsp.number(17)) })) })
	local h = harness()
	h.run()
	h.greet()
	local d: any = m.open(h.client, { scope = 1, name = "keys", schema = Doc })
	h.run()
	for _, step in { { "1", { x = { inner = { k = 1 } } } }, { "2", {} }, { "3", { x = { inner = { k = 42 } } } }, { "4", { x = { inner = { k = 99 } } } } } :: { any } do
		d.set({ title = step[1], outer = step[2] })
		h.run()
		local x = d.state().outer.x
		local want = if step[2].x then step[2].x.inner.k else nil
		assert((if x then x.inner.k else nil) == want, `set {step[1]}`)
	end
	d.stop()
end
-- And one another put in it while it was let go of here, let go of by what this writes next, is too.
do
	local m = zsp.mirror
	local Doc = m.map({ groups = m.record(m.map({ members = m.record(zsp.string(16)) })) })
	local a, b, share = pair()
	local da: any = m.open(a.client, { scope = 1, name = "groups", schema = Doc })
	local db: any = m.open(b.client, { scope = 1, name = "groups", schema = Doc })
	a.run()
	b.run()
	da.set({ groups = { team = { members = { alice = "lead" } } } })
	a.run()
	share()
	db.set({ groups = { team = { members = { alice = "lead", bob = "eng" } } } })
	b.run()
	later(a)
	da.set({ groups = {} }) -- after what b did, which a has not heard
	a.run()
	share()
	local since = #a.self.said
	da.set({ groups = { other = { members = {} } } }) -- and so bob, in team let go of, is let go of too
	a.run()
	assert(graves(a, since) == 0, "a key was deleted, for ever, at a node, which keeps what is deleted")
	share()
	assert(da.state().groups.team == nil, "team is let go of")
	db.set({ groups = { other = { members = {} }, team = { members = { bob = "back" } } } })
	b.run()
	share()
	local team = da.state().groups.team
	assert(team and team.members.bob == "back", "bob can never be set again")
	assert(db.state().groups.team.members.bob == "back")
	da.stop()
	db.stop()
end

-- And the key set again with it, here, has it as it is set: what is set again is not let go of after.
do
	local m = zsp.mirror
	local Doc = m.map({ groups = m.record(m.map({ members = m.record(zsp.string(16)) })) })
	local a, b, share = pair()
	local da: any = m.open(a.client, { scope = 1, name = "again", schema = Doc })
	local db: any = m.open(b.client, { scope = 1, name = "again", schema = Doc })
	a.run()
	b.run()
	da.set({ groups = { team = { members = { alice = "lead" } } } })
	a.run()
	share()
	db.set({ groups = { team = { members = { alice = "lead", bob = "eng" } } } })
	b.run()
	later(a)
	da.set({ groups = {} })
	a.run()
	share()
	da.set({ groups = { team = { members = { bob = "mine" } } } })
	a.run()
	share()
	local team = da.state().groups.team
	assert(team and team.members.bob == "mine", "what was set again was let go of after")
	assert(db.state().groups.team.members.bob == "mine")
	da.stop()
	db.stop()
end

-- Concurrent edits of a character of more than one byte are of whole characters: what they make is UTF-8 still.
do
	local m = zsp.mirror
	local Doc = m.map({ body = zsp.text(16) })
	local a, b, share = pair()
	local da: any = m.open(a.client, { scope = 1, name = "utf8", schema = Doc })
	local db: any = m.open(b.client, { scope = 1, name = "utf8", schema = Doc })
	a.run()
	b.run()
	da.set({ body = "caf\u{e9}" })
	a.run()
	share()
	da.set({ body = "caf\u{e8}" })
	a.run()
	db.set({ body = "caf\u{ea}" })
	b.run()
	share()
	local x = da.state().body
	assert(x == db.state().body)
	assert(x == "caf\u{e8}\u{ea}" or x == "caf\u{ea}\u{e8}", `what they made is {x}, UTF-8: {utf8.len(x) ~= nil}`)
	da.stop()
	db.stop()
end

-- What is asked of a scope this client may not read says so, as a question of its own does, rather than load for ever.
do
	local m = zsp.mirror
	local h = harness()
	h.run()
	h.greet()
	local Doc = m.map({ items = m.list(18, m.map({ name = zsp.string(16) })) })
	local mine, theirs = "", ""
	local own = h.client:ask({ scope = 99, table = { name = zsp.string(16) } }, function(x)
		mine = x.status
	end)
	local q = m.ask(h.client, { scope = 99, name = "doc", schema = Doc }, { "items" }, {}, function(f)
		theirs = f.status
	end)
	h.run()
	assert(mine == "denied")
	assert(theirs == "denied", "it loads for ever")
	own.stop()
	q.stop()
end

-- What answers at once, as a record asked about does once what this client may do is known, is said after loading and
-- not before it: so what is said last is what answers, with its keys.
do
	local m = zsp.mirror
	local h = harness()
	h.run()
	h.greet()
	local Doc = m.map({ tags = m.record(zsp.string(16)) })
	local said: { any } = {}
	local q = m.ask(h.client, { scope = 1, name = "tagged", schema = Doc }, { "tags" }, {}, function(f)
		table.insert(said, f)
	end)
	assert(said[1].status == "loading" and said[1].keys ~= nil, "loading is said first, as of a record")
	assert(said[#said].keys ~= nil, "what answered was said over by loading, with no keys")
	q.stop()
end

-- Each key let go of is let go of once, however many keys let go of it is within: no row is written twice in one place by
-- one change.
local function twice(h: any, since: number): boolean
	for i = since + 1, #h.self.said do
		local x = h.self.said[i]
		if x.kind == CELLS then
			local r = codec.reader(x.body)
			codec.varint(r)
			local seen, id = {}, ""
			while r.pos < r.len do
				local tag = codec.u8(r)
				if tag < 128 then
					id = codec.take(r, 16)
				end
				local slot = codec.u8(r)
				codec.take(r, 16)
				codec.bytes(r)
				if seen[id .. string.char(slot)] then
					return true
				end
				seen[id .. string.char(slot)] = true
			end
		end
	end
	return false
end
do
	local m = zsp.mirror
	local Doc = m.map({ a = m.record(m.map({ b = m.record(m.map({ c = m.record(zsp.string(16)) })) })) })
	local p1, p2, share = pair()
	local d1: any = m.open(p1.client, { scope = 1, name = "deep", schema = Doc })
	local d2: any = m.open(p2.client, { scope = 1, name = "deep", schema = Doc })
	p1.run()
	p2.run()
	d1.set({ a = { k1 = { b = { k2 = { c = { x = "1" } } } } } })
	p1.run()
	share()
	d2.set({ a = { k1 = { b = { k2 = { c = { x = "1", k4 = "v" } } } } } })
	p2.run()
	later(p1)
	d1.set({ a = {} })
	p1.run()
	share()
	local since = #p1.self.said
	d1.set({ a = { other = { b = {} } } }) -- and so k4, in k2 in k1, both let go of, is let go of too
	p1.run()
	assert(not twice(p1, since), "a row written twice in one place, by one change")
	d1.stop()
	d2.stop()
end
-- Nor is any gone into for ever, where rows say each is in the other: a map in a key of a record in it.
do
	local m = zsp.mirror
	local h = harness()
	h.run()
	h.greet()
	local Doc = m.map({ title = zsp.string(16) })
	local d: any = m.open(h.client, { scope = 1, name = "loop", schema = Doc })
	h.run()
	local raw = zsp.custom(255, function(v)
		return v
	end, function(v)
		return v
	end)
	local function where(owner: string, field: string, kind: number, extra: string): string
		local w = codec.writer()
		codec.put(w, owner)
		codec.put_bytes(w, field)
		codec.put_u8(w, kind)
		codec.put(w, extra)
		return codec.string(w)
	end
	local b = "\0\0\0\1" .. string.rep("b", 12)
	local e = d._derive(b, "rec", "k")
	h.client:write(1, function(change)
		change.set(b, { ["\0where"] = raw }, { ["\0where"] = where(e, "m", 0, "") }) -- a map, in e
		change.set(e, { ["\0where"] = raw }, { ["\0where"] = where(b, "rec", 2, "\0k") }) -- a key of b's, let go of
		change.place(b, "mirror/loop", 0)
		change.place(e, "mirror/loop", 0)
	end)
	h.run()
	d.set({ title = "still" })
	h.run()
	assert(d.state().title == "still")
	d.stop()
end

-- What is said first is said once: what answers at once, the same, is not said again.
do
	local m = zsp.mirror
	local h = harness()
	h.run()
	h.greet()
	local Doc = m.map({ items = m.list(18, m.map({ name = zsp.string(16) })) })
	local said: { any } = {}
	local q = m.ask(h.client, { scope = 1, name = "once", schema = Doc }, { "items" }, {}, function(f)
		table.insert(said, f)
	end)
	assert(#said == 1, `loading was said {#said} times`)
	assert(table.isfrozen(said[1].totals), "and can be changed")
	q.stop()
end

-- What is asked about and stopped by what answers at once, as it is asked, is stopped: every question with it.
do
	local m = zsp.mirror
	local h = harness()
	h.run()
	local made, stopped = 0, 0
	local ask = h.client.ask
	h.client.ask = function(self: any, q: any, f: any)
		made += 1
		local a = ask(self, q, f)
		return {
			move = a.move,
			stop = function()
				stopped += 1
				a.stop()
			end,
		}
	end
	local Ref = zsp.custom(17, function(v)
		return v
	end, function(v)
		return v
	end)
	local Doc = m.map({ items = m.list(16, m.map({ title = zsp.string(16), ref = Ref })) })
	local statuses: { string } = {}
	local q: any
	q = m.ask(h.client, { scope = 1, name = "leak", schema = Doc }, { "items" }, { where = zsp.where.refers("ref", 99, zsp.where.in_list("other")) }, function(f)
		table.insert(statuses, f.status)
		if f.status == "denied" then
			q.stop()
		end
	end)
	h.greet() -- and so it is asked, and denied at once
	h.run()
	assert(table.find(statuses, "denied"), `said {table.concat(statuses, ",")}`)
	assert(made > 0 and stopped == made, `{made} asked and {stopped} stopped`)
end

-- A cell that is nonsense, or one a node would not keep, makes no row and tells no one of any: not a row not held, which
-- would be held then for nothing (for good, while a question is asked), nor one held and shown, which is as it was.
do
	local ghost, y = string.pack(">I4I4", 1, 1) .. string.rep("g", 8), string.pack(">I4I4", 1, 1) .. string.rep("y", 8)
	local n = 0
	local function cell(id: string, kind: number, slot: number, body: string, time: string?): string
		n += 1
		local w = codec.writer()
		codec.put_u8(w, kind)
		codec.put(w, id)
		codec.put_u8(w, slot)
		codec.put(w, (time or string.pack(">I4", 27466)) .. string.pack(">I2I2", n, 0) .. string.rep("s", 8))
		codec.put_bytes(w, body)
		return codec.string(w)
	end
	local piece = string.rep("p", 8) .. "\1" .. string.rep("\0", 12) .. "\2hi"
	local cases: { { what: string, bad: (string) -> string, ends: boolean } } = {
		{ what = "a cell cut short after its row", bad = function()
			return "\3" .. ghost
		end, ends = true },
		{ what = "a value in slot 5", bad = function()
			return cell(ghost, 3, 5, "x")
		end, ends = true },
		{ what = "a place in slot 0 of a row shown", bad = function(tag)
			return cell(y, 2, 0, tag .. codec.u64(2))
		end, ends = true },
		{ what = "a place in another scope's list", bad = function(tag)
			return cell(ghost, 2, 1, string.pack(">I4", 2) .. string.sub(tag, 5) .. codec.u64(1))
		end, ends = false },
		{ what = "a bundle of no stamps, of a row shown", bad = function()
			return cell(y, 5, 17, string.pack(">I4", 0))
		end, ends = false },
		{ what = "a piece of a time no clock reaches", bad = function()
			return cell(ghost, 4, 17, piece, "\128\0\0\0")
		end, ends = false },
	}
	for _, case in cases do
		local h = harness()
		h.run()
		h.greet()
		local shown = 0
		h.client:window({ scope = 1, list = "a", table = Note }, function()
			shown += 1
		end)
		h.run()
		local tag = h.client:_tag(1, "a")
		h.tell(CELLS, "\0" .. cell(y, 2, 1, tag .. codec.u64(1)) .. cell(y, 3, 16, "titled"))
		h.client:ask({ scope = 1, table = Note, limit = 5 }, function() end) -- while which a row let go of is kept a while
		h.run()
		local followed = 0
		h.client:follow(function()
			followed += 1
		end)
		local before = shown
		h.tell(CELLS, "\0" .. case.bad(tag))
		assert(h.self.closes == (if case.ends then 1 else 0), `{case.what}: the pipe`)
		assert(followed == 0, `{case.what}: a row was told of`)
		assert(h.client:held(ghost) == nil, `{case.what}: a row was made of it`)
		assert(case.ends or shown == before, `{case.what}: what is shown was shown again`)
	end
end

-- A change that fails, in rows where no editor had anything open, tells nothing of them: they are as they were, and were
-- shown so.
do
	local h = harness()
	h.run()
	h.greet()
	local shown = 0
	h.client:window({ scope = 1, list = "a", table = Note }, function()
		shown += 1
	end)
	h.run()
	local id = ""
	h.client:write(1, function(change)
		id = change.insert(Note, "a", 1, { title = "t" })
	end)
	h.run()
	local followed = 0
	h.client:follow(function()
		followed += 1
	end)
	local before = shown
	assert(not pcall(function()
		h.client:write(1, function(change)
			change.set(id, Note, { title = "nope" })
			error("not after all")
		end)
	end))
	h.run()
	assert(followed == 0, "a row was told of")
	assert(shown == before, "what is shown was shown again")
end

-- What an editor seals by sealed() is shown as this client's, in a scope that says whose things are, as what commit() seals
-- is: not left as nobody's until something else shows the row.
do
	local AUTHOR = 17
	local Body = { body = zsp.text(17), by = zsp.author(17), writers = zsp.authors(17) }
	local h = harness()
	h.run()
	h.tell(ROSTER, string.rep("\0", 8) .. "\2\135" .. string.rep("k", 32))
	h.tell(AUTHOR, "\0" .. string.rep("d", 32) .. "\2me")
	local seen: any = nil
	h.client:window({ scope = 2, list = "a", table = Body }, function(st)
		seen = st
	end)
	h.run()
	local id = ""
	h.client:write(2, function(change)
		id = change.insert(Body, "a", 1, {})
	end)
	h.run()
	ack(h, 1)
	h.run()
	local editor = h.client:text(id, Body.body)
	editor.append("hello")
	h.run()
	local sealed = waited(function()
		return editor.sealed()
	end)
	h.run()
	local row = seen.rows[1]
	assert(row.body == "hello", `the text is {row.body}`)
	assert(row.by == "me" and #row.writers == 1 and row.writers[1] == "me", `what was sealed is {row.by}'s`)
	local _ = sealed
end

-- A write once close() has been called throws: it would never be sent, and nothing would say so. A second close() is the
-- first's.
do
	local h = harness()
	h.run()
	h.greet()
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "before" })
	end)
	h.run()
	local flushed = waited(function()
		h.client:close()
		return h.client:flushed()
	end)
	local fine, why = pcall(h.client.write, h.client, 1, function(change)
		change.insert(Note, "a", 2, { title = "after" })
	end)
	assert(not fine and string.find(tostring(why), "closed", 1, true), `a write after close() was taken: {why}`)
	h.run()
	ack(h, 1)
	h.run()
	h.client:close()
	assert(flushed.done and flushed.ok, `close() said {flushed.why}`)
end

-- What was written and never said to a node, given up on by whoever waits, is said to be undelivered, not uncertain.
do
	local h = harness()
	h.run()
	h.greet()
	h.self.closed()
	h.run()
	h.self.refuse = true -- no pipe to say it on
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "never said" })
	end)
	h.run()
	local flushed = waited(function()
		return h.client:flushed(5)
	end)
	h.run()
	h.laters()
	h.run()
	assert(flushed.done and flushed.ok == false, "flushed() did not give up")
	assert(zsp.undelivered(flushed.why) and not zsp.uncertain(flushed.why), `what was never said was said to be {flushed.why}`)
end

-- A frame announced longer than MAX_FRAME, which no node says, is nonsense: the pipe is let go of at once, nothing held
-- for it.
do
	local h = harness()
	h.run()
	h.greet()
	local closes = h.self.closes
	h.self.receive("\x81\x80\x80\x02") -- 4 MiB and a byte
	h.run()
	assert(h.self.closes == closes + 1, "a pipe announcing a frame longer than any node says was read on")
end

-- A frame as large as a node says, 4 MiB, in pieces of 4 KiB, is joined once, when it is all there: not again with each
-- piece, which took over a second for one frame. Counted by how often its input pieces are joined and how many are held
-- at peak rather than timed, so a busy machine does not flake it.
do
	local h = harness()
	h.run()
	h.greet()
	local body = string.rep("x", 4 * 1048576 - 16)
	local w = codec.writer()
	codec.put_bytes(w, string.char(ERROR) .. "\0" .. body) -- an Error of no consequence: what matters is its size
	local frame = codec.string(w)
	local pieces = (h.client :: any).input :: { string }
	local joins, peak = 0, 0
	for at = 1, #frame, 4096 do
		local was = #pieces
		h.self.receive(string.sub(frame, at, at + 4095))
		if #pieces <= was then
			joins += 1
		end
		if #pieces > peak then
			peak = #pieces
		end
	end
	h.run()
	local want_peak = math.floor((#frame - 1) / 4096)
	assert(joins == 1 and peak == want_peak and #pieces == 0, `a 4 MiB frame in 4 KiB pieces was joined {joins} times (peak {peak} of {want_peak} held, {#pieces} left)`)
end

-- A handler that throws ends the call it answers, cancelled, rather than leaving whoever called waiting for good; what it
-- threw is thrown on a turn of its own.
do
	local h = call_harness()
	h.greet()
	h.client:serve(1, "fails", function()
		error("the handler's own", 0)
	end)
	h.run()
	local c = h.call_in(3, 1, "fails", "", "")
	local fine = pcall(h.run)
	assert(not fine, "what the handler threw was not thrown")
	assert(c.cancelled, "the call a throwing handler answers is left open")
end

-- A handler that yields, as one that asks another device first does, holds up nothing: the client reads on, and the
-- handler goes on when it is resumed, its call answered in order.
do
	local h = call_harness()
	h.greet()
	local waiting: thread? = nil
	h.client:serve(1, "slow", function(call, data)
		call.send("first")
		waiting = coroutine.running()
		coroutine.yield()
		call.send("then " .. data)
		call.finish()
	end)
	h.run()
	-- As a socket's reader would: the client's reading is its coroutine, which must not be left suspended.
	local reader = coroutine.create(function()
		h.call_in(4, 1, "slow", "", "q")
	end)
	assert(coroutine.resume(reader))
	assert(coroutine.status(reader) == "dead", "a handler that yields froze the client's reading")
	h.run()
	local c = h.self.theirs[4]
	assert(waiting ~= nil and h.next(c) == "first", "the handler did not begin")
	assert(coroutine.resume(waiting :: thread))
	h.run()
	assert(h.next(c) == "then q" and c.ended, "the handler's call was not answered in order")
end

-- No more than 256 methods are served at once, as a node refuses the next, and the client with it, every time it dials
-- again: the 257th throws, and stopping one makes room.
do
	local h = call_harness()
	h.greet()
	local stops = {}
	for i = 1, 256 do
		table.insert(stops, h.client:serve(1, `m{i}`, function() end))
	end
	local fine, why = pcall(h.client.serve, h.client, 1, "one too many", function() end)
	assert(not fine and string.find(tostring(why), "256 methods at most", 1, true), `the 257th was served: {why}`)
	h.client:serve(1, "m1", function() end) -- serving one served already takes no more room
	stops[2]()
	h.client:serve(1, "in its place", function() end)
end

-- An End said twice is heard once.
do
	local h = call_harness()
	h.greet()
	local call = h.client:call(DEVICE, 1, "m", "x")
	local ends = 0
	call.on_end = function()
		ends += 1
	end
	h.run()
	local r = h.last("m")
	h.finish(r)
	r.over = false
	h.finish(r)
	h.run()
	assert(ends == 1, `on_end fired {ends} times`)
end

-- on_room only once nothing waits for credit, as what waits goes first; consumed() after the other side's End credits
-- nothing; and consumed takes only a whole number of bytes.
do
	local h = call_harness()
	h.greet()
	local call = h.client:call(DEVICE, 1, "m", "")
	local rooms = 0
	call.on_room = function()
		rooms += 1
	end
	call.on_data = function()
		return false
	end
	h.run()
	local r = h.last("m")
	call.send(string.rep("x", WINDOW)) -- all there is room for
	call.send("more") -- which waits
	h.run()
	h.credit(r, 2) -- not enough for it
	h.run()
	assert(rooms == 0, `on_room fired {rooms} times while a message still waited`)
	h.credit(r, 2)
	h.run()
	assert(rooms == 1, `on_room fired {rooms} times once the message went`)
	h.reply(r, "kept")
	h.finish(r)
	h.run()
	local before = r.credited
	call.consumed(4)
	h.run()
	assert(r.credited == before, "credit was given after the other side's End")
	for _, n in { -1, 1.5 } do
		assert(not pcall(call.consumed, n), `consumed({n}) was taken`)
	end
end

-- Calls around close(): a call open as the client closes hears the rest of it, its answer and its end, rather than being
-- dropped; once close() is called, call() and serve() refuse, as write() does; and a call made to it is unserved.
do
	local h = call_harness()
	h.greet()
	local answered = h.spawn(function()
		return h.client:request(DEVICE, 1, "m", "question")
	end)
	h.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "to deliver" })
	end)
	h.run()
	local r = h.last("m")
	h.client:close() -- which waits for what it wrote to be acknowledged
	h.run()
	assert(not pcall(h.client.call, h.client, DEVICE, 1, "m", "x"), "call() after close() was taken")
	assert(not pcall(h.client.serve, h.client, 1, "late", function() end), "serve() after close() was taken")
	h.reply(r, "an answer")
	h.finish(r)
	h.run()
	assert(answered.done and answered.values[1] == "an answer", `the request said {answered.values[1]}, {answered.values[2]}`)
	local c = h.call_in(11, 1, "anything", "", "")
	h.run()
	assert(c.fault == 3, "a call to a client closing was not refused")
end

-- A host whose connect yields, as one over a real socket does (net.socket): each dial waits until the test gives it its
-- pipe. Everything the client is given to run later, or soon, runs as a task of its own, so that a dial in it may yield.
local function yielding()
	local self: any = { dials = {}, later = {}, deferred = {}, client = nil }
	local function spawn(f: () -> ())
		local ok, why = coroutine.resume(coroutine.create(f))
		assert(ok, why)
	end
	local function frames(d: any, data: buffer)
		local all = d.partial .. buffer.tostring(data)
		local at = 1
		while true do
			local n, shift, p = 0, 0, at
			while p <= #all and string.byte(all, p) >= 128 do
				n += (string.byte(all, p) - 128) * 2 ^ shift
				shift += 7
				p += 1
			end
			if p > #all then
				break
			end
			n += string.byte(all, p) * 2 ^ shift
			p += 1
			if p + n - 1 > #all then
				break
			end
			table.insert(d.said, string.byte(all, p))
			at = p + n
		end
		d.partial = string.sub(all, at)
	end
	local host = {
		credential = "x",
		now = function(): number
			return 1800000000
		end,
		random = function(n: number): string
			return string.rep("r", n)
		end,
		defer = function(f: () -> ())
			table.insert(self.deferred, f)
		end,
		after = function(_: number, f: () -> ())
			local live = true
			table.insert(self.later, function()
				if live then
					live = false
					f()
				end
			end)
			return function()
				live = false
			end
		end,
		connect = function(receive: any, closed: any): any
			local d = { receive = receive, closed = closed, said = {}, partial = "", closes = 0, co = coroutine.running() }
			table.insert(self.dials, d)
			coroutine.yield() -- until the test gives it its pipe
			return {
				send = function(data: buffer)
					frames(d, data)
				end,
				close = function()
					d.closes += 1
				end,
			}
		end,
	}
	function self.run()
		while #self.deferred > 0 do
			spawn(table.remove(self.deferred, 1))
		end
	end
	function self.laters()
		local due = self.later
		self.later = {}
		for _, f in due do
			spawn(f)
		end
		self.run()
	end
	-- The dial's connect returns its pipe.
	function self.give(d: any)
		local ok, why = coroutine.resume(d.co)
		assert(ok, why)
		self.run()
	end
	function self.tell(d: any, kind: number, body: string)
		local w = codec.writer()
		codec.put_bytes(w, string.char(kind) .. body)
		d.receive(codec.string(w))
		self.run()
	end
	function self.ack(d: any, seq: number)
		local w = codec.writer()
		codec.put_varint(w, seq)
		self.tell(d, ACK, codec.string(w))
	end
	spawn(function()
		self.client = zsp.connect(host)
	end)
	-- The first dial given its pipe, and the node's roster: the client is up.
	self.give(self.dials[1])
	self.tell(self.dials[1], ROSTER, string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32))
	return self
end

-- A client closed while a dial's connect yields, with nothing to deliver: the pipe that dial is given once the client is
-- done is let go of at once, and nothing is said on it, not even HELLO; nor is its end anything of the client's, which
-- dials no more. (A closed client held it open for good, saying HELLO on it.)
do
	local y = yielding()
	local first = y.dials[1]
	first.closed() -- the pipe lost: the client dials again, later
	y.laters()
	assert(#y.dials == 2, `{#y.dials} dials`)
	local second = y.dials[2]
	y.client:close()
	y.run()
	y.give(second)
	assert(second.closes == 1, `the pipe had once the client was done was closed {second.closes} times`)
	assert(#second.said == 0, `the client said {#second.said} frames on a pipe it no longer wanted, the first {second.said[1]}`)
	second.closed()
	y.laters()
	assert(#y.dials == 2, `a client done dialled again: {#y.dials} dials`)
end

-- A client closed with a write to deliver, while a dial's connect yields: close() waits for that dial rather than dialling
-- again, and delivers on its pipe; and every pipe it opened is let go of once it is done. (It dialled a second, both
-- were given pipes, and the one it went on without read into the same input as the other, its half frame swallowing the
-- other's Ack, and lost the client the pipe it was using when it closed.)
do
	local y = yielding()
	local first = y.dials[1]
	y.client:write(1, function(change)
		change.insert(Note, "a", 1, { title = "x" })
	end)
	y.run()
	first.closed()
	y.laters()
	assert(#y.dials == 2, `{#y.dials} dials`)
	local second = y.dials[2]
	local flushed = waited(function()
		y.client:close()
		return y.client:flushed()
	end)
	y.run()
	assert(#y.dials == 2, `close() dialled again with a dial in flight: {#y.dials} dials`)
	y.give(second)
	assert(second.said[1] == HELLO, `the pipe first said {second.said[1]}`)
	y.tell(second, ROSTER, string.rep("\0", 8) .. "\1\7" .. string.rep("k", 32))
	y.ack(second, 1)
	y.run()
	assert(flushed.done and flushed.ok, `close() delivered {flushed.ok}: {flushed.why}`)
	assert(#y.dials == 2, `{#y.dials} dials`)
	for i, d in y.dials do
		assert(d.closes == 1 or (i == 1), `pipe {i} closed {d.closes} times`)
	end
	assert(second.closes == 1, `the pipe delivered on was closed {second.closes} times`)
end

-- A pipe told closed while its connect still yields is never the client's: the pipe connect then gives back is let go of,
-- nothing is said on it, and the client dials again, once.
do
	local y = yielding()
	local first = y.dials[1]
	first.closed()
	y.laters()
	local second = y.dials[2]
	second.closed() -- before connect returns
	y.give(second)
	assert(second.closes == 1 and #second.said == 0, `a pipe told closed as it was had was used: {second.closes} closes, {#second.said} frames`)
	y.laters()
	assert(#y.dials == 3, `{#y.dials} dials, not 3`)
	y.give(y.dials[3])
	assert(y.dials[3].said[1] == HELLO, "the next pipe did not say HELLO")
end

-- A handler that yields before it sets what hears its call, as one waiting on something else does: what the caller sends
-- meanwhile is held, uncredited, and heard in order once the handler has set on_data and on_end, its End too. (It was
-- credited and dropped, and its End with it: the caller took it for heard, and whoever waited for the End waited for good.)
do
	local h = call_harness()
	h.greet()
	local gate: thread? = nil
	local got: { string } = {}
	local ended = false
	h.client:serve(1, "gated", function(call, first)
		table.insert(got, first)
		gate = coroutine.running()
		coroutine.yield() -- until the gate opens
		call.on_data = function(d)
			table.insert(got, d)
		end
		call.on_end = function()
			ended = true
			call.finish()
		end
	end)
	h.run()
	local c = h.call_in(7, 1, "gated", "", "first")
	h.run()
	local credited = c.credited
	h.reply(c, "second")
	h.finish(c)
	h.run()
	assert(c.credited == credited, `what was held was credited: {c.credited - credited} bytes`)
	assert(#got == 1 and not ended, "what came before the handler set what hears it was heard by nothing")
	assert(coroutine.resume(gate :: thread))
	h.run()
	assert(#got == 2 and got[2] == "second", `{#got - 1} of 1 delivered`)
	assert(ended, "the End held was not heard")
	assert(c.credited == credited + #"second", `{c.credited - credited} bytes credited once it was heard`)
	assert(c.ended, "the handler's own End was not said")
end

-- One that sets only on_data, and is done: what came is heard once it is done, and an End with no on_end is nothing.
do
	local h = call_harness()
	h.greet()
	local gate: thread? = nil
	local got: { string } = {}
	h.client:serve(1, "half", function(call)
		gate = coroutine.running()
		coroutine.yield()
		call.on_data = function(d)
			table.insert(got, d)
		end
	end)
	h.run()
	local c = h.call_in(8, 1, "half", "", "")
	h.run()
	h.reply(c, "a")
	h.reply(c, "b")
	h.run()
	assert(#got == 0, "heard before the handler was done or had set both")
	assert(coroutine.resume(gate :: thread))
	h.run()
	assert(#got == 2 and got[1] == "a" and got[2] == "b", `heard {#got}, in another order or none`)
end

-- A client of the device's local space says so in its Hello (32), and writes there only once the node's Hello has said
-- it is that space: a node that does not, as one that predates it, binding the client to the device's space instead, is
-- written nothing, and the client dials no more.
do
	for _, said_local in { true, false } do
		local h = harness()
		h.run()
		local mine = h.client:local_space()
		h.run()
		local hello = h.last(HELLO) :: Said
		assert(string.byte(hello.body, 2) == 36, `the Hello's flags were {string.byte(hello.body, 2)}`)
		h.tell(HELLO, "\1" .. string.char(if said_local then 32 else 0) .. string.rep("\0", 32) .. "\0\0")
		h.greet()
		local before = #h.self.said
		-- Closed, it says so to whoever writes, rather than take what it will never deliver.
		local took = pcall(mine.write, mine, 1, function(change)
			change.insert(Note, "drafts", 1, { title = "kept here" })
		end)
		assert(took == said_local, if said_local then "a write was refused" else "a write was taken")
		h.run()
		local wrote = false
		for i = before + 1, #h.self.said do
			wrote = wrote or h.self.said[i].kind == CELLS
		end
		assert(wrote == said_local, if said_local then "nothing was written to the local space" else "written to a node that is not it")
		if not said_local then
			local dialled = h.self.connects
			h.laters()
			h.run()
			assert(h.self.connects == dialled, "it dialled again")
		end
	end
	-- And one of the device's space, told it is of the local one, goes no further either.
	local h = harness()
	h.run()
	h.tell(HELLO, "\1\32" .. string.rep("\0", 32) .. "\0\0")
	h.greet()
	local before = #h.self.said
	assert(not pcall(h.client.write, h.client, 1, function(change)
		change.insert(Note, "notes", 1, { title = "not here" })
	end), "a write was taken")
	h.run()
	for i = before + 1, #h.self.said do
		assert(h.self.said[i].kind ~= CELLS, "written to the local space as to the device's")
	end
end

print("ok")
