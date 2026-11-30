--!strict
-- A client's writes refused by a real node, its right to write having ended as they were on their way to it, over a real
-- socket: lune run refused <address> <token> <zspd> <owner's directory> <the node's key> <scope>
--
-- What the client sends is held on the way, said by the client and not yet come to the node, while the owner takes the
-- node's right to write away and the node hears of it: so the node has the new roster before it takes them, as it would
-- if it were held up, by a busy machine, as they came. Then they come to it (refused, in its Ack), or the pipe breaks
-- with them still on the way (Uncertain, as the client cannot tell whether they came). Either way the client never says
-- they are durable, and what it shows comes to be what the node holds.

local datetime = require("@lune/datetime")
local net = require("@lune/net")
local process = require("@lune/process")
local task = require("@lune/task")

local zsp = require("../zsp")

local Item = { title = zsp.string(16) }

local function random(n: number): string
	local b = buffer.create(n)
	for i = 0, n - 1 do
		buffer.writeu8(b, i, math.random(0, 255))
	end
	return buffer.tostring(b)
end

math.randomseed(os.time())
local failures = 0
local function guarded(f: any): any
	return function(...)
		local ok, why = xpcall(f, debug.traceback :: any, ...)
		if not ok then
			failures += 1
			print("error: " .. tostring(why))
		end
	end
end

local function eventually(what: string, f: () -> boolean)
	for _ = 1, 1000 do
		if f() then
			return
		end
		task.wait(0.01)
	end
	print("never: " .. what, debug.info(2, "l"))
	process.exit(1)
end

-- A failure, said, and the end of the test: the client's sockets would keep it waiting otherwise.
local function check(ok: any, why: string)
	if not ok then
		print("FAIL " .. why, debug.info(2, "l"))
		process.exit(1)
	end
end

local args = process.args
local address, token, zspd, owner, key, scope = args[1], args[2], args[3], args[4], args[5], tonumber(args[6]) :: number

-- What the client says is said a frame at a time, each a message of its own, with a turn between, as frames that come apart
-- over a network may: the node takes each in as it comes, and may answer between them.
local queue: { buffer } = {}
local sending = false
local function apart(s: any, data: buffer)
	local at, size = 0, buffer.len(data)
	while at < size do
		local n, shift, p = 0, 0, at
		while buffer.readu8(data, p) >= 128 do
			n += bit32.band(buffer.readu8(data, p), 127) * 2 ^ shift
			shift += 7
			p += 1
		end
		n += buffer.readu8(data, p) * 2 ^ shift
		p += 1
		local frame = buffer.create(p + n - at)
		buffer.copy(frame, 0, data, at, p + n - at)
		table.insert(queue, frame)
		at = p + n
	end
	if sending then
		return
	end
	sending = true
	task.spawn(function()
		while #queue > 0 do
			pcall(s.send, s, table.remove(queue, 1), true)
			task.wait()
		end
		sending = false
	end)
end

-- What the client says is held while `holding`, as if on its way, and said once let go of, or dropped with the pipe.
local held: { buffer } = {}
local holding = false
local socket: any = nil
local host: any = {
	credential = token,
	linger = 0.2,
	now = function(): number
		return datetime.now().unixTimestampMillis / 1000
	end,
	random = random,
	defer = function(f: () -> ())
		task.defer(guarded(f))
	end,
	after = function(seconds: number, f: () -> ())
		local thread = task.delay(seconds, guarded(f))
		return function()
			pcall(task.cancel, thread)
		end
	end,
	connect = function(receive: (any) -> (), closed: () -> ())
		local ok, s = pcall(net.socket, "ws://" .. address)
		if not ok then
			return nil
		end
		socket = s
		task.spawn(guarded(function()
			while true do
				local message = s:next()
				if message == nil then
					closed()
					return
				end
				receive(message)
			end
		end))
		return {
			send = function(data: buffer)
				if holding then
					table.insert(held, data)
				else
					apart(s, data)
				end
			end,
			close = function()
				s:close()
			end,
		}
	end,
}

local function admit(...: string)
	local r = process.exec(zspd, { "admit", owner, key, tostring(scope), ... })
	check(r.ok, `zspd admit: {r.stderr}`)
end

local client = zsp.connect(host)
eventually("it may write", function()
	return client.ready and client:may(scope, "write")
end)
local r1, r2, r3 = "", "", ""
local written = false
client:write(scope, function(change)
	r1 = change.insert(Item, "x", 1, { title = "real-1" })
	r2 = change.insert(Item, "x", 2, { title = "alive-2" })
	r3 = change.insert(Item, "y", 1, { title = "real-3" }) -- in no window: held only by the question
end, function()
	written = true
end)
eventually("what is real is durable", function()
	return written
end)
local shown = ""
client:window({ scope = scope, list = "x", table = Item }, function(st)
	local titles = {}
	for _, row in st.rows do
		table.insert(titles, tostring(row.title))
	end
	shown = table.concat(titles, ",")
end)
-- And asked, as a question holds them: told afresh as the node has them, under another number, rather than taken by the
-- node to be held as they were shown.
-- Two questions that show the same row, each ended before either is asked again: else the node, which sends a row whole
-- only to a question none other still asked shows, would send it to neither.
local answers = { "", "" }
local answered = ""
for q = 1, 2 do
	client:ask({ scope = scope, table = Item, where = zsp.where.in_list("y"), limit = 10 + q }, function(a)
		if a.status ~= "ready" then
			return
		end
		local titles = {}
		for _, row in a.rows do
			table.insert(titles, tostring(row.title))
		end
		table.sort(titles)
		answers[q] = table.concat(titles, ",")
		answered = table.concat(answers, "|")
	end)
end
eventually("it is shown", function()
	return shown == "real-1,alive-2" and answered == "real-3|real-3"
end)

for _, how in { "refused in the Ack", "Uncertain as the pipe breaks" } do
	holding = true
	local durable = false
	client:write(scope, function(change)
		change.set(r1, Item, { title = "GHOST-MUTATION" })
		change.insert(Item, "x", 3, { title = "PHANTOM-INSERT" })
		change.delete(r2)
		change.set(r3, Item, { title = "GHOST-3" })
	end, function()
		durable = true
	end)
	eventually(`{how}: it is said, and on its way`, function()
		return #held > 0
	end)
	check(shown == "GHOST-MUTATION,PHANTOM-INSERT", `{how}: not shown as written: {shown}`)
	eventually(`{how}: answered as written`, function()
		return answered == "GHOST-3|GHOST-3"
	end)
	admit("read") -- the node's right to write there taken away, as what it was sent is on its way
	eventually(`{how}: the node has heard`, function()
		return not client:may(scope, "write")
	end)
	holding = false
	if how == "refused in the Ack" then
		for _, data in held do
			socket:send(data, true)
		end
	else
		socket:close() -- and what was on its way with it
	end
	table.clear(held)
	eventually(`{how}: shown as the node has it, not {shown}`, function()
		return shown == "real-1,alive-2"
	end)
	eventually(`{how}: answered as the node has it, not {answered}`, function()
		return answered == "real-3|real-3"
	end)
	local ok, why = client:flushed(5)
	check(not ok and not durable, `{how}: what the node never took was said to be durable`)
	if how == "refused in the Ack" then
		check(not zsp.uncertain(why) and string.find(why :: string, "no longer write", 1, true), `{how}: {why}`)
	else
		check(zsp.uncertain(why), `{how}: what may or may not have come was said to have failed: {why}`)
	end
	admit() -- and given back, for the next
	eventually(`{how}: it may write again`, function()
		return client.ready and client:may(scope, "write")
	end)
end

client:close()
task.wait(0.2)
if failures > 0 then
	process.exit(1)
end
print("ok")
process.exit(0)
