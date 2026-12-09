--!strict
--!native
--!optimize 2

local codec = require("./codec")

type Ref = { piece: string, offset: number }

type Span = {
	piece: string,
	offset: number,
	len: number,
	parts: { string },
	dead: boolean,
	label: number,
	block: Block,
}

type Block = {
	spans: { Span },
	at: number,
	visible: number,
}
local BLOCK = 64

type Run = {
	piece: string,
	offset: number,
	ppiece: string,
	poffset: number,
	right: boolean,
	depth: number,
	hops: number,
	up: Run?,
	jump: Run?,
}

type Piece = {
	count: number,
	rpiece: string,
	roffset: number,
	fed: number,
	stamp: string,
	shown: string,
	runs: { Run },
	spans: { Span },
}

export type Text = {
	blocks: { Block },
	count: number,
	counts: { number },
	visibles: { number },
	visible: number,
	pieces: { [string]: Piece },
	waiting: { { piece: string, rest: string, at: number } },
	base: string,
	open: string,
	ops: { string },
	size: number,
	flushed: number,
	cache: string?,
	version: number,
}

export type Result = "same" | "changed" | "waiting" | "rebuild"

local text = {}

local INSERT, EXTEND, DELETE = 1, 2, 3
local NOBODY = string.rep("\0", 8)

function text.new(): Text
	return {
		blocks = {},
		count = 0,
		counts = {},
		visibles = {},
		visible = 0,
		pieces = {},
		waiting = {},
		base = "",
		open = "",
		ops = {},
		size = 0,
		flushed = 0,
		cache = nil,
		version = 0,
	}
end

local function piece_of(t: Text, id: string): Piece
	local p = t.pieces[id]
	if not p then
		p = { count = 0, rpiece = "", roffset = 0, fed = 0, stamp = "", shown = "", runs = {}, spans = {} }
		t.pieces[id] = p
	end
	return p
end

local function has(t: Text, piece: string, offset: number, n: number): boolean
	if piece == "" then
		return true
	end
	local p = t.pieces[piece]
	return p ~= nil and offset + n <= p.count
end

local function joined(s: Span): string
	local parts = s.parts
	local n = #parts
	if n == 2 then
		parts[1] = parts[1] .. parts[2]
		parts[2] = nil
	elseif n > 2 then
		parts = { table.concat(parts) }
		s.parts = parts
	end
	return parts[1]
end

local function span_of(p: Piece, offset: number): (Span?, number)
	local list = p.spans
	local lo, hi = 1, #list
	while lo <= hi do
		local mid = (lo + hi) // 2
		local s = list[mid]
		if offset < s.offset then
			hi = mid - 1
		elseif offset >= s.offset + s.len then
			lo = mid + 1
		else
			return s, mid
		end
	end
	return nil, lo
end

local function grow(tree: { number }, at: number, n: number)
	local i, last = at, #tree
	while i <= last do
		tree[i] += n
		i += bit32.band(i, -i)
	end
end

local function sum(tree: { number }, blocks: number): number
	local n, i = 0, blocks
	while i > 0 do
		n += tree[i]
		i -= bit32.band(i, -i)
	end
	return n
end

local function block_at(tree: { number }, n: number, reach: boolean): (number, number)
	local last = #tree
	local b = 0
	local step = if last > 0 then bit32.lshift(1, 31 - bit32.countlz(last)) else 0
	while step > 0 do
		local next = b + step
		if next <= last and (if reach then tree[next] < n else tree[next] <= n) then
			b = next
			n -= tree[next]
		end
		step //= 2
	end
	return b, n
end

local function remake(t: Text)
	local blocks = t.blocks
	local last = #blocks
	local counts, visibles = table.create(last, 0), table.create(last, 0)
	for k, b in blocks do
		b.at = k
		counts[k] += #b.spans
		visibles[k] += b.visible
		local up = k + bit32.band(k, -k)
		if up <= last then
			counts[up] += counts[k]
			visibles[up] += visibles[k]
		end
	end
	t.counts, t.visibles = counts, visibles
end

local span_at: (Text, number) -> Span
span_at = function(t: Text, i: number): Span
	local first = t.blocks[1].spans
	if i <= #first then
		return first[i]
	end
	local b, rest = block_at(t.counts, i - 1, false)
	return t.blocks[b + 1].spans[rest + 1]
end

local function index_of(t: Text, s: Span): number
	local b = s.block
	local spans, label = b.spans, s.label
	local lo, hi = 1, #spans
	while lo <= hi do
		local mid = (lo + hi) // 2
		local l = spans[mid].label
		if l < label then
			lo = mid + 1
		elseif l > label then
			hi = mid - 1
		else
			return (if b.at > 1 then sum(t.counts, b.at - 1) else 0) + mid
		end
	end
	error("a span is not where its label says")
end

local shown: (Text, Span, number) -> ()
shown = function(t: Text, s: Span, n: number)
	s.block.visible += n
	grow(t.visibles, s.block.at, n)
end

local GAP = 2 ^ 20
local function label(t: Text, b: Block, k: number)
	local spans = b.spans
	local before: Span? = spans[k - 1]
	if not before and b.at > 1 then
		local prev = t.blocks[b.at - 1].spans
		before = prev[#prev]
	end
	local after: Span? = spans[k + 1]
	if not after and b.at < #t.blocks then
		after = t.blocks[b.at + 1].spans[1]
	end
	local lo = if before then before.label else 0
	local l = if after then (lo + after.label) / 2 else lo + GAP
	if after and not (l > lo and l < after.label) then
		local n = 0
		for _, x in t.blocks do
			for _, y in x.spans do
				n += 1
				y.label = n * GAP
			end
		end
		return
	end
	spans[k].label = l
end

local function put(t: Text, i: number, s: Span)
	local blocks = t.blocks
	local b: Block, k: number
	if #blocks == 0 then
		b = { spans = {}, at = 1, visible = 0 }
		table.insert(blocks, b)
		k = 1
		remake(t)
	elseif i > t.count then
		b = blocks[#blocks]
		k = #b.spans + 1
	else
		local before, rest = block_at(t.counts, i - 1, false)
		b, k = blocks[before + 1], rest + 1
	end
	local whole = false
	if #b.spans == BLOCK then
		local keep = if k == BLOCK + 1 then BLOCK else BLOCK // 2
		local more: Block = { spans = table.move(b.spans, keep + 1, BLOCK, 1, table.create(BLOCK) :: { Span }), at = b.at + 1, visible = 0 }
		for x = BLOCK, keep + 1, -1 do
			b.spans[x] = nil
		end
		for _, x in more.spans do
			x.block = more
			if not x.dead then
				more.visible += x.len
			end
		end
		b.visible -= more.visible
		table.insert(blocks, b.at + 1, more)
		if k > keep then
			b, k = more, k - keep
		end
		whole = true
	end
	table.insert(b.spans, k, s)
	s.block = b
	t.count += 1
	local n = if s.dead then 0 else s.len
	b.visible += n
	if whole then
		remake(t)
	else
		grow(t.counts, b.at, 1)
		if n > 0 then
			grow(t.visibles, b.at, n)
		end
	end
	label(t, b, k)
end

local function seek(t: Text, pos: number): (number, number, Span?)
	local b, rest = block_at(t.visibles, pos, true)
	if b == #t.blocks then
		return t.count + 1, 0, nil
	end
	local spans = t.blocks[b + 1].spans
	local before = pos - rest
	local k = 1
	while true do
		local s = spans[k]
		local n = if s.dead then 0 else s.len
		if before + n >= pos then
			return (if b > 0 then sum(t.counts, b) else 0) + k, before, s
		end
		before += n
		k += 1
	end
end

local function find(t: Text, piece: string, offset: number): (number, Span)
	local p = t.pieces[piece]
	local s = if p then span_of(p, offset) else nil
	if s then
		return index_of(t, s), s
	end
	local i = 0
	for _, b in t.blocks do
		for _, x in b.spans do
			i += 1
			if x.piece == piece and offset >= x.offset and offset < x.offset + x.len then
				return i, x
			end
		end
	end
	error("a reference that was checked is missing")
end

local function split(t: Text, i: number, n: number, s: Span): Span
	if n == 0 or n >= s.len then
		return s
	end
	local body = joined(s)
	local tail: Span = {
		piece = s.piece,
		offset = s.offset + n,
		len = s.len - n,
		parts = { string.sub(body, n + 1) },
		dead = s.dead,
		label = 0,
		block = s.block,
	}
	if not s.dead then
		shown(t, s, -tail.len)
	end
	s.parts = { string.sub(body, 1, n) }
	s.len = n
	put(t, i + 1, tail)
	local p = piece_of(t, s.piece)
	local _, at = span_of(p, s.offset)
	table.insert(p.spans, at + 1, tail)
	return tail
end

local function left_of(t: Text, piece: string, offset: number): number
	if piece == "" then
		return 0
	end
	local i, s = find(t, piece, offset)
	split(t, i, offset - s.offset + 1, s)
	return i
end

local function right_of(t: Text, piece: string, offset: number): (number, Span?)
	if piece == "" then
		return t.count + 1, nil
	end
	local i, s = find(t, piece, offset)
	local n = offset - s.offset
	if n > 0 then
		return i + 1, split(t, i, n, s)
	end
	return i, s
end

local function run_of(t: Text, piece: string, offset: number): Run
	local runs = (t.pieces[piece] :: Piece).runs
	local lo, hi = 1, #runs
	while lo < hi do
		local mid = (lo + hi + 1) // 2
		if runs[mid].offset <= offset then
			lo = mid
		else
			hi = mid - 1
		end
	end
	return runs[lo]
end

local function depth_of(t: Text, piece: string, offset: number): number
	if piece == "" then
		return 0
	end
	local r = run_of(t, piece, offset)
	return r.depth + offset - r.offset
end

local steps = 0

local function ancestor(t: Text, piece: string, offset: number, depth: number): (string, number)
	if depth == 0 then
		return "", 0
	end
	local r = run_of(t, piece, offset)
	while r.depth > depth do
		steps += 1
		local j = r.jump
		r = if j and j.depth > depth then j else r.up :: Run
	end
	return r.piece, r.offset + depth - r.depth
end

local function below(t: Text, xp: string, xo: number, ap: string, ao: number): boolean
	if xp == "" then
		return false
	elseif ap == "" then
		return true
	end
	local dx, da = depth_of(t, xp, xo), depth_of(t, ap, ao)
	if dx <= da then
		return false
	end
	local p, o = ancestor(t, xp, xo, da)
	return p == ap and o == ao
end

local function key_less(ap: string, ao: number, bp: string, bo: number): boolean
	return ap < bp or (ap == bp and ao < bo)
end

type Probe = { piece: string, offset: number, depth: number, kpiece: string, koffset: number, right: boolean }

local function probe(t: Text, i: number, q: Probe): boolean
	steps += 1
	local s = span_at(t, i)
	if not below(t, s.piece, s.offset, q.piece, q.offset) then
		return false
	end
	local cp, co = ancestor(t, s.piece, s.offset, q.depth + 1)
	if q.right then
		return key_less(cp, co, q.kpiece, q.koffset)
	end
	return key_less(q.kpiece, q.koffset, cp, co)
end

local function seek_forward(t: Text, i: number, q: Probe): number
	local n = t.count
	if i > n or not probe(t, i, q) then
		return i
	end
	local lo, step = i, 1
	while lo + step <= n and probe(t, lo + step, q) do
		lo += step
		step *= 2
	end
	local hi = math.min(lo + step, n + 1)
	while hi - lo > 1 do
		local mid = (lo + hi) // 2
		if probe(t, mid, q) then
			lo = mid
		else
			hi = mid
		end
	end
	return hi
end

local function seek_back(t: Text, i: number, q: Probe): number
	if i < 1 or not probe(t, i, q) then
		return i
	end
	local hi, step = i, 1
	while hi - step >= 1 and probe(t, hi - step, q) do
		hi -= step
		step *= 2
	end
	local lo = math.max(hi - step, 0)
	while hi - lo > 1 do
		local mid = (lo + hi) // 2
		if probe(t, mid, q) then
			hi = mid
		else
			lo = mid
		end
	end
	return lo
end

local function insert_run(t: Text, id: string, bytes: string, lpiece: string, loffset: number, rpiece: string, roffset: number)
	t.cache = nil
	t.version += 1
	local p = piece_of(t, id)
	local offset = p.count
	p.count += #bytes
	p.rpiece, p.roffset = rpiece, roffset

	local under = below(t, rpiece, roffset, lpiece, loffset)
	local ppiece, poffset = lpiece, loffset
	if under then
		ppiece, poffset = rpiece, roffset
	end
	local chain = not under and ppiece == id and poffset == offset - 1
	if not chain then
		local up = if ppiece ~= "" then run_of(t, ppiece, poffset) else nil
		local run: Run = { piece = id, offset = offset, ppiece = ppiece, poffset = poffset, right = not under, depth = depth_of(t, ppiece, poffset) + 1, hops = 1, up = up, jump = up }
		if up then
			run.hops = up.hops + 1
			local j = up.jump
			if j then
				local jj = j.jump
				if up.hops - j.hops == j.hops - (if jj then jj.hops else 0) then
					run.jump = jj
				end
			end
		end
		table.insert(p.runs, run)
	end

	local q: Probe = { piece = ppiece, offset = poffset, depth = depth_of(t, ppiece, poffset), kpiece = id, koffset = offset, right = not under }
	local at
	if under then
		at = seek_back(t, (right_of(t, ppiece, poffset)) - 1, q) + 1
	else
		at = seek_forward(t, left_of(t, ppiece, poffset) + 1, q)
	end
	if at > 1 and chain then
		local b = span_at(t, at - 1)
		if b.piece == id and b.offset + b.len == offset and not b.dead then
			table.insert(b.parts, bytes)
			b.len += #bytes
			t.visible += #bytes
			shown(t, b, #bytes)
			return
		end
	end
	local made: Span = { piece = id, offset = offset, len = #bytes, parts = { bytes }, dead = false, label = 0, block = nil :: any }
	put(t, at, made)
	t.visible += #bytes
	table.insert(p.spans, made)
end

local function kill(t: Text, piece: string, offset: number, count: number)
	t.cache = nil
	t.version += 1
	while count > 0 do
		local i, at = right_of(t, piece, offset)
		local s = at :: Span
		split(t, i, count, s)
		if not s.dead then
			t.visible -= s.len
			shown(t, s, -s.len)
		end
		s.dead = true
		offset += s.len
		count -= s.len
	end
end

local MOST = 2 ^ 30

local function malformed()
	error(codec.Malformed, 0)
end

local function read_ref(r: codec.Reader, id: string): (string, number)
	local tag = codec.u8(r)
	if tag == 0 then
		return "", 0
	end
	local piece = id
	if tag == 2 then
		piece = codec.take(r, 8)
	elseif tag ~= 1 then
		malformed()
	end
	local offset = codec.varint(r)
	if piece == NOBODY or offset > MOST then
		malformed()
	end
	return piece, offset
end

local function own(piece: string, id: string): boolean
	if piece == id then
		malformed()
	end
	return false
end

local function apply_op(t: Text, id: string, r: codec.Reader): boolean
	local op = codec.u8(r)
	if op == INSERT then
		local lp, lo = read_ref(r, id)
		local rp, ro = read_ref(r, id)
		local bytes = codec.bytes(r)
		if not has(t, lp, lo, 1) then
			return own(lp, id)
		elseif not has(t, rp, ro, 1) then
			return own(rp, id)
		end
		if #bytes > 0 then
			insert_run(t, id, bytes, lp, lo, rp, ro)
		end
	elseif op == EXTEND then
		local bytes = codec.bytes(r)
		local p = piece_of(t, id)
		if p.count == 0 then
			malformed()
		end
		if #bytes > 0 then
			insert_run(t, id, bytes, id, p.count - 1, p.rpiece, p.roffset)
		end
	elseif op == DELETE then
		local fp, fo = read_ref(r, id)
		local count = codec.varint(r)
		if fp == "" or count > MOST then
			malformed()
		end
		if not has(t, fp, fo, count) then
			return own(fp, id)
		end
		kill(t, fp, fo, count)
	else
		malformed()
	end
	return true
end

local function apply_ops(t: Text, id: string, ops: string): (number, boolean)
	local r = codec.reader(ops)
	local done = 0
	while r.pos < r.len do
		local ok, applied: any = pcall(apply_op, t, id, r)
		if not ok then
			if applied ~= codec.Malformed then
				error(applied, 0)
			end
			return done, true
		elseif not applied then
			break
		end
		local p = piece_of(t, id)
		if p.stamp == "" and id ~= t.open then
			p.shown ..= string.sub(ops, done + 1, r.pos)
		end
		p.fed += r.pos - done
		done = r.pos
	end
	return done, false
end

local function retry(t: Text)
	local i = 1
	while i <= #t.waiting do
		local w = t.waiting[i]
		local n, bad = apply_ops(t, w.piece, string.sub(w.rest, w.at + 1))
		w.at += n
		if w.at == #w.rest or bad then
			table.remove(t.waiting, i)
		elseif n == 0 then
			i += 1
		end
		if n > 0 then
			i = 1
		end
	end
end

local function apply_piece(t: Text, name: string, stamp: string, ops: string): Result
	local id = name
	if id == NOBODY then
		return "same"
	end
	if id == t.open then
		return "rebuild"
	end
	local p = t.pieces[id]
	if p and p.stamp == stamp then
		return "same"
	end
	if p and p.stamp ~= "" then
		if stamp < p.stamp then
			return "rebuild"
		end
		id = string.sub(stamp, 9)
		if id == NOBODY then
			return "same"
		end
		if id == t.open then
			return "rebuild"
		end
		if t.pieces[id] then
			return "same"
		end
	end
	local piece = piece_of(t, id)
	if piece.fed > #ops or piece.shown ~= string.sub(ops, 1, piece.fed) then
		return "rebuild"
	end
	piece.shown = ""
	piece.stamp = stamp
	local fed = piece.fed
	local n, bad = apply_ops(t, id, string.sub(ops, fed + 1))
	local at = fed + n
	if at < #ops and not bad then
		table.insert(t.waiting, { piece = id, rest = string.sub(ops, at + 1), at = 0 })
	end
	retry(t)
	for _, w in t.waiting do
		if w.piece == id then
			return "waiting"
		end
	end
	return "changed"
end

function text.apply(t: Text, kind: number, stamp: string, body: string): Result
	if stamp <= t.base then
		return "same"
	end
	if kind == 3 then
		if next(t.pieces) ~= nil then
			return "rebuild"
		end
		t.base = stamp
		local id = string.sub(stamp, 9)
		if id == NOBODY then
			id = string.rep("\0", 7) .. "\1"
		end
		piece_of(t, id).stamp = stamp
		if #body > 0 then
			insert_run(t, id, body, "", 0, "", 0)
		end
		return "changed"
	elseif kind == 4 then
		if #body < 8 then
			return "same"
		end
		return apply_piece(t, string.sub(body, 1, 8), stamp, string.sub(body, 9))
	elseif kind == 5 then
		if #body < 4 then
			return "same"
		end
		local r = codec.reader(body)
		local n: number = string.unpack(">I4", body) :: any
		if n == 0 or 4 + n * 16 > #body then
			return "same"
		end
		local last = string.sub(body, 5 + (n - 1) * 16, 4 + n * 16)
		r.pos = 4 + n * 16
		local out: Result = "same"
		while r.pos < r.len do
			if r.pos + 24 > r.len then
				break
			end
			local inner = codec.take(r, 16)
			local id = codec.take(r, 8)
			local fine, ops = pcall(codec.bytes, r)
			if not fine then
				break
			end
			if inner > t.base and inner <= last then
				local result = apply_piece(t, id, inner, ops)
				if result == "rebuild" then
					return "rebuild"
				elseif result == "changed" or (result == "waiting" and out == "same") then
					out = result
				end
			end
		end
		return out
	end
	return "same"
end

function text.live(t: Text, piece: string, offset: number, bytes: string): Result
	local p = t.pieces[piece]
	local fed = if p then p.fed else 0
	if (p and p.stamp ~= "") or piece == t.open or piece == NOBODY or offset > fed or offset + #bytes <= fed then
		return "same"
	end
	if apply_ops(t, piece, string.sub(bytes, fed - offset + 1)) == 0 then
		return "same"
	end
	retry(t)
	return "changed"
end

function text.provisional(t: Text): boolean
	for id, p in t.pieces do
		if p.stamp == "" and id ~= t.open and p.fed > 0 then
			return true
		end
	end
	return false
end

function text.read(t: Text): string
	if t.cache then
		return t.cache
	end
	local live = 0
	for _, b in t.blocks do
		if b.visible > 0 then
			for _, s in b.spans do
				if not s.dead then
					live += 1
				end
			end
		end
	end
	local whole: string
	if live <= 6 then
		local a, b, c, d, e, f = "", "", "", "", "", ""
		local n = 0
		for _, block in t.blocks do
			if block.visible > 0 then
				for _, s in block.spans do
					if not s.dead then
						n += 1
						local parts = s.parts
						local j = if #parts == 1 then parts[1] else joined(s)
						if n == 1 then
							a = j
						elseif n == 2 then
							b = j
						elseif n == 3 then
							c = j
						elseif n == 4 then
							d = j
						elseif n == 5 then
							e = j
						else
							f = j
						end
					end
				end
			end
		end
		whole = if n <= 1 then a
			elseif n == 2 then a .. b
			elseif n == 3 then a .. b .. c
			elseif n == 4 then a .. b .. c .. d
			elseif n == 5 then a .. b .. c .. d .. e
			else a .. b .. c .. d .. e .. f
	else
		local out = table.create(live)
		local n = 0
		for _, block in t.blocks do
			if block.visible > 0 then
				for _, s in block.spans do
					if not s.dead then
						n += 1
						local parts = s.parts
						out[n] = if #parts == 1 then parts[1] else joined(s)
					end
				end
			end
		end
		whole = table.concat(out)
	end
	t.cache = whole
	return whole
end

function text.len(t: Text): number
	return t.visible
end

local function begin(t: Text, fresh: () -> string)
	if t.open == "" then
		t.open = fresh()
		piece_of(t, t.open)
	end
end

local function put_ref(w: codec.Writer, id: string, piece: string, offset: number)
	if piece == "" then
		codec.put_u8(w, 0)
	elseif piece == id then
		codec.put_u8(w, 1)
		codec.put_varint(w, offset)
	else
		codec.put_u8(w, 2)
		codec.put(w, piece)
		codec.put_varint(w, offset)
	end
end

local function record(t: Text, w: codec.Writer)
	local s = codec.string(w)
	table.insert(t.ops, s)
	t.size += #s
end

local function typed(t: Text, bytes: string, lp: string, lo: number, rp: string, ro: number)
	local id = t.open
	local p = piece_of(t, id)
	local w = codec.writer()
	if p.count > 0 and lp == id and lo == p.count - 1 and rp == p.rpiece and ro == p.roffset then
		codec.put_u8(w, EXTEND)
	else
		codec.put_u8(w, INSERT)
		put_ref(w, id, lp, lo)
		put_ref(w, id, rp, ro)
	end
	codec.put_bytes(w, bytes)
	record(t, w)
	insert_run(t, id, bytes, lp, lo, rp, ro)
end

local function deleted(t: Text, s: Span)
	local w = codec.writer()
	codec.put_u8(w, DELETE)
	put_ref(w, t.open, s.piece, s.offset)
	codec.put_varint(w, s.len)
	record(t, w)
end

function text.insert(t: Text, pos: number, bytes: string, fresh: () -> string)
	if bytes == "" then
		return
	end
	begin(t, fresh)
	local lp, lo, rp, ro = "", 0, "", 0
	local i = 1
	if pos > 0 then
		local before, s
		i, before, s = seek(t, pos)
		if s then
			split(t, i, pos - before, s)
			lp, lo = s.piece, s.offset + s.len - 1
			i += 1
		end
	end
	if i <= t.count then
		local s = span_at(t, i)
		rp, ro = s.piece, s.offset
	end
	typed(t, bytes, lp, lo, rp, ro)
end

local DELETE_MOST = 1 + 1 + 8 + 5 + 5
function text.delete(t: Text, pos: number, count: number, fresh: () -> string, most: number?): number
	if count <= 0 then
		return 0
	end
	begin(t, fresh)
	t.cache = nil
	t.version += 1
	local i, before, first = seek(t, pos + 1)
	if first then
		pos -= before
	end
	while i <= t.count and count > 0 do
		local s = if first then first else span_at(t, i)
		first = nil
		if s.dead then
			i += 1
		elseif pos >= s.len then
			pos -= s.len
			i += 1
		elseif pos > 0 then
			first = split(t, i, pos, s)
			pos = 0
			i += 1
		else
			if most and t.size + DELETE_MOST > most then
				return count
			end
			split(t, i, count, s)
			s.dead = true
			t.visible -= s.len
			shown(t, s, -s.len)
			deleted(t, s)
			count -= s.len
			i += 1
		end
	end
	return 0
end

local function eid(piece: string, offset: number): string
	return piece .. string.pack(">I4", offset)
end

local function uneid(id: string): (string, number)
	return string.sub(id, 1, 8), (string.unpack(">I4", id, 9) :: any) :: number
end

function text.ids(t: Text): { string }
	local out = {}
	for _, b in t.blocks do
		for _, s in b.spans do
			if not s.dead then
				for k = 0, s.len - 1 do
					table.insert(out, eid(s.piece, s.offset + k))
				end
			end
		end
	end
	return out
end

function text.order(t: Text): { [string]: number }
	local out = {}
	local n = 0
	for _, b in t.blocks do
		for _, s in b.spans do
			for k = 0, s.len - 1 do
				n += 1
				out[eid(s.piece, s.offset + k)] = n
			end
		end
	end
	return out
end

function text.after(t: Text, after: string, bytes: string, fresh: () -> string): string
	if bytes == "" then
		return ""
	end
	begin(t, fresh)
	local lp, lo = "", 0
	local i = 1
	if after ~= "" then
		lp, lo = uneid(after)
		i = left_of(t, lp, lo) + 1
	end
	local rp, ro = "", 0
	if i <= t.count then
		local s = span_at(t, i)
		rp, ro = s.piece, s.offset
	end
	local id = t.open
	local first = piece_of(t, id).count
	typed(t, bytes, lp, lo, rp, ro)
	return eid(id, first)
end

function text.remove(t: Text, id: string, count: number, fresh: () -> string)
	begin(t, fresh)
	t.cache = nil
	t.version += 1
	local piece, offset = uneid(id)
	while count > 0 do
		local i, at = right_of(t, piece, offset)
		local s = at :: Span
		split(t, i, count, s)
		if not s.dead then
			s.dead = true
			t.visible -= s.len
			shown(t, s, -s.len)
			deleted(t, s)
		end
		offset += s.len
		count -= s.len
	end
end

function text.position(t: Text, id: string): (number?, number)
	local piece, offset = uneid(id)
	local p = t.pieces[piece]
	if not p then
		return nil, 0
	end
	local s = span_of(p, offset)
	if not s then
		return nil, 0
	end
	return s.label, offset
end

function text.ordinals(t: Text): ((id: string) -> number?, number)
	local start: { [Span]: number } = {}
	local n = 0
	for _, b in t.blocks do
		for _, s in b.spans do
			start[s] = n - s.offset
			n += s.len
		end
	end
	return function(id: string): number?
		local piece, offset = uneid(id)
		local p = t.pieces[piece]
		local s = if p then span_of(p, offset) else nil
		return if s then start[s] + offset + 1 else nil
	end, n
end

function text.standing(t: Text, id: string): boolean
	local piece, offset = uneid(id)
	local p = t.pieces[piece]
	local s = if p then span_of(p, offset) else nil
	return s ~= nil and not s.dead
end

function text.has(t: Text, id: string): boolean
	local piece, offset = uneid(id)
	return has(t, piece, offset, 1)
end

function text.flush(t: Text): (string, number, string)
	local ops = if #t.ops > 1 then table.concat(t.ops) else (t.ops[1] or "")
	t.ops = { ops }
	local from = t.flushed
	t.flushed = #ops
	return t.open, from, string.sub(ops, from + 1)
end

function text.close(t: Text, stamp: string): string?
	if t.open == "" then
		return nil
	end
	local body = table.concat(t.ops)
	local p = piece_of(t, t.open)
	p.stamp = stamp
	p.fed = #body
	local out = t.open .. body
	t.open = ""
	t.ops = {}
	t.size = 0
	t.flushed = 0
	return out
end

function text.steps(): number
	return steps
end

return table.freeze(text)
