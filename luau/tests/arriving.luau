--!strict
-- Waiting for what comes a piece at a time, as a document of thousands does from another device: through two nodes and a
-- relay, each taking it in as its turn on the machine comes. Nothing promises how soon all of it is there; what is
-- promised is that it goes on coming until it is. So what is waited for is given up on only once nothing more of it has
-- come for `polls` waits in a row: the same while as `eventually` gives anything, but counted from the last that came,
-- not from the first wait. Something stuck is caught as soon as it ever was; something slow, on a busy machine, is not
-- taken for stuck.
--
-- `done` says whether all of it is there; `progress`, a number that grows as more of it comes, by any measure of it: what
-- a reader holds, and what a writer has had acknowledged. Returns whether it all came, and what `progress` last said.

return function(done: () -> boolean, progress: () -> number, wait: () -> (), polls: number): (boolean, number)
	local most = -math.huge
	local still = 0
	while true do
		local p = progress()
		if done() then
			return true, p
		end
		if p > most then
			most, still = p, 0
		else
			still += 1
			if still >= polls then
				return false, p
			end
		end
		wait()
	end
end
