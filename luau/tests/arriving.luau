--!strict

return function(done: () -> boolean, progress: () -> number, wait: () -> (), polls: number, most: number): (boolean, number)
	local best = -math.huge
	local still = 0
	local waited = 0
	while true do
		local p = progress()
		if done() then
			return true, p
		end
		if p > best then
			best, still = p, 0
		else
			still += 1
			if still >= polls then
				return false, p
			end
		end
		if waited >= most then
			return false, p
		end
		wait()
		waited += 1
	end
end
