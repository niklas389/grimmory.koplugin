local assert = require 'luassert'

package.path = "grimmory.koplugin/?.lua;" .. package.path

local ServerErrors = require("grimmory/server_errors")

describe("Server errors", function()
    it("knows a missing book by what Grimmory says, not by the status", function()
        assert.is_true(ServerErrors.isBookNotFound("Book not found with ID: 5"))
        assert.is_true(ServerErrors.isBookNotFound("Book not found for hash abc"))
        assert.is_false(ServerErrors.isBookNotFound("404 page not found"))
        assert.is_false(ServerErrors.isBookNotFound({ status = 404 }))
        assert.is_false(ServerErrors.isBookNotFound(nil))
    end)

    it("knows which failures may pass", function()
        for _, code in ipairs({ 0, 401, 403, 429, 502, 503, 504 }) do
            assert.is_true(ServerErrors.isTemporary(code))
        end
        assert.is_true(ServerErrors.isTemporary(nil))
        assert.is_false(ServerErrors.isTemporary(404))
        assert.is_false(ServerErrors.isTemporary(500))
    end)
end)
