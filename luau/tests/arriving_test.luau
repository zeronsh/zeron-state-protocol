--!strict
-- What test_mirror waits by (arriving.luau), held to what it is for, with waits that are counted and take no time.

local arriving = require("./arriving")

local function run(at: (poll: number) -> (number, boolean)): (boolean, number)
	local poll = 0
	local came = arriving(function()
		local _, done = at(poll)
		return done
	end, function()
		return (at(poll))
	end, function()
		poll += 1
	end, 500)
	return came, poll
end

-- As test_mirror's document of thousands came on a busy Mac, and as on CI's (runs 46141164068, 46143108339): a writer's 41 writes acknowledged
-- over the first 100 waits, nothing more for 100, then the other's rows some 260 at a time, every 45 waits, all of them
-- only after 515. Waited for 500 waits from the first, as it was, it failed; it was never stuck.
local came, polls = run(function(poll: number): (number, boolean)
	local acked = math.min(41, poll * 41 // 100)
	local rows = if poll < 200 then 0 else math.min(2000, 260 * (1 + (poll - 200) // 45))
	return rows + acked, rows == 2000
end)
assert(came and polls > 500, `what goes on coming is waited for until it is all there: {came} after {polls}`)

-- Stuck part of the way: given up on 500 waits after the last that came, as soon as `eventually` would have.
came, polls = run(function(poll: number): (number, boolean)
	return math.min(poll, 300), false
end)
assert(not came and polls == 300 + 500, `what stops coming is given up on 500 waits after it stopped: {came} after {polls}`)

-- Nothing at all: as `eventually`.
came, polls = run(function(): (number, boolean)
	return 0, false
end)
assert(not came and polls == 500, `nothing at all is given up on after 500 waits: {came} after {polls}`)

-- What goes back and forth is no nearer: only more than ever before is.
came, polls = run(function(poll: number): (number, boolean)
	return poll % 2, false
end)
assert(not came and polls == 501, `what only goes back and forth is given up on: {came} after {polls}`)

-- And what is there already is not waited for.
came, polls = run(function(): (number, boolean)
	return 2000, true
end)
assert(came and polls == 0, `what is there is not waited for: {polls}`)

print("ok")
