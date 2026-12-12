--!strict

local codec = require("../zsp/codec")
local held_cells = require("../zsp/client").cells
local sha256 = require("../zsp/sha256")
local text = require("../zsp/text")
local zsp = require("../zsp")
local m = zsp.mirror

if require("@lune/process").env.ZSP_FAIL then
	error("failing, as ZSP_FAIL asks")
end
math.randomseed(1)

local CELLS, ROSTER, ASK, UNASK, ANSWER, FETCH, WATCH, ACK, SYNCED = 7, 2, 32, 33, 34, 35, 3, 8, 10
local KEY = string.rep("k", 32)

type Peer = {
	client: any,
	receive: (any) -> (),
	deferred: { () -> () },
	out: { string },
	asked: { [number]: any },
	said: { [number]: string },
	entered: { [string]: boolean },
	watches: { any },
	standing: { [number]: any },
	relayed: boolean?,
	partial: boolean?,
}
local store: (Peer, string) -> { [string]: boolean }
local parse_question: (string) -> any

local clock = 1800000000
local holding, answer_watches = false, false
local held_writes: { { peer: Peer, seq: number, cells: string } } = {}
local function peer(later: boolean?, prompt: boolean?): (Peer, () -> ())
	local self: Peer = { client = nil, receive = function() end, deferred = {}, out = {}, asked = {}, said = {}, entered = {}, watches = {}, standing = {} }
	self.client = zsp.connect({
		credential = "x",
		now = function(): number
			return clock
		end,
		random = function(n: number): string
			local b = {}
			for i = 1, n do
				b[i] = string.char(math.random(0, 255))
			end
			return table.concat(b)
		end,
		defer = function(f: () -> ())
			table.insert(self.deferred, f)
		end,
		after = function(_: number, f: () -> ())
			if not prompt then
				return function() end
			end
			local live = true
			table.insert(self.deferred, function()
				if live then
					f()
				end
			end)
			return function()
				live = false
			end
		end,
		connect = function(receive: any, _closed: any)
			self.receive = receive
			return {
				send = function(data: buffer)
					local r = codec.reader(data)
					while r.pos < r.len do
						local body = codec.bytes(r)
						local kind = string.byte(body)
						if kind == CELLS then
							local f = codec.reader(string.sub(body, 2))
							local seq = codec.varint(f)
							local cells = codec.rest(f)
							if holding then
								table.insert(held_writes, { peer = self, seq = seq, cells = cells })
							else
								table.insert(self.out, cells)
								for id in store(self, cells) do
									self.entered[id] = true
								end
							end
						elseif kind == WATCH then
							local f = codec.reader(string.sub(body, 2))
							local id = codec.varint(f)
							codec.u8(f)
							local watch = { id = id, lo = codec.key(f), hi = codec.key(f) }
							self.standing[id] = watch
							if answer_watches or self.relayed or self.partial then
								table.insert(self.watches, watch)
							end
						elseif kind == 4 then
							self.standing[codec.varint(codec.reader(string.sub(body, 2)))] = nil
						elseif kind == ASK or kind == FETCH then
							local f = codec.reader(string.sub(body, 2))
							local id = codec.varint(f)
							self.asked[id] = parse_question(codec.rest(f))
							self.said[id] = nil
						elseif kind == UNASK then
							local f = codec.reader(string.sub(body, 2))
							local id = codec.varint(f)
							self.asked[id] = nil
							self.said[id] = nil
						end
					end
				end,
				close = function() end,
			}
		end,
	})
	local function greet()
		local w = codec.writer()
		codec.put_u8(w, ROSTER)
		codec.put(w, string.rep("\0", 8) .. "\1\7" .. KEY)
		local framed = codec.writer()
		codec.put_bytes(framed, codec.string(w))
		self.receive(codec.string(framed))
	end
	if not later then
		greet()
	end
	return self, greet
end

local answer: (Peer) -> boolean
local enter: (Peer) -> boolean
local synced: (Peer) -> boolean
local function drain(p: Peer)
	while #p.deferred > 0 do
		(table.remove(p.deferred, 1) :: any)()
	end
end
local function run(p: Peer)
	repeat
		while #p.deferred > 0 do
			(table.remove(p.deferred, 1) :: any)()
		end
	until not enter(p) and not answer(p) and not synced(p)
end

type Held = { rows: { [string]: { [string]: string } }, dead: { [string]: string } }
local settled_of: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any
local nodes: { [Peer]: Held } = setmetatable({}, { __mode = "k" }) :: any
local node_of: { [any]: Held } = setmetatable({}, { __mode = "k" }) :: any
store = function(p: Peer, cells: string): { [string]: boolean }
	local node = nodes[p] or { rows = {}, dead = {} }
	nodes[p] = node
	node_of[p.client] = node
	local touched: { [string]: boolean } = {}
	local r = codec.reader(cells)
	local id = ""
	while r.pos < r.len do
		local tag = codec.u8(r)
		if tag < 128 then
			id = codec.take(r, 16)
		end
		local slot = codec.u8(r)
		local stamp = codec.take(r, 16)
		local body = codec.bytes(r)
		local kind = tag % 64
		local w = codec.writer()
		codec.put_u8(w, kind)
		codec.put(w, id)
		codec.put_u8(w, slot)
		codec.put(w, stamp)
		codec.put_bytes(w, body)
		if kind == 1 then
			if not node.dead[id] or stamp > node.dead[id] then
				node.dead[id] = stamp
				node.rows[id] = { grave = codec.string(w) }
				touched[id] = true
			end
		elseif not node.dead[id] then
			node.rows[id] = node.rows[id] or {}
			node.rows[id][string.char(slot, kind) .. stamp] = codec.string(w)
			touched[id] = true
		end
	end
	return touched
end

local function rows_of(node: Held, ids: { [string]: boolean }): string
	local out = {}
	for t in ids do
		local row = node.rows[t]
		if row then
			local placed = row.grave ~= nil
			for k in row do
				placed = placed or string.byte(k, 2) == 2
			end
			if placed then
				for _, c in row do
					table.insert(out, c)
				end
			end
		end
	end
	return table.concat(out)
end

local function send_cells(p: Peer, cells: string)
	local w = codec.writer()
	codec.put_u8(w, CELLS)
	codec.put_varint(w, 0)
	codec.put(w, cells)
	local framed = codec.writer()
	codec.put_bytes(framed, codec.string(w))
	p.receive(codec.string(framed))
end

enter = function(p: Peer): boolean
	if next(p.entered) == nil then
		return false
	end
	local ids = p.entered
	p.entered = {}
	send_cells(p, rows_of(nodes[p], ids))
	return true
end

local function hear(p: Peer, cells: string)
	local touched = store(p, cells)
	local node = nodes[p]
	send_cells(p, rows_of(node, touched))
	run(p)
end

local function say_synced(p: Peer, watch: any, flags: number)
	local w = codec.writer()
	codec.put_u8(w, SYNCED)
	codec.put_varint(w, watch.id)
	codec.put_u8(w, flags)
	codec.put_key(w, watch.lo)
	codec.put_key(w, watch.hi)
	codec.put_varint(w, 0)
	codec.put_varint(w, 0)
	local framed = codec.writer()
	codec.put_bytes(framed, codec.string(w))
	p.receive(codec.string(framed))
end

local function live_rows(p: Peer): string
	local node = nodes[p] or { rows = {}, dead = {} }
	nodes[p] = node
	local ids = {}
	for id in node.rows do
		if not node.dead[id] then
			ids[id] = true
		end
	end
	return rows_of(node, ids)
end

synced = function(p: Peer): boolean
	if #p.watches == 0 then
		return false
	end
	local ws = p.watches
	p.watches = {}
	local settled = answer_watches or p.relayed == true
	if settled then
		settled_of[p.client] = true
	end
	for _, watch in ws do
		local cells = live_rows(p)
		if #cells > 0 then
			send_cells(p, cells)
		end
		say_synced(p, watch, if settled then 1 else 0)
	end
	return true
end

local function resync(p: Peer, again: boolean)
	if again then
		for _, watch in p.standing do
			say_synced(p, watch, 2)
		end
	end
	for _, watch in p.standing do
		table.insert(p.watches, watch)
	end
	run(p)
end

local function ack(p: Peer, seq: number, refused: { number })
	local w = codec.writer()
	codec.put_u8(w, ACK)
	codec.put_varint(w, seq)
	for _, r in refused do
		codec.put_varint(w, r)
	end
	local framed = codec.writer()
	codec.put_bytes(framed, codec.string(w))
	p.receive(codec.string(framed))
	run(p)
end

parse_question = function(body: string): any
	local r = codec.reader(body)
	local function column(): any
		local kind = codec.u8(r)
		if kind == 7 or kind == 8 then
			return { kind = kind }
		elseif kind == 9 then
			return { kind = kind, list = codec.take(r, 16) }
		elseif kind == 10 then
			return { kind = kind, slot = codec.u8(r) }
		end
		return { kind = kind, slot = codec.u8(r), path = codec.bytes(r) }
	end
	local function condition(): any
		local op = codec.u8(r)
		if op == 0 then
			return { op = 0 }
		elseif op == 1 or op == 2 then
			local of = {}
			for i = 1, codec.varint(r) do
				of[i] = condition()
			end
			return { op = op, of = of }
		elseif op == 3 then
			return { op = 3, of = condition() }
		elseif op == 4 then
			local c = column()
			local flags = codec.u8(r)
			local lo = if bit32.btest(flags, 1) then codec.bytes(r) else nil
			local hi = if bit32.btest(flags, 2) then codec.bytes(r) else nil
			return { op = 4, column = c, flags = flags, lo = lo, hi = hi }
		elseif op == 5 then
			local c = column()
			local set = {}
			for i = 1, codec.varint(r) do
				set[i] = codec.bytes(r)
			end
			return { op = 5, column = c, set = set }
		elseif op == 6 or op == 7 then
			return { op = op, column = column(), bytes = codec.bytes(r) }
		elseif op == 8 then
			return { op = 8, column = column() }
		elseif op == 9 then
			return { op = 9, list = codec.take(r, 16) }
		elseif op == 11 then
			local ids = {}
			for _ = 1, codec.varint(r) do
				ids[codec.take(r, 16)] = true
			end
			return { op = 11, ids = ids }
		end
		error(`the harness's node does not know condition {op}`)
	end
	local q: any = { scope = codec.varint(r) }
	q.where = condition()
	q.order = {}
	for i = 1, codec.varint(r) do
		local how = codec.u8(r)
		local desc = codec.u8(r) == 1
		q.order[i] = { how = how, desc = desc, column = if how == 0 then column() else nil }
	end
	q.from_end = codec.u8(r) == 1
	q.offset = codec.varint(r)
	q.limit = math.min(codec.varint(r), 1000)
	assert(codec.varint(r) == 0, "the harness's node gives no totals")
	return q
end

local function cells_of(row: { [string]: string }): { { kind: number, slot: number, stamp: string, body: string } }
	local out = {}
	for _, c in row do
		local r = codec.reader(c)
		local kind = codec.u8(r)
		codec.take(r, 16)
		local slot = codec.u8(r)
		local stamp = codec.take(r, 16)
		table.insert(out, { kind = kind, slot = slot, stamp = stamp, body = codec.bytes(r) })
	end
	return out
end

local function fold(s: string): string
	return string.lower(s)
end

local function value_of(cells: any, id: string, c: any): any
	if c.kind == 7 or c.kind == 8 then
		return nil
	end
	local best = nil
	for _, cell in cells do
		if cell.kind == 3 and cell.slot == c.slot and (not best or cell.stamp > best.stamp) then
			best = cell
		end
	end
	if not best or best.body == "" then
		return nil
	end
	local body = best.body
	if c.kind == 1 then
		return body
	elseif c.kind == 2 then
		return fold(body)
	elseif c.kind == 3 then
		return if #body == 8 then string.unpack(">d", body) else nil
	elseif c.kind == 4 then
		return if #body == 1 then string.byte(body) else nil
	elseif c.kind == 5 then
		return if #body >= 16 then string.sub(body, 1, 16) else nil
	end
	return nil
end

local function bound(c: any, b: string): any
	if c.kind == 2 then
		return fold(b)
	elseif c.kind == 3 then
		return (string.unpack(">d", b))
	elseif c.kind == 4 then
		return string.byte(b)
	end
	return b
end

local function holds(q: any, cond: any, id: string, cells: any): boolean
	local op = cond.op
	if op == 0 then
		return true
	elseif op == 1 then
		for _, x in cond.of do
			if not holds(q, x, id, cells) then
				return false
			end
		end
		return true
	elseif op == 2 then
		for _, x in cond.of do
			if holds(q, x, id, cells) then
				return true
			end
		end
		return false
	elseif op == 3 then
		return not holds(q, cond.of, id, cells)
	elseif op == 4 then
		local v = value_of(cells, id, cond.column)
		if v == nil then
			return false
		end
		if cond.lo then
			local lo = bound(cond.column, cond.lo)
			if v < lo or (v == lo and not bit32.btest(cond.flags, 4)) then
				return false
			end
		end
		if cond.hi then
			local hi = bound(cond.column, cond.hi)
			if v > hi or (v == hi and not bit32.btest(cond.flags, 8)) then
				return false
			end
		end
		return true
	elseif op == 5 then
		local v = value_of(cells, id, cond.column)
		for _, b in cond.set do
			if v ~= nil and v == bound(cond.column, b) then
				return true
			end
		end
		return false
	elseif op == 6 or op == 7 then
		local v = value_of(cells, id, cond.column)
		local b = if cond.column.kind == 2 then fold(cond.bytes) else cond.bytes
		if type(v) ~= "string" then
			return false
		end
		return if op == 6 then string.sub(v, 1, #b) == b else string.find(v, b, 1, true) ~= nil
	elseif op == 8 then
		return value_of(cells, id, cond.column) ~= nil
	elseif op == 9 then
		for _, cell in cells do
			if cell.kind == 2 and string.sub(cell.body, 1, 16) == cond.list then
				return true
			end
		end
		return false
	elseif op == 11 then
		return cond.ids[id] == true
	end
	return false
end

local function evaluate(node: Held, q: any): ({ string }, number)
	local found: { { id: string, cells: any } } = {}
	for rid, row in node.rows do
		if not row.grave then
			local cells = cells_of(row)
			local placed = false
			for _, c in cells do
				placed = placed or c.kind == 2
			end
			if placed and holds(q, q.where, rid, cells) then
				table.insert(found, { id = rid, cells = cells })
			end
		end
	end
	table.sort(found, function(x: any, y: any): boolean
		for _, o in q.order do
			local a, b
			if o.how == 0 then
				a, b = value_of(x.cells, x.id, o.column), value_of(y.cells, y.id, o.column)
			elseif o.how == 2 then
				a, b = x.id, y.id
			else
				a, b = nil, nil
			end
			if a ~= b then
				if a == nil then
					return false
				elseif b == nil then
					return true
				end
				if o.desc then
					return a > b
				end
				return a < b
			end
		end
		return x.id < y.id
	end)
	local ids = {}
	for k = q.offset + 1, math.min(#found, q.offset + q.limit) do
		local at = if q.from_end then #found - k + 1 else k
		table.insert(ids, found[at].id)
	end
	return ids, #found
end

answer = function(p: Peer): boolean
	local node = nodes[p] or { rows = {}, dead = {} }
	nodes[p] = node
	local said = false
	for id, q in p.asked do
		local ids, total = evaluate(node, q)
		local first = q.offset
		local set = {}
		for _, rid in ids do
			set[rid] = true
		end
		local rows = rows_of(node, set)
		local w = codec.writer()
		codec.put_varint(w, total)
		codec.put_varint(w, first)
		codec.put_varint(w, #ids)
		for _, rid in ids do
			codec.put(w, rid)
		end
		codec.put_varint(w, 0)
		local said_now = codec.string(w) .. rows
		if p.said[id] ~= said_now then
			p.said[id] = said_now
			said = true
			send_cells(p, rows)
			local a = codec.writer()
			codec.put_u8(a, ANSWER)
			codec.put_varint(a, id)
			codec.put_u8(a, 1)
			codec.put(a, string.sub(said_now, 1, #said_now - #rows))
			local framed = codec.writer()
			codec.put_bytes(framed, codec.string(a))
			p.receive(codec.string(framed))
		end
	end
	return said
end

local ZERO = string.rep("\0", 16)

local document = "board"
local function derive(...: string): string
	return string.pack(">I4I4", 1, 0) .. string.sub(sha256(KEY .. "zsp-mirror\0" .. document .. "\0" .. table.concat({ ... }, "\0")), 1, 8)
end

local function latest(row: any, slot: number): any
	local best = nil
	for _, c in held_cells(row, slot) do
		if c.kind == 3 and (not best or c.stamp > best.stamp) then
			best = c
		end
	end
	return best
end

local function wheres(client: any): { [string]: any }
	local out = {}
	for id, row in client.rows do
		if not row.dead then
			local c = latest(row, 255)
			if c then
				local ok, w = pcall(function()
					local r = codec.reader(c.body)
					local w: any = { owner = codec.take(r, 16), field = codec.bytes(r), kind = codec.u8(r), stamp = c.stamp }
					local rest = codec.rest(r)
					if w.kind == 1 then
						w.marker = rest
					elseif w.kind == 2 then
						w.present, w.key = string.byte(rest) ~= 0, string.sub(rest, 2)
					elseif w.kind == 3 then
						w.parent, w.marker, w.from, w.back, w.size = string.sub(rest, 1, 16), string.sub(rest, 17, 28), string.sub(rest, 29, 44), string.sub(rest, 45, 56), #rest
					end
					return w
				end)
				if ok then
					out[id] = w
				end
			end
		end
	end
	return out
end

local function heard_of(client: any, id: string): boolean
	local held = node_of[client]
	local row = if held then held.rows[id] else nil
	if not row then
		return false
	elseif held.dead[id] then
		return true
	end
	for k in row do
		if string.byte(k, 2) == 2 then
			return true
		end
	end
	return false
end

local function grounded(client: any, ws: { [string]: any }, id: string): boolean
	local seen = { [id] = true }
	local at = id
	local tree = ws[id]
	while true do
		local w = ws[at]
		if not w or w.kind ~= 3 or w.size ~= 56 or w.owner ~= tree.owner or w.field ~= tree.field then
			return true
		end
		local p = w.parent
		if p == ZERO or seen[p] then
			return true
		end
		seen[p] = true
		if not ws[p] then
			return client.rows[p] ~= nil or heard_of(client, p) or settled_of[client] == true
		end
		at = p
	end
end

local resolved_of: { [any]: { [string]: string } } = setmetatable({}, { __mode = "k" }) :: any
local function model(client: any, schema: any, complete: boolean?): any
	complete = complete or settled_of[client]
	local ws = wheres(client)
	local function row(id: string): any
		local r = client.rows[id]
		return if r and not r.dead then r else nil
	end
	local function value(c: any, r: any): any
		if c.text then
			local t = if r.texts then r.texts[c.slot] else nil
			if not t then
				t = text.new()
				local cells = {}
				for _, cell in held_cells(r, c.slot) do
					table.insert(cells, cell)
				end
				table.sort(cells, function(a, b)
					return a.stamp < b.stamp
				end)
				for _, cell in cells do
					text.apply(t, cell.kind, cell.stamp, cell.body)
				end
			end
			return text.read(t)
		end
		local cell = latest(r, c.slot)
		if not cell or cell.body == "" then
			return nil
		end
		local ok, v = pcall(c.decode, cell.body)
		return if ok then v else nil
	end
	local function seq(id: string, slot: number): text.Text?
		local r = row(id)
		return if r then client:held_text(id, slot) else nil
	end
	local map: (s: any, id: string) -> any
	local standing = { [derive("")] = true }
	local function box(b: any, owner: string, field: string): any
		if b.kind == "map" then
			standing[derive(owner, field)] = true
			return map(b, derive(owner, field))
		end
		if not row(owner) and not standing[owner] then
			return if b.kind == "record" then {} else {}
		end
		if b.kind == "list" and not b.of.kind then
			local t = seq(owner, b.slot)
			local out = {}
			if t then
				local bytes = text.read(t)
				local at = 1
				while at <= #bytes do
					local r = codec.reader(string.sub(bytes, at))
					local ok, n = pcall(codec.varint, r)
					if not ok or at + r.pos + n - 1 > #bytes then
						break
					end
					local fine, v = pcall(b.of.decode, string.sub(bytes, at + r.pos, at + r.pos + n - 1))
					if fine and v ~= nil then
						table.insert(out, v)
					end
					at += r.pos + n
				end
			end
			return out
		elseif b.kind == "list" then
			local t = seq(owner, b.slot)
			local order = if t then text.order(t) else {}
			local items = {}
			for id, w in ws do
				if w.owner == owner and w.field == field and w.kind == 1 and order[w.marker] then
					table.insert(items, { id = id, at = order[w.marker] })
				end
			end
			table.sort(items, function(x, y)
				return x.at < y.at or (x.at == y.at and x.id < y.id)
			end)
			local out = {}
			for i, it in items do
				out[i] = map(b.of, it.id)
			end
			return out
		elseif b.kind == "record" then
			local out = {}
			for id, w in ws do
				if w.owner == owner and w.field == field and w.kind == 2 and w.present and id == derive(owner, field, w.key) then
					if b.of.kind then
						out[w.key] = map(b.of, id)
					else
						local v = value(b.of, row(id))
						if v ~= nil then
							out[w.key] = v
						end
					end
				end
			end
			return out
		else
			local nodes, parent, marker = {}, {}, {}
			for id, w in ws do
				if w.owner == owner and w.field == field and w.kind == 3 and w.size == 56 then
					nodes[id] = w
					parent[id] = w.parent
					marker[id] = w.marker
				end
			end
			local undone = {}
			local function gone(id: string): boolean
				if id == ZERO or nodes[id] ~= nil then
					return false
				end
				local r = client.rows[id]
				if r and (r.dead == true or latest(r, 255) ~= nil) then
					return true
				end
				return complete == true or heard_of(client, id)
			end
			local function undo(id: string)
				local w = nodes[id]
				if undone[id] or gone(w.from) then
					parent[id], marker[id] = ZERO, ""
				else
					parent[id], marker[id] = w.from, if w.back == string.rep("\0", 12) then "" else w.back
				end
				undone[id] = true
			end
			for id in nodes do
				if gone(parent[id]) then
					undo(id)
				end
			end
			local function loop(): { string }?
				local ids = {}
				for id in nodes do
					table.insert(ids, id)
				end
				table.sort(ids)
				for _, start in ids do
					local seen, path = {}, {}
					local at = start
					while at ~= ZERO and nodes[at] and not seen[at] do
						seen[at] = #path + 1
						table.insert(path, at)
						at = parent[at]
					end
					if at ~= ZERO and nodes[at] and seen[at] then
						return { table.unpack(path, seen[at]) }
					end
				end
				return nil
			end
			while true do
				local l = loop()
				if not l then
					break
				end
				local last = l[1]
				for _, id in l do
					if nodes[id].stamp > nodes[last].stamp then
						last = id
					end
				end
				undo(last)
			end
			resolved_of[client] = table.clone(parent)
			local function reaches(id: string): boolean
				local n = 0
				while id ~= ZERO do
					if not nodes[id] or n > 10000 then
						return false
					end
					id = parent[id]
					n += 1
				end
				return true
			end
			local function level(under: string): any
				local t = seq(if under == ZERO then owner else under, b.slot)
				local order = if t then text.order(t) else {}
				local items = {}
				for id in nodes do
					local at = order[marker[id]] or (if marker[id] == "" then math.huge else nil)
					if parent[id] == under and reaches(id) and at then
						table.insert(items, { id = id, at = at })
					end
				end
				table.sort(items, function(x, y)
					return x.at < y.at or (x.at == y.at and x.id < y.id)
				end)
				local out = {}
				for i, it in items do
					local node = table.clone(map(b.of, it.id))
					node.children = level(it.id)
					out[i] = node
				end
				return out
			end
			return level(ZERO)
		end
	end
	map = function(s: any, id: string): any
		local r = row(id)
		local out: any = { id = id }
		for name, c in s.columns do
			if r then
				out[name] = value(c, r)
			end
		end
		for name, b in s.boxes do
			out[name] = box(b, id, name)
		end
		return out
	end
	return map(schema, derive(""))
end

local function equal(a: any, b: any, ids: boolean?): boolean
	if a == "" then
		a = nil
	end
	if b == "" then
		b = nil
	end
	if type(a) ~= "table" or type(b) ~= "table" then
		return a == b or (a ~= a and b ~= b)
	end
	for k, v in a do
		if (ids ~= false or k ~= "id") and not equal(v, b[k], ids) then
			return false
		end
	end
	for k, v in b do
		if (ids ~= false or k ~= "id") and not equal(a[k], v, ids) then
			return false
		end
	end
	return true
end

local function where_differ(a: any, b: any, path: string): string?
	if equal(a, b) then
		return nil
	end
	if type(a) ~= "table" or type(b) ~= "table" then
		return `{path}: {tostring(a)} / {tostring(b)}`
	end
	for k, v in a do
		local d = where_differ(v, b[k], `{path}.{tostring(k)}`)
		if d then
			return d
		end
	end
	for k, v in b do
		local d = where_differ(a[k], v, `{path}.{tostring(k)}`)
		if d then
			return d
		end
	end
	return path
end

local function show(v: any): string
	if type(v) ~= "table" then
		return tostring(v)
	end
	local parts = {}
	for k, x in v do
		if k ~= "id" then
			table.insert(parts, `{tostring(k)}={show(x)}`)
		end
	end
	table.sort(parts)
	return "{" .. table.concat(parts, ", ") .. "}"
end

local function plain(v: any): any
	if type(v) ~= "table" then
		return v
	end
	local out = {}
	for k, x in v do
		out[k] = plain(x)
	end
	return out
end

local Step = m.map({ name = zsp.string(16) })
local Task = m.map({ title = zsp.string(16), done = zsp.boolean(17), notes = zsp.text(18), tags = m.list(19, zsp.string(16)), steps = m.list(20, Step), plan = m.map({ due = zsp.number(16) }) })
local Person = m.map({ role = zsp.string(16), bio = zsp.text(17), pets = m.list(18, m.map({ name = zsp.string(16) })) })
local Board = m.map({
	title = zsp.string(16),
	count = zsp.number(17),
	meta = m.map({ owner = zsp.string(16), size = zsp.number(17), more = m.map({ deep = zsp.boolean(16) }) }),
	tasks = m.list(18, Task),
	scores = m.record(zsp.number(16)),
	people = m.record(Person),
	outline = m.tree(19, m.map({ name = zsp.string(16), body = zsp.text(17), marks = m.list(18, zsp.number(16)), look = m.map({ color = zsp.string(16) }) })),
	numbers = m.list(20, zsp.number(16)),
})

local words = { "alpha", "beta", "gamma", "delta", "eps", "zeta" }
local function word(): string
	return words[math.random(#words)]
end

local function mutate(d: any)
	for _ = 1, math.random(1, 5) do
		local r = math.random(16)
		if r == 1 then
			table.insert(d.tasks, math.random(1, #d.tasks + 1), { title = word(), done = math.random(2) == 1, tags = { word() }, steps = { { name = word() } }, plan = { due = math.random(9) } })
		elseif r == 2 and #d.tasks > 0 then
			table.remove(d.tasks, math.random(#d.tasks))
		elseif r == 3 and #d.tasks > 1 then
			local t = table.remove(d.tasks, math.random(#d.tasks))
			table.insert(d.tasks, math.random(1, #d.tasks + 1), t)
		elseif r == 4 and #d.tasks > 0 then
			local t = d.tasks[math.random(#d.tasks)]
			t.title = word()
			local n = t.notes or ""
			local at = math.random(0, #n)
			t.notes = string.sub(n, 1, at) .. word() .. string.sub(n, at + 1 + math.random(0, 2))
			table.insert(t.tags, math.random(1, #t.tags + 1), word())
			if #t.tags > 2 and math.random(2) == 1 then
				table.remove(t.tags, 1)
			end
			t.plan.due = if math.random(4) == 1 then nil else math.random(9)
			if math.random(2) == 1 then
				table.insert(t.steps, math.random(1, #t.steps + 1), { name = word() })
			elseif #t.steps > 0 then
				local x = table.remove(t.steps, math.random(#t.steps))
				if math.random(2) == 1 then
					x.name = word()
					table.insert(t.steps, math.random(1, #t.steps + 1), x)
				end
			end
		elseif r == 5 then
			d.scores[word()] = if math.random(3) == 1 then nil else math.random(100)
		elseif r == 6 then
			local k = word()
			if math.random(3) == 1 then
				d.people[k] = nil
			elseif d.people[k] then
				d.people[k].role = word()
				table.insert(d.people[k].pets, { name = word() })
				d.people[k].bio = (d.people[k].bio or "") .. word()
			else
				d.people[k] = { role = word(), bio = word(), pets = { { name = word() } } }
			end
		elseif r <= 9 then
			local all = {}
			local function collect(level: any)
				for _, n in level do
					table.insert(all, n)
					collect(n.children or {})
				end
			end
			collect(d.outline)
			local function take(level: any, target: any): any
				for i, n in level do
					if n == target then
						return table.remove(level, i)
					end
					local found = take(n.children or {}, target)
					if found then
						return found
					end
				end
				return nil
			end
			if #all > 0 and r == 7 then
				local node = take(d.outline, all[math.random(#all)])
				local rest = {}
				collect = function(level: any)
					for _, n in level do
						table.insert(rest, n)
						collect(n.children or {})
					end
				end
				collect(d.outline)
				if #rest > 0 and math.random(3) > 1 then
					local into = rest[math.random(#rest)]
					into.children = into.children or {}
					table.insert(into.children, math.random(1, #into.children + 1), node)
				else
					table.insert(d.outline, math.random(1, #d.outline + 1), node)
				end
			elseif #all > 0 and r == 8 and math.random(3) > 1 then
				local node = all[math.random(#all)]
				for _, kid in table.clone(node.children or {}) do
					take(d.outline, kid)
					local rest = {}
					collect = function(level: any)
						for _, x in level do
							if x ~= node then
								table.insert(rest, x)
							end
							collect(x.children or {})
						end
					end
					collect(d.outline)
					if #rest > 0 and math.random(2) == 1 then
						local into = rest[math.random(#rest)]
						into.children = into.children or {}
						table.insert(into.children, math.random(1, #into.children + 1), kid)
					else
						table.insert(d.outline, math.random(1, #d.outline + 1), kid)
					end
				end
				take(d.outline, node)
			elseif #all > 0 and r == 8 then
				take(d.outline, all[math.random(#all)])
			elseif #all > 0 and math.random(2) == 1 then
				local n = all[math.random(#all)]
				n.name = word()
				n.body = (n.body or "") .. word()
				table.insert(n.marks, math.random(100))
				n.look.color = if math.random(4) == 1 then nil else word()
			else
				local into = if #all > 0 and math.random(2) == 1 then all[math.random(#all)].children else d.outline
				table.insert(into, math.random(1, #into + 1), { name = word(), children = {}, marks = { 1, 2 }, look = { color = word() } })
			end
		elseif r == 10 then
			d.count = if math.random(4) == 1 then nil else math.random(1000)
			d.title = word()
		elseif r == 11 then
			d.meta.owner = word()
			d.meta.more.deep = math.random(2) == 1
		elseif r == 12 then
			table.insert(d.numbers, math.random(1, #d.numbers + 1), math.random(50))
		elseif r == 13 and #d.numbers > 0 then
			table.remove(d.numbers, math.random(#d.numbers))
		elseif r == 14 and #d.numbers > 1 then
			d.numbers[math.random(#d.numbers)] = math.random(50)
		elseif r == 15 and #d.tasks > 0 then
			d.tasks[math.random(#d.tasks)].tags = {}
		elseif r == 16 then
			local keep = {}
			for _, t in d.tasks do
				if math.random(2) == 1 then
					table.insert(keep, t)
				end
			end
			table.insert(keep, { title = word(), tags = {}, steps = {}, plan = {} })
			d.tasks = keep
		end
	end
end

local hostile_clock = 0
local function hostile(client: any): string
	local fields = { "tasks", "scores", "people", "outline", "numbers", "meta", "pets", "marks", "tags", "x" }
	local ids, markers = {}, {}
	for id, row in client.rows do
		if not row.dead then
			table.insert(ids, id)
			local c = latest(row, 255)
			if c and #c.body >= 28 then
				table.insert(markers, string.sub(c.body, -12))
			end
		end
	end
	local function any_id(): string
		if math.random(3) == 1 then
			return derive("")
		end
		if #ids > 0 and math.random(4) > 1 then
			return ids[math.random(#ids)]
		end
		return string.pack(">I4I4", 1, math.random(0, 3)) .. string.rep(string.char(math.random(0, 255)), 8)
	end
	local function any_marker(): string
		if #markers > 0 and math.random(3) > 1 then
			return markers[math.random(#markers)]
		end
		return string.rep(string.char(math.random(0, 255)), 12)
	end
	hostile_clock += 1
	local w = codec.writer()
	local made: { [string]: string } = {}
	local function put(kind: number, row: string, slot: number, stamp: string, body: string)
		local identity = row .. string.char(slot, kind) .. stamp
		if made[identity] ~= nil and made[identity] ~= body then
			return
		end
		made[identity] = body
		codec.put_u8(w, kind)
		codec.put(w, row)
		codec.put_u8(w, slot)
		codec.put(w, stamp)
		codec.put_bytes(w, body)
	end
	for _ = 1, math.random(1, 4) do
		local stamp = string.pack(">I4I2I2", math.floor(clock * 1000) // 65536, math.floor(clock * 1000) % 65536, hostile_clock % 65536) .. string.rep(string.char(math.random(0, 255)), 8)
		local r = math.random(5)
		local row, slot, kind, body
		if r <= 2 then
			row = string.pack(">I4I4", 1, math.floor(clock)) .. string.rep(string.char(math.random(0, 255)), 8)
			put(2, row, 1, stamp, client:_tag(1, "mirror/" .. document) .. string.rep("\0", 8))
			slot, kind = 255, 3
			local where = codec.writer()
			codec.put(where, any_id())
			codec.put_bytes(where, if math.random(2) == 1 then ({ "scores", "people", "tasks", "outline" })[math.random(4)] else fields[math.random(#fields)])
			local k = math.random(0, 4)
			codec.put_u8(where, k)
			if k == 1 then
				codec.put(where, any_marker())
			elseif k == 2 then
				codec.put(where, string.char(math.random(0, 1)) .. words[math.random(#words)])
			elseif k == 3 then
				codec.put(where, any_id() .. any_marker() .. any_id() .. any_marker())
			else
				codec.put(where, string.rep("?", math.random(0, 3)))
			end
			body = codec.string(where)
		elseif r == 3 then
			row, slot, kind = any_id(), if math.random(3) > 1 then math.random(16, 20) else math.random(16, 255), 3
			body = string.rep(string.char(math.random(0, 255)), math.random(0, 9))
		else
			row, slot, kind = any_id(), ({ 18, 19, 20 })[math.random(3)], 4
			local p = codec.writer()
			codec.put(p, string.rep(string.char(math.random(1, 255)), 8))
			codec.put_u8(p, 1)
			for _ = 1, 2 do
				if math.random(3) == 1 then
					codec.put_u8(p, 0)
				else
					codec.put_u8(p, 2)
					local m = any_marker()
					codec.put(p, string.sub(m, 1, 8))
					codec.put_varint(p, (string.unpack(">I4", m, 9) :: any) % 4)
				end
			end
			codec.put_bytes(p, string.rep("\0", math.random(1, 3)))
			body = codec.string(p)
		end
		put(kind, row, slot, stamp, body)
	end
	return codec.string(w)
end

do
	math.randomseed(0)
	local function unread(p: Peer, cells: string)
		send_cells(p, rows_of(nodes[p], store(p, cells)))
	end
	local function pass(from: Peer, to: Peer, since: number, read: boolean)
		for k = since + 1, #from.out do
			if read then
				hear(to, from.out[k])
			else
				unread(to, from.out[k])
			end
		end
	end
	local a, b = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, db = m.open(a.client, doc), m.open(b.client, doc)
	run(a)
	run(b)
	da.set({ title = "board", tasks = { { title = "first", tags = {}, steps = { { name = "one" } }, plan = {} } } })
	run(a)
	pass(a, b, 0, true)
	assert(db.state().tasks[1].title == "first" and #db.state().tasks[1].steps == 1)

	local since = #a.out
	da.update(function(d)
		d.tasks[1].title = "second"
	end)
	run(a)
	pass(a, b, since, false)
	local mine = #b.out
	db.update(function(d)
		d.title = "renamed"
	end)
	run(b)
	pass(b, a, mine, true)
	assert(db.state().tasks[1].title == "second", `b wrote back what it had not read: {db.state().tasks[1].title}`)
	assert(da.state().tasks[1].title == "second" and da.state().title == "renamed", "and a has both")

	local task = da.state().tasks[1].id
	since = #a.out
	a.client:write(1, function(change)
		change.place(task, "elsewhere", 0)
	end)
	run(a)
	pass(a, b, since, true)
	assert(#db.state().tasks == 0, "away")
	since = #a.out
	a.client:write(1, function(change)
		change.place(task, "mirror/" .. document, 0)
	end)
	run(a)
	pass(a, b, since, true)
	assert(#db.state().tasks == 1, "and back")
	mine = #b.out
	db.update(function(d)
		d.title = "again"
	end)
	run(b)
	pass(b, a, mine, true)
	assert(#db.state().tasks[1].steps == 1, "b let go of what is in a row that came back")
	assert(#da.state().tasks[1].steps == 1, "and so a has lost it")

	since = #a.out
	da.update(function(d)
		d.tasks[1].notes = "draft"
	end)
	run(a)
	pass(a, b, since, true)
	assert(db.state().tasks[1].notes == "draft")
	mine = #b.out
	db.update(function(d)
		d.tasks[1].notes = "draft, and more"
	end)
	run(b)
	since = #a.out
	local t = da.state().tasks[1]
	da.set({ title = da.state().title, tasks = { { id = t.id, title = t.title, tags = {}, steps = t.steps, plan = {} } } })
	run(a)
	pass(b, a, mine, true)
	pass(a, b, since, true)
	assert(da.state().tasks[1].notes == ", and more", `a has {da.state().tasks[1].notes}`)
	assert(db.state().tasks[1].notes == ", and more", `b has {db.state().tasks[1].notes}`)

	da.update(function(d)
		d.count = 0 / 0
	end)
	run(a)
	since = #a.out
	da.set(table.clone(da.state()))
	run(a)
	assert(#a.out == since, "NaN as it was is written again")
	da.stop()
	db.stop()
end

do
	local w, _ = peer()
	local dw = m.open(w.client, { scope = 1, name = document, schema = Board })
	run(w)
	dw.set({ tasks = { { title = "a", tags = {}, steps = {}, plan = {} }, { title = "b", tags = {}, steps = {}, plan = {} }, { title = "c", tags = {}, steps = {}, plan = {} } } })
	run(w)
	local r, greet = peer(true)
	local got: any = nil
	local asked = m.ask(r.client, { scope = 1, name = document, schema = Board }, { "tasks" }, { order = { "title" }, limit = 1 }, function(a)
		got = a
	end)
	asked.move(1, 1)
	greet()
	for _, c in w.out do
		hear(r, c)
	end
	run(r)
	assert(got.status == "ready" and got.first == 1 and #got.rows == 1 and got.rows[1].title == "b", `the second: {got.rows[1] and got.rows[1].title}`)
	asked.stop()
	dw.stop()
end

do
	local t = text.new()
	local function fresh(): string
		return "\1\2\3\4\5\6\7\8"
	end
	assert(text.after(t, "", "", fresh) == "", "nothing is named")
	assert(text.close(t, string.rep("\1", 16)) == nil, "and nothing is written")
end

do
	math.randomseed(1)
	answer_watches = true
	local a, b = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, db = m.open(a.client, doc), m.open(b.client, doc)
	run(a)
	run(b)
	local meta = derive(derive(""), "meta")
	local function graves(cells: string): { [string]: boolean }
		local out = {}
		local r = codec.reader(cells)
		local id = ""
		while r.pos < r.len do
			local tag = codec.u8(r)
			if tag < 128 then
				id = codec.take(r, 16)
			end
			codec.u8(r)
			codec.take(r, 16)
			codec.bytes(r)
			if tag % 64 == 1 then
				out[id] = true
			end
		end
		return out
	end
	holding = true
	da.update(function(d)
		d.title = "a"
	end)
	run(a)
	da.update(function(d)
		d.meta.owner = "ann"
	end)
	run(a)
	da.update(function(d)
		table.insert(d.numbers, 7)
	end)
	run(a)
	holding = false
	local w1, w2, w3 = held_writes[1], held_writes[2], held_writes[3]
	held_writes = {}
	assert(w1 and w2 and w3, "three writes")
	table.insert(a.out, w2.cells)
	for id in store(a, w2.cells) do
		a.entered[id] = true
	end
	ack(a, w3.seq, { w1.seq, w3.seq })
	local since = #a.out
	da.update(function(d)
		d.title = "again"
	end)
	run(a)
	for k = since + 1, #a.out do
		assert(not graves(a.out[k])[meta], "a's next write deleted meta's row, for ever")
	end
	for _, cells in a.out do
		hear(b, cells)
	end
	db.update(function(d)
		d.meta.owner = "bob"
	end)
	run(b)
	for _, cells in b.out do
		hear(a, cells)
	end
	assert(db.state().meta.owner == "bob", `b shows {db.state().meta.owner}`)
	assert(da.state().meta.owner == "bob", `a never shows what b set in meta: {da.state().meta.owner}`)
	da.stop()
	db.stop()
	answer_watches = false
end

do
	math.randomseed(2)
	local a, b = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, db = m.open(a.client, doc), m.open(b.client, doc)
	run(a)
	run(b)
	da.update(function(d)
		for k = 1, 500 do
			d.scores[`k{k}`] = k
			d.people[`p{k}`] = { role = "r", pets = {} }
		end
	end)
	run(a)
	for _, cells in a.out do
		hear(b, cells)
	end
	local since = #a.out
	da.update(function(d)
		for k = 1, 500 do
			d.scores[`k{k}`] = nil
			d.people[`p{k}`] = nil
		end
	end)
	run(a)
	assert(da._sizes().stuffed == 0, `the next write goes over {da._sizes().stuffed} keys let go of with nothing in them`)
	local mine = #b.out
	db.update(function(d)
		table.insert(d.people.p7.pets, { name = "rex" })
	end)
	run(b)
	for k = mine + 1, #b.out do
		hear(a, b.out[k])
	end
	assert(da._sizes().stuffed == 1, `{da._sizes().stuffed} keys let go of with something in them, not 1`)
	da.update(function(d)
		d.title = "t"
	end)
	run(a)
	assert(da._sizes().stuffed == 0, "what was put in a key let go of was not emptied")
	for k = since + 1, #a.out do
		hear(b, a.out[k])
	end
	assert(db.state().people.p7 == nil and da.state().people.p7 == nil, "a key let go of is shown")
	da.stop()
	db.stop()
end

do
	math.randomseed(3)
	local a, b = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, db = m.open(a.client, doc), m.open(b.client, doc)
	run(a)
	run(b)
	local root = derive("")
	local function markers(): number
		return #text.read(a.client:held_text(root, 18))
	end
	da.update(function(d)
		for _, n in { "x", "y", "z" } do
			table.insert(d.tasks, { title = n, tags = {}, steps = {}, plan = {} })
		end
	end)
	run(a)
	for _, cells in a.out do
		hear(b, cells)
	end
	local sa, sb = #a.out, #b.out
	da.update(function(d)
		table.insert(d.tasks, table.remove(d.tasks, 1))
	end)
	run(a)
	clock += 1
	db.update(function(d)
		table.insert(d.tasks, 2, table.remove(d.tasks, 1))
	end)
	run(b)
	for k = sa + 1, #a.out do
		hear(b, a.out[k])
	end
	for k = sb + 1, #b.out do
		hear(a, b.out[k])
	end
	assert(da._sizes().garbage > 0, "no marker is no one's: the test does not test")
	local threw = not pcall(function()
		da.update(function(d)
			table.insert(d.tasks, { title = "w", tags = {}, steps = {}, plan = {} })
			d.scores[1 :: any] = 5
		end)
	end)
	run(a)
	assert(threw, "the write did not throw: the test does not test")
	assert(da._sizes().garbage > 0, "a write undone forgot the markers no one has")
	da.update(function(d)
		table.insert(d.tasks, { title = "v", tags = {}, steps = {}, plan = {} })
	end)
	run(a)
	assert(markers() == #da.state().tasks, `{markers()} markers for {#da.state().tasks} items`)
	da.stop()
	db.stop()
end

do
	local a = peer()
	local calls = 0
	local da = m.open(a.client, { scope = 1, name = document, schema = Board }, function()
		calls += 1
		if calls > 1 then
			error("the observer throws")
		end
	end)
	run(a)
	local ok = pcall(function()
		da.set({ title = "t" })
	end)
	assert(ok, "set threw what its observer threw")
	assert(#a.client.pending == 1, "nothing was written")
	local thrown = false
	while #a.deferred > 0 do
		local f = table.remove(a.deferred, 1) :: any
		local fine, why = pcall(f)
		thrown = thrown or (not fine and string.find(tostring(why), "the observer throws", 1, true) ~= nil)
	end
	assert(thrown, "what the observer threw was never thrown")
	da.stop()
end

do
	local a, b = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, db = m.open(a.client, doc), m.open(b.client, doc)
	run(a)
	run(b)
	local function node(name: string): any
		return { name = name, children = {}, marks = {}, look = {} }
	end
	da.update(function(d)
		table.insert(d.outline, node("n"))
		table.insert(d.outline, node("m"))
		table.insert(d.outline[1].children, node("x"))
	end)
	run(a)
	for _, cells in a.out do
		hear(b, cells)
	end
	local sa, sb = #a.out, #b.out
	clock += 1
	da.update(function(d)
		local mm = table.remove(d.outline, 2)
		table.insert(d.outline[1].children[1].children, mm)
	end)
	run(a)
	clock += 1
	db.update(function(d)
		local x = table.remove(d.outline[1].children, 1)
		table.insert(d.outline[2].children, x)
	end)
	run(b)
	local moved = #b.out
	clock += 1
	db.update(function(d)
		local n = table.remove(d.outline, 1)
		table.insert(d.outline[1].children, n)
	end)
	run(b)
	for k = sb + 1, moved do
		hear(a, b.out[k])
	end
	clock += 1
	local before = #a.out
	da.update(function(d)
		local n = d.outline[1]
		assert(n.name == "n" and n.children[1].name == "x" and n.children[1].children[1].name == "m", `a sees {show(plain(d.outline))}`)
		n.children[1].children[1].name = "m2"
	end)
	run(a)
	assert(#a.out > before, "nothing was written")
	for k = sa + 1, #a.out do
		hear(b, a.out[k])
	end
	for k = moved + 1, #b.out do
		hear(a, b.out[k])
	end
	for _, p in { { a, da }, { b, db } } do
		local count = 0
		local function walk(level: any)
			for _, n in level do
				count += 1
				walk(n.children)
			end
		end
		walk(p[2].state().outline)
		assert(equal(p[2].state(), model(p[1].client, Board)), "the mirror is not the model")
		assert(count == 3, `{count} of 3 nodes are shown after a move made in a loop is undone: {show(p[2].state().outline)}`)
	end
	assert(equal(da.state(), db.state()), "the two differ")
	da.stop()
	db.stop()
end

do
	local a, b = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, db = m.open(a.client, doc), m.open(b.client, doc)
	run(a)
	run(b)
	local function node(name: string): any
		return { name = name, children = {}, marks = {}, look = {} }
	end
	da.update(function(d)
		table.insert(d.outline, node("p"))
		table.insert(d.outline, node("z"))
		table.insert(d.outline[1].children, node("x"))
		table.insert(d.outline[2].children, node("y"))
	end)
	run(a)
	for _, cells in a.out do
		hear(b, cells)
	end
	local sa, sb = #a.out, #b.out
	clock += 1
	db.update(function(d)
		local z = table.remove(d.outline, 2)
		table.insert(d.outline[1].children[1].children, z)
	end)
	run(b)
	clock += 1
	da.update(function(d)
		local x = table.remove(d.outline[1].children, 1)
		table.insert(d.outline[2].children[1].children, x)
	end)
	run(a)
	clock += 1
	da.update(function(d)
		assert(d.outline[1].name == "p" and #d.outline[1].children == 0, `a sees {show(plain(d.outline))}`)
		table.remove(d.outline, 1)
	end)
	run(a)
	for k = sa + 1, #a.out do
		hear(b, a.out[k])
	end
	for k = sb + 1, #b.out do
		hear(a, b.out[k])
	end
	local function names(level: any, into: { string }): { string }
		for _, x in level do
			table.insert(into, x.name)
			names(x.children, into)
		end
		return into
	end
	for round = 1, 2 do
		for _, p in { { a, da }, { b, db } } do
			local shown = table.concat(names(p[2].state().outline, {}), " ")
			assert(equal(p[2].state(), model(p[1].client, Board)), "the mirror is not the model")
			assert(shown == "x z y", `{shown} is shown, not x z y, after a loop undone back to a node deleted: round {round}`)
		end
		local before = #a.out
		da.update(function() end)
		run(a)
		for k = before + 1, #a.out do
			hear(b, a.out[k])
		end
	end
	da.stop()
	db.stop()
end

for _, case in { "delete", "rename" } do
	local a, b = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, db = m.open(a.client, doc), m.open(b.client, doc)
	run(a)
	run(b)
	local function node(name: string): any
		return { name = name, children = {}, marks = {}, look = {} }
	end
	da.update(function(d)
		table.insert(d.outline, node("q"))
		if case == "delete" then
			table.insert(d.outline[1].children, node("x"))
		else
			table.insert(d.outline, 1, node("x"))
		end
	end)
	run(a)
	for _, cells in a.out do
		hear(b, cells)
	end
	local sa, sb = #a.out, #b.out
	clock += 1
	da.update(function(d)
		table.insert(d.outline, node("p"))
	end)
	run(a)
	local made = #a.out
	clock += 1
	da.update(function(d)
		local x = if case == "delete" then table.remove(d.outline[1].children, 1) else table.remove(d.outline, 1)
		table.insert(d.outline[#d.outline].children, x)
	end)
	run(a)
	for k = made + 1, #a.out do
		hear(b, a.out[k])
	end
	clock += 1
	db.update(function(d)
		local names = {}
		for _, n in d.outline do
			table.insert(names, n.name)
		end
		assert(table.concat(names, " ") == "q" and #d.outline[1].children == 0, `b sees {show(plain(d.outline))} while p is on its way`)
		for k, n in d.outline do
			if n.name == "q" then
				if case == "delete" then
					table.remove(d.outline, k)
				else
					n.name = "q2"
				end
				break
			end
		end
	end)
	run(b)
	for k = sa + 1, made do
		hear(b, a.out[k])
	end
	for k = sb + 1, #b.out do
		hear(a, b.out[k])
	end
	local function names(level: any, into: { string }): { string }
		for _, x in level do
			table.insert(into, x.name)
			names(x.children, into)
		end
		return into
	end
	local want = if case == "delete" then "p x" else "q2 p x"
	for _, p in { { a, da }, { b, db } } do
		local shown = table.concat(names(p[2].state().outline, {}), " ")
		assert(equal(p[2].state(), model(p[1].client, Board)), "the mirror is not the model")
		assert(shown == want, `{shown} is shown, not {want}, after a move into a node on its way, then a {case}`)
	end
	da.stop()
	db.stop()
end

do
	local a, r = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da = m.open(a.client, doc)
	run(a)
	local function node(name: string): any
		return { name = name, children = {}, marks = {}, look = {} }
	end
	da.update(function(d)
		table.insert(d.outline, node("q"))
		table.insert(d.outline[1].children, node("x"))
	end)
	run(a)
	local first = #a.out
	clock += 1
	da.update(function(d)
		table.insert(d.outline, node("p"))
	end)
	run(a)
	local made = #a.out
	clock += 1
	da.update(function(d)
		table.insert(d.outline[2].children, table.remove(d.outline[1].children, 1))
	end)
	run(a)
	for k = 1, first do
		hear(r, a.out[k])
	end
	for k = made + 1, #a.out do
		hear(r, a.out[k])
	end
	local got: any = nil
	local asked = m.ask(r.client, doc, { "outline" }, { order = { "name" }, limit = 1000 }, function(x)
		got = x
	end)
	run(r)
	local function names(): string
		local out = {}
		for _, x in got.rows do
			table.insert(out, x.name .. "(" .. #x.children .. ")")
		end
		return table.concat(out, " ")
	end
	assert(got.status == "ready" and names() == "q(1) x(0)", `one asking sees {names()} while p is on its way to what it asks: {got.status}`)
	for k = first + 1, made do
		hear(r, a.out[k])
	end
	run(r)
	assert(names() == "p(1) q(0) x(0)", `one asking sees {names()} once p has come`)
	asked.stop()
	da.stop()
end

for _, watching in { true, false } do
	local a, r = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, dz = m.open(a.client, doc), m.open(a.client, { scope = 1, name = "another", schema = Board })
	run(a)
	da.update(function(d)
		table.insert(d.outline, { name = "x", children = {}, marks = {}, look = {} })
	end)
	run(a)
	local mine = #a.out
	dz.update(function(d)
		table.insert(d.outline, { name = "z", children = {}, marks = {}, look = {} })
	end)
	run(a)
	local x, z, at
	for id, w in wheres(a.client) do
		if w.kind == 3 and w.owner == derive("") then
			x, at = id, w.marker
		elseif w.kind == 3 then
			z = id
		end
	end
	for k = 1, mine do
		hear(r, a.out[k])
	end
	local dr = m.open(r.client, doc)
	local dy = if watching then m.open(r.client, { scope = 1, name = "another", schema = Board }) else nil
	run(r)
	clock += 1
	local where = codec.writer()
	codec.put(where, derive(""))
	codec.put_bytes(where, "outline")
	codec.put_u8(where, 3)
	codec.put(where, z .. at .. ZERO .. string.rep("\0", 12))
	local w = codec.writer()
	codec.put_u8(w, 3)
	codec.put(w, x)
	codec.put_u8(w, 255)
	codec.put(w, string.pack(">I4I2I2", math.floor(clock * 1000) // 65536, math.floor(clock * 1000) % 65536, 1) .. string.rep("\1", 8))
	codec.put_bytes(w, codec.string(where))
	hear(r, codec.string(w))
	run(r)
	assert(#dr.state().outline == 0, "x waits for z")
	for k = mine + 1, #a.out do
		hear(r, a.out[k])
	end
	run(r)
	assert(equal(dr.state(), model(r.client, Board)), `the mirror is not the model: {where_differ(dr.state(), model(r.client, Board), "")} {show(dr.state().outline)} {show(model(r.client, Board).outline)}`)
	assert(#dr.state().outline == 1 and dr.state().outline[1].name == "x", `x is back once z turns out to be in another document, watching it: {watching}`)
	if dy then
		dy.stop()
	end
	run(r)
	dr.update(function(d)
		d.outline[1].name = "y"
	end)
	run(r)
	assert(equal(dr.state(), model(r.client, Board)), `the mirror is not the model once z's document is closed: {show(dr.state().outline)} {show(model(r.client, Board).outline)}`)
	assert(#dr.state().outline == 1 and dr.state().outline[1].name == "y", "x stays once z's document is closed")
	da.stop()
	dz.stop()
	dr.stop()
end

do
	local a, r = peer(), peer(nil, true)
	r.partial = true
	local doc = { scope = 1, name = document, schema = Board }
	local another = { scope = 1, name = "another", schema = Board }
	local da, dz = m.open(a.client, doc), m.open(a.client, another)
	run(a)
	da.update(function(d)
		table.insert(d.outline, { name = "x", children = {}, marks = {}, look = {} })
	end)
	run(a)
	dz.update(function(d)
		table.insert(d.outline, { name = "z", children = {}, marks = {}, look = {} })
	end)
	run(a)
	local x, z, at
	for id, w in wheres(a.client) do
		if w.kind == 3 and w.owner == derive("") then
			x, at = id, w.marker
		elseif w.kind == 3 then
			z = id
		end
	end
	local dr, dy = m.open(r.client, doc), m.open(r.client, another)
	run(r)
	for _, cells in a.out do
		hear(r, cells)
	end
	clock += 1
	local where = codec.writer()
	codec.put(where, derive(""))
	codec.put_bytes(where, "outline")
	codec.put_u8(where, 3)
	codec.put(where, z .. at .. ZERO .. string.rep("\0", 12))
	local w = codec.writer()
	codec.put_u8(w, 3)
	codec.put(w, x)
	codec.put_u8(w, 255)
	codec.put(w, string.pack(">I4I2I2", math.floor(clock * 1000) // 65536, math.floor(clock * 1000) % 65536, 1) .. string.rep("\1", 8))
	codec.put_bytes(w, codec.string(where))
	hear(r, codec.string(w))
	run(r)
	local function names(): string
		local out = {}
		for _, n in dr.state().outline do
			table.insert(out, n.name)
		end
		return table.concat(out, " ")
	end
	assert(names() == "x", `x is back, z being in another document: {names()}`)
	holding = true
	dy.update(function(d)
		table.remove(d.outline, 1)
	end)
	run(r)
	holding = false
	local seqs = {}
	for _, h in held_writes do
		table.insert(seqs, h.seq)
	end
	held_writes = {}
	assert(#seqs > 0 and #dy.state().outline == 0, "r deletes z")
	ack(r, seqs[#seqs], seqs)
	assert(equal(dr.state(), model(r.client, Board)), `the mirror is not the model once r's delete of z is refused: {show(dr.state().outline)} {show(model(r.client, Board).outline)}`)
	assert(names() == "x", `x stays back once r's delete of z is refused: {names()}`)
	dy.stop()
	run(r)
	assert(r.client.rows[z] == nil, "z is let go of once its document is closed")
	local since = #a.out
	da.update(function(d)
		table.insert(d.outline, { name = "y", children = {}, marks = {}, look = {} })
	end)
	run(a)
	for k = since + 1, #a.out do
		hear(r, a.out[k])
	end
	run(r)
	assert(equal(dr.state(), model(r.client, Board)), `the mirror is not the model once z is let go of: {show(dr.state().outline)} {show(model(r.client, Board).outline)}`)
	assert(names() == "y x", `x stays back once z is let go of: {names()}`)
	da.stop()
	dz.stop()
	dr.stop()
end

do
	local a = peer()
	local b, greet = peer(true)
	local doc = { scope = 1, name = document, schema = Board }
	local da, db = m.open(a.client, doc), m.open(b.client, doc)
	run(a)
	run(b)
	greet()
	run(b)
	da.update(function(d)
		table.insert(d.outline, { name = "q", children = {}, marks = {}, look = {} })
		table.insert(d.outline, { name = "x", children = {}, marks = {}, look = {} })
	end)
	run(a)
	local made = #a.out
	da.update(function(d)
		table.insert(d.outline, { name = "p", children = {}, marks = {}, look = {} })
	end)
	run(a)
	local skip = #a.out
	da.update(function(d)
		table.insert(d.outline[3].children, table.remove(d.outline, 2))
	end)
	run(a)
	for k = 1, #a.out do
		if k <= made or k > skip then
			hear(b, a.out[k])
		end
	end
	local out = {}
	for _, n in db.state().outline do
		table.insert(out, n.name)
	end
	assert(equal(db.state(), model(b.client, Board)), `the mirror is not the model on a device that opened the document before it was connected: {show(db.state().outline)}`)
	assert(table.concat(out, " ") == "q", `x waits for p on a device that opened the document before it was connected: {table.concat(out, " ")}`)
	da.stop()
	db.stop()
end

for run_of = 1, 4 do
	local confirmed, split = run_of % 2 == 0, run_of > 2
	answer_watches = confirmed
	local a, b = peer(), peer()
	local da, db = m.open(a.client, { scope = 1, name = document, schema = Board }), m.open(b.client, { scope = 1, name = document, schema = Board })
	local da2 = m.open(a.client, { scope = 1, name = document, schema = Board })
	run(a)
	run(b)
	local function node(name: string): any
		return { name = name, children = {}, marks = {}, look = {} }
	end
	local function names(): string
		local out = {}
		for _, n in da.state().outline do
			local kids = {}
			for _, k in n.children do
				table.insert(kids, k.name)
			end
			table.insert(out, n.name .. "(" .. table.concat(kids, " ") .. ")")
		end
		return table.concat(out, " ")
	end
	da.update(function(d)
		table.insert(d.outline, node("q"))
		table.insert(d.outline, node("x"))
	end)
	run(a)
	ack(a, a.client.seq, {})
	for _, cells in a.out do
		hear(b, cells)
	end
	holding = true
	da.update(function(d)
		table.insert(d.outline, node("p"))
	end)
	run(a)
	da.update(function(d)
		table.insert(d.outline[3].children, table.remove(d.outline, 2))
	end)
	run(a)
	da.update(function(d)
		table.remove(d.outline, 2)
	end)
	run(a)
	holding = false
	local w1, w2, w3 = held_writes[1], held_writes[2], held_writes[3]
	held_writes = {}
	assert(w1 and w2 and w3 and names() == "q()", "three writes")
	local first: { [string]: number } = {}
	if split then
		ack(a, w1.seq, { w1.seq })
		run(a)
		first = table.clone(a.client.taken_back)
	end
	table.insert(a.out, w2.cells)
	for id in store(a, w2.cells) do
		a.entered[id] = true
	end
	ack(a, w3.seq, if split then { w3.seq } else { w1.seq, w3.seq })
	run(a)
	local again = 0
	for id, n in first do
		if a.client.taken_back[id] ~= nil and a.client.taken_back[id] ~= n then
			again += 1
		end
	end
	assert(not split or again > 0, "a row taken back twice is marked with each take-back's own number")
	assert(equal(da.state(), model(a.client, Board)), `the mirror is not the model once p's making and deleting are refused ({run_of}): {show(da.state().outline)} {show(model(a.client, Board).outline)}`)
	assert(equal(da2.state(), da.state()), `a second mirror of the document is not the first once p's making and deleting are refused: {show(da2.state().outline)} {show(da.state().outline)}`)
	if confirmed then
		assert(names() == "q() x()", `x is back once p turns out never to have been made: {names()}`)
	else
		assert(names() == "q()", `x waits for p, which may yet come: {names()}`)
	end
	local da3 = m.open(a.client, { scope = 1, name = document, schema = Board })
	run(a)
	assert(equal(da3.state(), da.state()), `a mirror opened once p's making and deleting are refused is not the first: {show(da3.state().outline)} {show(da.state().outline)}`)
	da3.stop()
	da2.update(function(d)
		table.insert(d.outline, node("y"))
	end)
	run(a)
	ack(a, a.client.seq, {})
	assert(equal(da.state(), model(a.client, Board)), `the mirror is not the model once a write follows: {show(da.state().outline)} {show(model(a.client, Board).outline)}`)
	assert(equal(da2.state(), da.state()), `a second mirror of the document is not the first once a write follows: {show(da2.state().outline)} {show(da.state().outline)}`)
	if confirmed then
		assert(names() == "q() x() y()", `x stays back after a write: {names()}`)
	else
		assert(names() == "q() y()", `x still waits after a write through the second mirror: {names()}`)
	end
	local since = #b.out
	clock += 1
	db.update(function(d)
		local q, x
		for k, n in d.outline do
			if n.name == "q" then
				q = n
			elseif n.name == "x" then
				x = k
			end
		end
		assert(q and x and #d.outline == 2, `b sees q and x: {#d.outline}`)
		table.insert(q.children, table.remove(d.outline, x))
	end)
	run(b)
	ack(b, b.client.seq, {})
	for k = since + 1, #b.out do
		hear(a, b.out[k])
	end
	run(a)
	assert(equal(da.state(), model(a.client, Board)), `the mirror is not the model once x is moved again: {show(da.state().outline)} {show(model(a.client, Board).outline)}`)
	assert(equal(da2.state(), da.state()), `a second mirror of the document is not the first once x is moved again: {show(da2.state().outline)} {show(da.state().outline)}`)
	assert(names() == "q(x) y()", `x shows once moved into q: {names()}`)
	da.stop()
	da2.stop()
	db.stop()
	answer_watches = false
end

do
	local a, b, c = peer(), peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, db, dc = m.open(a.client, doc), m.open(b.client, doc), m.open(c.client, doc)
	run(a)
	run(b)
	run(c)
	da.update(function(d)
		table.insert(d.outline, { name = "p", children = {}, marks = {}, look = {} })
		table.insert(d.outline, { name = "x", children = {}, marks = {}, look = {} })
	end)
	run(a)
	ack(a, a.client.seq, {})
	for _, cells in a.out do
		hear(b, cells)
		hear(c, cells)
	end
	dc.update(function(d)
		table.insert(d.outline[1].children, table.remove(d.outline, 2))
	end)
	run(c)
	ack(c, c.client.seq, {})
	db.update(function(d)
		table.remove(d.outline, 1)
	end)
	run(b)
	ack(b, b.client.seq, {})
	holding = true
	da.update(function(d)
		d.outline[1].name = "q"
	end)
	run(a)
	da.update(function(d)
		d.outline[1].name = "r"
	end)
	run(a)
	holding = false
	local w1, w2 = held_writes[1], held_writes[2]
	held_writes = {}
	assert(w1 and w2, "two writes")
	for _, cells in b.out do
		hear(a, cells)
	end
	ack(a, w1.seq, { w1.seq })
	for _, cells in c.out do
		hear(a, cells)
	end
	run(a)
	table.insert(a.out, w2.cells)
	for id in store(a, w2.cells) do
		a.entered[id] = true
	end
	ack(a, w2.seq, {})
	assert(equal(da.state(), model(a.client, Board)), `the mirror is not the model once p's renaming is refused and its deleting is not: {show(da.state().outline)} {show(model(a.client, Board).outline)}`)
	assert(#da.state().outline == 1 and da.state().outline[1].name == "x", `x is back from p, which was deleted: {show(da.state().outline)}`)
	da.stop()
	db.stop()
	dc.stop()
end

for run_of = 1, 8 do
	local confirmed, early, hold, quiet = run_of % 2 == 0, run_of == 3 or run_of == 4, run_of == 5 or run_of == 6, run_of > 6
	local a, b, c = peer(), peer(), peer()
	for _, x in { a, b, c } do
		x.relayed, x.partial = confirmed, true
	end
	local doc = { scope = 1, name = document, schema = Board }
	local da, db, dc = m.open(a.client, doc), m.open(b.client, doc), m.open(c.client, doc)
	run(a)
	run(b)
	run(c)
	da.update(function(d)
		table.insert(d.outline, { name = "p", children = {}, marks = {}, look = {} })
		table.insert(d.outline, { name = "x", children = {}, marks = {}, look = {} })
	end)
	run(a)
	ack(a, a.client.seq, {})
	for _, cells in a.out do
		hear(b, cells)
		hear(c, cells)
	end
	local p = da.state().outline[1].id
	local editor = if hold then a.client:text(p, zsp.text(17)) else nil
	local sb, sc = #b.out, #c.out
	clock += 1
	dc.update(function(d)
		table.insert(d.outline[1].children, table.remove(d.outline, 2))
	end)
	run(c)
	ack(c, c.client.seq, {})
	if early then
		for k = sc + 1, #c.out do
			hear(a, c.out[k])
		end
		sc = #c.out
		run(a)
		assert(#da.state().outline == 1 and #da.state().outline[1].children == 1, `a sees x in p: {show(da.state().outline)}`)
	end
	holding = not quiet
	if early then
		da.update(function(d)
			table.insert(d.outline, { name = "p2", children = {}, marks = {}, look = {} })
		end)
		run(a)
		da.update(function(d)
			table.insert(d.outline[2].children, table.remove(d.outline, 1))
		end)
		run(a)
		da.update(function(d)
			table.remove(d.outline, 1)
		end)
		run(a)
	elseif not quiet then
		da.update(function(d)
			table.remove(d.outline, 1)
		end)
		run(a)
	end
	holding = false
	local held = held_writes
	held_writes = {}
	assert(#held == if early then 3 elseif quiet then 0 else 1, "the writes held")
	local refused = {}
	for _, h in held do
		table.insert(refused, h.seq)
	end
	clock += 1
	db.update(function(d)
		table.remove(d.outline, 1)
	end)
	run(b)
	ack(b, b.client.seq, {})
	for k = sb + 1, #b.out do
		hear(a, b.out[k])
	end
	if not quiet then
		ack(a, held[#held].seq, refused)
	end
	for k = sc + 1, #c.out do
		hear(a, c.out[k])
	end
	run(a)
	assert(equal(da.state(), model(a.client, Board)), `the mirror is not the model once a's delete of p is refused and b's is not: {show(da.state().outline)} {show(model(a.client, Board).outline)}`)
	assert(#da.state().outline == 1 and da.state().outline[1].name == "x", `x is back from p, which b deleted: {show(da.state().outline)}`)
	holding = true
	a.client:write(1, function(change)
		change.delete(p)
	end)
	run(a)
	holding = false
	local again = held_writes
	held_writes = {}
	assert(#again == 1, "a deletes p by its id once p is dead")
	ack(a, again[1].seq, { again[1].seq })
	run(a)
	assert(equal(da.state(), model(a.client, Board)), `the mirror is not the model once a's delete of p, already dead, is refused: {show(da.state().outline)} {show(model(a.client, Board).outline)}`)
	assert(#da.state().outline == 1 and da.state().outline[1].name == "x", `x stays back once a's delete of p, already dead, is refused: {show(da.state().outline)}`)
	if editor then
		assert(a.client.rows[p] and a.client.rows[p].dead, "p, held, stays dead once a's delete of it is refused")
		editor.close()
	end
	da.stop()
	db.stop()
	dc.stop()
end

do
	local a, b = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, db = m.open(a.client, doc), m.open(b.client, doc)
	run(a)
	run(b)
	local function names(d: any): string
		local out = {}
		for _, n in d.state().outline do
			local kids = {}
			for _, k in n.children do
				table.insert(kids, k.name)
			end
			table.insert(out, n.name .. "(" .. table.concat(kids, " ") .. ")")
		end
		return table.concat(out, " ")
	end
	da.update(function(d)
		for _, name in { "q", "p", "x" } do
			table.insert(d.outline, { name = name, children = {}, marks = {}, look = {} })
		end
	end)
	run(a)
	ack(a, a.client.seq, {})
	for _, cells in a.out do
		hear(b, cells)
	end
	local sa, sb = #a.out, #b.out
	clock += 1
	db.update(function(d)
		table.insert(d.outline[2].children, table.remove(d.outline, 3))
	end)
	run(b)
	ack(b, b.client.seq, {})
	da.update(function(d)
		table.remove(d.outline, 2)
	end)
	run(a)
	ack(a, a.client.seq, {})
	for k = sb + 1, #b.out do
		hear(a, b.out[k])
	end
	for k = sa + 1, #a.out do
		hear(b, a.out[k])
	end
	assert(names(da) == "q() x()" and names(db) == "q() x()", `both show x back at the top: {names(da)}, {names(db)}`)
	local c = peer()
	c.relayed = true
	local node = nodes[a]
	local live = {}
	for id in node.rows do
		if not node.dead[id] then
			live[id] = true
		end
	end
	store(c, rows_of(node, live))
	local dc = m.open(c.client, doc)
	run(c)
	assert(equal(dc.state(), model(c.client, Board)), `the mirror is not the model on a device that came late: {show(dc.state().outline)} {show(model(c.client, Board).outline)}`)
	assert(names(dc) == "q() x()", `a device that came after p was deleted shows x: {names(dc)}`)
	dc.update(function(d)
		table.insert(d.outline, { name = "y", children = {}, marks = {}, look = {} })
	end)
	run(c)
	ack(c, c.client.seq, {})
	assert(names(dc) == "q() x() y()", `x stays after the late device writes: {names(dc)}`)
	da.stop()
	db.stop()
	dc.stop()
end

for attempt = 1, 8 do
	math.randomseed(attempt)
	local a, b = peer(), peer()
	local doc = { scope = 1, name = document, schema = Board }
	local da, db = m.open(a.client, doc), m.open(b.client, doc)
	run(a)
	run(b)
	local function node(name: string): any
		return { name = name, children = {}, marks = {}, look = {} }
	end
	local function names(): string
		local out = {}
		local function walk(level: any): string
			local parts = {}
			for _, n in level do
				table.insert(parts, n.name .. "(" .. walk(n.children) .. ")")
			end
			return table.concat(parts, " ")
		end
		table.insert(out, walk(da.state().outline))
		return table.concat(out, "")
	end
	local function find(level: any, name: string): any
		for k, n in level do
			if n.name == name then
				return n, k, level
			end
			local f, fk, fl = find(n.children, name)
			if f then
				return f, fk, fl
			end
		end
		return nil
	end
	da.update(function(d)
		for _, name in { "q", "x", "y" } do
			table.insert(d.outline, node(name))
		end
	end)
	run(a)
	ack(a, a.client.seq, {})
	for _, cells in a.out do
		hear(b, cells)
	end
	local sb = #b.out
	clock += 1
	db.update(function(d)
		local y = find(d.outline, "y")
		local _, k, level = find(d.outline, "x")
		table.insert(y.children, table.remove(level, k))
	end)
	run(b)
	ack(b, b.client.seq, {})
	clock += 1
	holding = true
	da.update(function(d)
		table.insert(d.outline, node("t"))
	end)
	run(a)
	da.update(function(d)
		local t = find(d.outline, "t")
		local _, k, level = find(d.outline, "y")
		table.insert(t.children, table.remove(level, k))
	end)
	run(a)
	da.update(function(d)
		local x = find(d.outline, "x")
		local _, k, level = find(d.outline, "y")
		table.insert(x.children, table.remove(level, k))
	end)
	run(a)
	da.update(function(d)
		local _, k, level = find(d.outline, "t")
		table.remove(level, k)
	end)
	run(a)
	holding = false
	local w1, w2, w3, w4 = held_writes[1], held_writes[2], held_writes[3], held_writes[4]
	held_writes = {}
	assert(w1 and w2 and w3 and w4 and names() == "q() x(y())", `four writes: {names()}`)
	for k = sb + 1, #b.out do
		hear(a, b.out[k])
	end
	assert(names() == "q() y(x())", `the loop is undone back to t, which a deleted: {names()}`)
	for _, w in { w2, w3 } do
		table.insert(a.out, w.cells)
		for id in store(a, w.cells) do
			a.entered[id] = true
		end
	end
	ack(a, w4.seq, { w1.seq, w4.seq })
	assert(equal(da.state(), model(a.client, Board)), `the mirror is not the model once t's making and deleting are refused: {show(da.state().outline)} {show(model(a.client, Board).outline)}`)
	assert(names() == "q()", `y waits for t, which was never made, and x with it: {names()}`)
	da.stop()
	db.stop()
end

local failures = 0
local SEEDS = tonumber(require("@lune/process").args[1] or "") or 60
if require("@lune/process").args[2] == "plain" then
	m._plain(true)
end
local FIRST = tonumber(require("@lune/process").args[3] or "") or 1
local now = 0
local ok, why = xpcall(function()
	for seed = FIRST, FIRST + SEEDS - 1 do
		now = seed
		math.randomseed(seed)
		clock, hostile_clock = 1800000000, 0
		local n = 2 + seed % 2
		local linked: { [number]: number } = {}
		local join = math.random(1, 40)
		local peers, docs, others = {}, {}, {}
		for i = 1, n do
			peers[i] = peer()
			docs[i] = m.open(peers[i].client, { scope = 1, name = "board", schema = Board })
			others[i] = m.open(peers[i].client, { scope = 1, name = "another", schema = Board })
		end
		local log: { string } = {}
		local heard: { [number]: { [number]: boolean } } = {}
		for i = 1, n do
			heard[i] = {}
		end
		local shown_nodes: { [string]: boolean } = {}
		local deleted: { [string]: boolean } = {}
		local function node_ids(level: any, into: { [string]: boolean }): { [string]: boolean }
			for _, x in level or {} do
				if type(x) == "table" then
					if x.id then
						into[x.id] = true
					end
					node_ids(x.children, into)
				end
			end
			return into
		end
		local function kept(what: string)
			for j = 1, n do
				node_ids(docs[j].state().outline, shown_nodes)
			end
			for j = 1, n do
				for id in shown_nodes do
					local row = peers[j].client.rows[id]
					if row and row.dead and not deleted[id] then
						failures += 1
						error(`seed {seed}, client {j}, {what}: a node nobody deleted is deleted`)
					end
				end
			end
		end
		local function check(i: number, what: string)
			kept(what)
			local want = model(peers[i].client, Board)
			if not equal(docs[i].state(), want) then
				failures += 1
				local function ids(list: any): string
					local out = {}
					for _, t in list do
						table.insert(out, string.format("%02x%02x:", string.byte(t.id, 15, 16)) .. tostring(t.title))
					end
					return table.concat(out, " ")
				end
				error(`seed {seed}, client {i}, {what}: {where_differ(docs[i].state(), want, "")}\n  mirror {ids(docs[i].state().tasks)}\n  model  {ids(want.tasks)}`)
			end
		end
		local function check_ask(i: number, what: string, asker: Peer?)
			local want = model(peers[i].client, Board, true)
			local by = asker or peers[i]
			local q = zsp.where
			local root = derive("")
			local path: { string }, cond: any, pred: (any) -> boolean, kind: string = { "tasks" }, nil, function(_: any)
				return true
			end, "list"
			local by_title = math.random(2) == 1
			local function some(t: any): string?
				local ks = {}
				for k in t or {} do
					table.insert(ks, k)
				end
				return if #ks > 0 then ks[math.random(#ks)] else nil
			end
			local r = math.random(6)
			if r == 1 then
				local c = math.random(3)
				if c == 1 then
					local v = math.random(2) == 1
					cond, pred = q.is("done", v), function(x: any)
						return x.done == v
					end
				elseif c == 2 then
					local w = word()
					cond, pred = q.is("title", w), function(x: any)
						return x.title == w
					end
				end
			elseif r == 2 then
				local lo, hi = math.random(0, 60), math.random(40, 100)
				path, kind, by_title = { "scores" }, "record", false
				cond, pred = q.between("value", lo, hi), function(x: any)
					return x >= lo and x <= hi
				end
			elseif r == 3 then
				local w = word()
				path, kind = { "people" }, "record"
				cond, pred = q.is("role", w), function(x: any)
					return x.role == w
				end
			elseif r == 4 then
				local w = word()
				path, kind = { "outline" }, "tree"
				if math.random(2) == 1 then
					cond, pred = q.is("name", w), function(x: any)
						return x.name == w
					end
				end
			elseif r == 5 then
				path = { "people", some(want.people) or word(), "pets" }
			else
				local t = want.tasks[math.random(math.max(1, #want.tasks))]
				path = { "tasks", if t then t.id else string.rep("\1", 16), "steps" }
				if math.random(2) == 1 then
					local w = word()
					cond, pred = q.is("name", w), function(x: any)
						return x.name == w
					end
				end
			end
			if kind ~= "list" and kind ~= "tree" and kind ~= "record" then
				error("no kind")
			end
			local box: any = want
			local s: any = Board
			local k = 1
			while box ~= nil and k <= #path do
				local b = s.boxes[path[k]]
				box = box[path[k]]
				if k == #path then
					break
				end
				local key = path[k + 1]
				if b.kind == "record" then
					box = if box then box[key] else nil
				else
					local found = nil
					for _, x in box or {} do
						if x.id == key then
							found = x
						end
					end
					box = found
				end
				s = b.of
				k += 2
			end
			local function strip(v: any): any
				if type(v) ~= "table" then
					return v
				end
				local out = {}
				for f, x in v do
					if f == "children" then
						local kids = {}
						for j, n in x do
							kids[j] = strip(n)
						end
						out.children = kids
					elseif f ~= "steps" and f ~= "pets" then
						out[f] = x
					end
				end
				return out
			end
			local members = {}
			if kind == "record" then
				for key, v in box or {} do
					table.insert(members, { id = derive(root, path[#path], key), key = key, v = v })
				end
			else
				local function walk(level: any)
					for _, n in level or {} do
						table.insert(members, { id = n.id, v = n })
						walk(n.children)
					end
				end
				walk(box)
			end
			local order_by = if path[#path] == "tasks" then "title" elseif path[#path] == "people" then "role" else "name"
			local got: any = nil
			local asked = m.ask(by.client, { scope = 1, name = document, schema = Board }, path, { where = cond, order = if by_title then { order_by } else nil, limit = 1000 }, function(a)
				got = a
			end)
			run(by)
			local first_asked = math.huge
			for qid in by.asked do
				first_asked = math.min(first_asked, qid)
			end
			local by_id = {}
			for _, x in members do
				by_id[x.id] = x
			end
			local expected = {}
			for _, rid in (evaluate(nodes[by], by.asked[first_asked])) do
				if by_id[rid] then
					table.insert(expected, by_id[rid])
				end
			end
			local _ = pred
			local function fail(why: string)
				failures += 1
				local shown = {}
				for _, x in expected do
					table.insert(shown, show(strip(x.v)))
				end
				local given = {}
				for _, x in got.rows do
					table.insert(given, show(x))
				end
				error(`seed {seed}, client {i}, {what}, asking about {table.concat(path, "/")} ({if by_title then order_by else "newest"}): {why}\n  want {table.concat(shown, " ")}\n  got  {table.concat(given, " ")}`)
			end
			if got.status ~= "ready" then
				fail(`it is {got.status}`)
			end
			if #got.rows ~= #expected then
				fail(`{#got.rows} rows, not {#expected}`)
			end
			for j, x in expected do
				if not equal(got.rows[j], strip(x.v)) then
					fail(`row {j} differs: {where_differ(got.rows[j], strip(x.v), "") or "?"}`)
				end
				if kind == "record" and got.keys[j] ~= x.key then
					fail(`key {j} is {tostring(got.keys[j])}, not {x.key}`)
				end
			end
			asked.stop()
			run(by)
		end
		for step = 1, 30 do
			clock += math.random() * 3
			if step == join then
				local relay: any = { client = {} }
				for _, cells in log do
					store(relay, cells)
				end
				n += 1
				peers[n] = peer()
				peers[n].relayed = true
				store(peers[n], live_rows(relay))
				docs[n] = m.open(peers[n].client, { scope = 1, name = "board", schema = Board })
				others[n] = m.open(peers[n].client, { scope = 1, name = "another", schema = Board })
				heard[n] = {}
				linked[n] = #log
				run(peers[n])
				check(n, `step {step}, joining late`)
			end
			for i = 1, n do
				if math.random(3) > 1 then
					local before = #peers[i].out
					if math.random(3) == 1 then
						others[i].update(mutate)
						run(peers[i])
					end
					local draft: any = nil
					local had = node_ids(docs[i].state().outline, {})
					model(peers[i].client, Board)
					local under = resolved_of[peers[i].client] or {}
					local ws0 = wheres(peers[i].client)
					local blind: { [string]: string } = {}
					local unseen: { [string]: boolean } = {}
					for id, w in ws0 do
						if w.kind == 3 and w.field == "outline" and w.owner == derive("") then
							if not grounded(peers[i].client, ws0, id) then
								blind[id] = w.stamp
							end
							if not had[id] and (ws0[w.parent] == nil or ws0[w.from] == nil) then
								unseen[id] = true
							end
						end
					end
					local function without(level: any): any
						local out = {}
						for _, x in level do
							if not unseen[x.id] then
								local c = table.clone(x)
								c.children = without(x.children)
								table.insert(out, c)
							end
						end
						return out
					end
					docs[i].update(function(d)
						mutate(d)
						draft = plain(d)
					end)
					local has = node_ids(draft.outline, {})
					for id in under do
						local at, k = id, 0
						while at ~= ZERO and at ~= nil and k <= 10000 do
							if had[at] and not has[at] and (at == id or not has[id]) then
								deleted[id] = true
								break
							end
							at, k = under[at], k + 1
						end
					end
					drain(peers[i])
					local ws_after = wheres(peers[i].client)
					for id in unseen do
						local w = ws0[id]
						if not (ws0[w.parent] == nil and ws_after[w.parent] ~= nil) and not (ws0[w.from] == nil and ws_after[w.from] ~= nil) then
							unseen[id] = nil
						end
					end
					local read = table.clone(docs[i].state())
					read.outline = without(read.outline)
					if not equal(read, draft, false) then
						failures += 1
						local function strip(v: any): any
							if type(v) ~= "table" then
								return v
							end
							local out = {}
							for k, x in v do
								if k ~= "id" then
									out[k] = strip(x)
								end
							end
							return out
						end
						print("differ", where_differ(strip(draft), strip(docs[i].state()), ""))
											error(`seed {seed} step {step}, client {i}: what was set is not what is read\n  set  {show(draft)}\n  read {show(docs[i].state())}`)
					end
					run(peers[i])
					local ws1 = wheres(peers[i].client)
					for id, stamp in blind do
						if not ws1[id] or ws1[id].stamp ~= stamp then
							failures += 1
							error(`seed {seed} step {step}, client {i}: a write moved or deleted a node whose parent it did not hold`)
						end
					end
					check(i, `step {step}, after writing`)
				if math.random(3) == 1 then
					check_ask(i, `step {step}, after writing`)
				end
					for k = before + 1, #peers[i].out do
						table.insert(log, peers[i].out[k])
					end
				end
			end
			if seed % 3 == 0 and math.random(3) == 1 then
				table.insert(log, hostile(peers[1].client))
			end
			for i = 1, n do
				if linked[i] then
					for k = linked[i] + 1, #log do
						hear(peers[i], log[k])
						heard[i][k] = true
					end
					linked[i] = #log
					if math.random(6) == 1 then
						resync(peers[i], true)
					end
					check(i, `step {step}, after hearing through the relay`)
				else
					for _ = 1, math.random(0, 4) do
						if #log > 0 then
							local k = math.random(#log)
							hear(peers[i], log[k])
							heard[i][k] = true
							check(i, `step {step}, after hearing`)
						end
					end
				end
			end
		end
		for i = 1, n do
			local order = {}
			for k = 1, #log do
				table.insert(order, k)
			end
			for j = #order, 2, -1 do
				local k = math.random(j)
				order[j], order[k] = order[k], order[j]
			end
			for _, k in order do
				hear(peers[i], log[k])
			end
			check(i, "at the end")
			check_ask(i, "at the end")
			if not linked[i] then
				peers[i].relayed = true
				resync(peers[i], false)
				check(i, "at the end, once the relay has confirmed it")
			end
		end
		if seed % 3 ~= 0 then
			local before = {}
			for i = 1, n do
				before[i] = #peers[i].out
				docs[i].update(function() end)
				run(peers[i])
			end
			for i = 1, n do
				for k = before[i] + 1, #peers[i].out do
					for j = 1, n do
						hear(peers[j], peers[i].out[k])
					end
				end
			end
			for i = 1, n do
				check(i, "after letting go")
				local shown = {}
				local function walk(v: any)
					if type(v) == "table" then
						if type(v.id) == "string" then
							shown[v.id] = v
						end
						for _, x in v do
							walk(x)
						end
					end
				end
				walk(docs[i].state())
				local tag = peers[i].client:_tag(1, "mirror/" .. document)
				for id, w in wheres(peers[i].client) do
					local row = peers[i].client.rows[id]
					local here = false
					for _, c in held_cells(row, 1) do
						here = here or string.sub(c.body, 1, 16) == tag
					end
					local empty = true
					for slot in row do
						if type(slot) == "number" and slot >= 16 and slot < 255 then
							local c = latest(row, slot)
							empty = empty and (c == nil or c.body == "")
						end
					end
					local held = w.kind == 2 and shown[w.owner] and type(shown[w.owner][w.field]) == "table" and shown[w.owner][w.field][w.key] ~= nil
					local fine = not here or shown[id] or held or (w.kind == 2 and (not w.present or empty)) or w.kind == 0
					if not fine then
						failures += 1
																					error(`seed {seed}, client {i}: a row is kept that nothing shows (kind {w.kind})`)
					end
				end
			end
		end
		do
			local reader = peer()
			for k = 1, #log do
				hear(reader, log[k])
			end
			for _, p2 in peers do
				for _, c in p2.out do
					hear(reader, c)
				end
			end
			for _ = 1, 6 do
				check_ask(1, "by one that opened nothing", reader)
			end
		end
		for i = 2, n do
			if not equal(docs[i].state(), docs[1].state()) then
				failures += 1
				error(`seed {seed}: clients 1 and {i} differ: {where_differ(docs[1].state(), docs[i].state(), "")}`)
			end
		end
		local seen = {}
		local function walk(level: any)
			for _, node in level do
				assert(not seen[node.id], "a node twice")
				seen[node.id] = true
				walk(node.children)
			end
		end
		walk(docs[1].state().outline)
	end
end, function(e: any): string
	return `seed {now}: {e}\n{debug.traceback()}`
end)
if not ok then
	error(why, 0)
end

local REFUSED_AGAIN = if require("@lune/process").args[2] == "plain" then { 1040, 1054 } else { 5193, 5301, 5324 }
local function refused_world(seed: number)
	now = seed
	math.randomseed(seed)
	clock, hostile_clock = 1800000000, 0
	local peers, docs, twins = {}, {}, {}
	for i = 1, 2 do
		peers[i] = peer()
		peers[i].relayed = math.random(2) == 1
		peers[i].partial = true
		docs[i] = m.open(peers[i].client, { scope = 1, name = "board", schema = Board })
		twins[i] = m.open(peers[i].client, { scope = 1, name = "board", schema = Board })
		run(peers[i])
	end
	local function check(i: number, what: string)
		local want = model(peers[i].client, Board)
		if not equal(docs[i].state(), want) then
			failures += 1
			error(`seed {seed} (refused), client {i}, {what}: {where_differ(docs[i].state(), want, "")}`)
		end
		if not equal(twins[i].state(), docs[i].state()) then
			failures += 1
			error(`seed {seed} (refused), client {i}, {what}: the second mirror differs: {where_differ(twins[i].state(), docs[i].state(), "")}`)
		end
	end
	local delivered = { 0, 0 }
	for step = 1, 30 do
		clock += 1
		local i = math.random(2)
		local p, d = peers[i], if math.random(2) == 1 then docs[i] else twins[i]
		if math.random(3) == 1 then
			holding = true
			local made = math.random(3) == 1 and #d.state().outline > 0
			local writes: { (any) -> () } = {}
			if made then
				local name = `p{step}`
				local function at(level: any): number?
					for k, n in level do
						if n.name == name then
							return k
						end
					end
					return nil
				end
				writes = {
					function(x: any)
						table.insert(x.outline, { name = name, children = {}, marks = {}, look = {} })
					end,
					function(x: any)
						local k = at(x.outline)
						if k and #x.outline > 1 then
							table.insert(x.outline[k].children, table.remove(x.outline, if k == 1 then 2 else 1))
						end
					end,
					function(x: any)
						local k = at(x.outline)
						if k then
							table.remove(x.outline, k)
						end
					end,
				}
			else
				for _ = 1, math.random(1, 3) do
					table.insert(writes, mutate)
				end
			end
			for _, write in writes do
				d.update(write)
				run(p)
				if math.random(2) == 1 then
					local out = peers[3 - i].out
					local upto = math.random(delivered[i], #out)
					holding = false
					for k = delivered[i] + 1, upto do
						hear(p, out[k])
					end
					holding = true
					delivered[i] = upto
					check(i, `step {step}, heard while some were on their way`)
				end
			end
			holding = false
			local held = held_writes
			held_writes = {}
			local refused = {}
			for _, h in held do
				if math.random(2) == 1 then
					table.insert(refused, h.seq)
				else
					table.insert(p.out, h.cells)
					for id in store(p, h.cells) do
						p.entered[id] = true
					end
				end
			end
			if #held > 0 then
				ack(p, held[#held].seq, refused)
			end
			check(i, `step {step}, some refused`)
		else
			d.update(mutate)
			run(p)
			ack(p, p.client.seq, {})
			check(i, `step {step}, written`)
		end
		for j = 1, 2 do
			local out = peers[3 - j].out
			local upto = math.random(delivered[j], #out)
			for k = delivered[j] + 1, upto do
				hear(peers[j], out[k])
			end
			delivered[j] = upto
			check(j, `step {step}, after hearing`)
		end
	end
	for j = 1, 2 do
		local out = peers[3 - j].out
		for k = delivered[j] + 1, #out do
			hear(peers[j], out[k])
		end
		check(j, "at the end")
		if not peers[j].relayed then
			peers[j].relayed = true
			resync(peers[j], false)
			check(j, "at the end, once the relay has confirmed it")
		end
	end
	if not equal(docs[1].state(), docs[2].state()) then
		failures += 1
		error(`seed {seed} (refused): the two differ: {where_differ(docs[1].state(), docs[2].state(), "")}`)
	end
	for i = 1, 2 do
		docs[i].stop()
		twins[i].stop()
	end
end
local refused_ok, refused_why = xpcall(function()
	for seed = FIRST, FIRST + SEEDS - 1 do
		refused_world(seed)
	end
	for _, seed in REFUSED_AGAIN do
		refused_world(seed)
	end
end, function(e: any): string
	return `seed {now}: {e}\n{debug.traceback()}`
end)
if not refused_ok then
	error(refused_why, 0)
end
print(if failures == 0 then "ok" else `{failures} failed`)
