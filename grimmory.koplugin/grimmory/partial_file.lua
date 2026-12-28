--[[
Book files being downloaded: under another name until they are complete, so
that a download that is stopped never looks like the book.
--]]

local util = require("util")

local PartialFile = {
    SUFFIX = ".grimmory-part",
}

-- Seconds after which an incomplete download is a leftover, not a running
-- one (e.g. from the library browser)
local MAX_AGE = 60 * 60

---@param path string
---@return boolean
function PartialFile.isPartial(path)
    return path:sub(-#PartialFile.SUFFIX) == PartialFile.SUFFIX
end

--- Remove an incomplete download that nothing is working on any more
function PartialFile.removeStale(path)
    local modified = require("libs/libkoreader-lfs").attributes(path, "modification")
    if PartialFile.isPartial(path) and modified and os.time() - modified > MAX_AGE then
        util.removeFile(path)
    end
end

return PartialFile
