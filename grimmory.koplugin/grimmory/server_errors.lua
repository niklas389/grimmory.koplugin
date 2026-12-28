--[[
What an error answered by the Grimmory server means.
--]]

local ServerErrors = {}

--- Whether Grimmory says it does not have the book ("Book not found with
--- ID: 5", "Book not found for hash ...").  By its text, not the status
--- 404 alone: a reverse proxy answers 404 as well while Grimmory restarts,
--- and then nothing must be given up.
---@param message any
function ServerErrors.isBookNotFound(message)
    return type(message) == "string" and message:lower():find("book not found", 1, true) ~= nil
end

-- Not reached, not logged in, or the server / a proxy is busy or down
local TEMPORARY_CODES = { [0] = true, [401] = true, [403] = true, [408] = true, [429] = true,
    [502] = true, [503] = true, [504] = true }

--- Whether the same request may work later (the server did not decide on it)
---@param code number | nil HTTP status, 0 without an answer
function ServerErrors.isTemporary(code)
    return code == nil or TEMPORARY_CODES[code] == true
end

return ServerErrors
