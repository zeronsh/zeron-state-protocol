--!strict

local arriving = require("./arriving")

if require("@lune/process").env.ZSP_FAIL then
	error("failing, as ZSP_FAIL asks")
end

local BOUND = 20_000

local function run(at: (poll: number) -> (number, boolean), most: number?): (boolean, number)
	local poll = 0
	local came = arriving(function()
		local _, done = at(poll)
		return done
	end, function()
		return (at(poll))
	end, function()
		poll += 1
		if poll > BOUND then
			error(`still waiting after {BOUND} waits: the rule gives up on nothing`, 0)
		end
	end, 500, most or 10_000)
	return came, poll
end

local came, polls = run(function(poll: number): (number, boolean)
	local acked = math.min(41, poll * 41 // 100)
	local rows = if poll < 200 then 0 else math.min(2000, 260 * (1 + (poll - 200) // 45))
	return rows + acked, rows == 2000
end, 2 * (2000 + 41))
assert(came and polls > 500, `what goes on coming is waited for until it is all there: {came} after {polls}`)

came, polls = run(function(poll: number): (number, boolean)
	return math.min(poll, 300), false
end)
assert(not came and polls == 300 + 500, `what stops coming is given up on 500 waits after it stopped: {came} after {polls}`)

came, polls = run(function(): (number, boolean)
	return 0, false
end)
assert(not came and polls == 500, `nothing at all is given up on after 500 waits: {came} after {polls}`)

came, polls = run(function(poll: number): (number, boolean)
	return poll % 2, false
end)
assert(not came and polls == 501, `what only goes back and forth is given up on: {came} after {polls}`)

came, polls = run(function(poll: number): (number, boolean)
	return poll // 400, false
end, 4082)
assert(not came and polls == 4082, `a trickle is given up on after as many waits as it may have in all: {came} after {polls}`)

came, polls = run(function(): (number, boolean)
	return 2000, true
end)
assert(came and polls == 0, `what is there is not waited for: {polls}`)

print("ok")
