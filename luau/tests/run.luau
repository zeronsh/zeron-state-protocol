--!strict

local process = require("@lune/process")
local stdio = require("@lune/stdio")

return function(body: () -> ())
	local ok, why = xpcall(body, debug.traceback :: any)
	if not ok then
		stdio.ewrite("failed: " .. tostring(why) .. "\n")
		process.exit(1)
	end
end
