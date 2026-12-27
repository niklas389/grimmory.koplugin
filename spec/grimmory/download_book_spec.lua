local assert = require 'luassert'

package.path = "grimmory.koplugin/?.lua;" .. package.path

local quiet = function() end
local fake_logger = { err = quiet, warn = quiet, info = quiet, dbg = quiet }

-- Fakes, also replacing what other spec files loaded
local FAKES = {
    ["grimmory/logger"] = { new = function() return fake_logger end },
    ["gettext"] = function(text) return text end,
    ["datastorage"] = { getSettingsDir = function() return "/tmp" end },
    ["random"] = { uuid = function() return "device-uuid" end },
    ["device"] = { model = "Test" },
    ["readcollection"] = {},
    ["ffi/MD5"] = {},
    ["util"] = {},
    ["ssl.https"] = { request = function() error("no https in this spec") end },
    ["json"] = { encode = function() return "{}" end, decode = function() return {} end },
    ["socket"] = { gettime = function() return 0 end },
    ["socket.url"] = { escape = function(text) return text end },
    ["grimmory/plugin_metadata"] = {
        getVersion = function() return "test" end,
        getRepository = function() return "test/repo" end,
    },
    ["grimmory/datetime"] = {},
}

local stored_settings
local respond

local function load_modules()
    for name, fake in pairs(FAKES) do
        package.loaded[name] = fake
    end
    package.loaded["luasettings"] = {
        open = function()
            return {
                readSetting = function(_, key) return stored_settings[key] end,
                saveSetting = function(_, key, value) stored_settings[key] = value end,
                flush = function() end,
            }
        end,
    }
    package.loaded["grimmory/http_client"] = {
        request = function(request)
            return respond(request)
        end,
    }
    package.loaded["ltn12"] = {
        source = { string = function() return nil end },
        sink = {
            table = function() return nil end,
            file = function(handle)
                return function(chunk)
                    if chunk then
                        return handle:write(chunk) and 1
                    end
                    handle:close()
                    return 1
                end
            end,
        },
    }
    package.loaded["grimmory/settings"] = nil
    package.loaded["grimmory/grimmory_api"] = nil
    package.loaded["grimmory/partial_file"] = nil

    return require("grimmory/settings"), require("grimmory/grimmory_api")
end

local function read(path)
    local file = io.open(path, "rb")
    if not file then
        return nil
    end
    local content = file:read("*a")
    file:close()
    return content
end

describe("Downloading a book", function()
    local api, path

    before_each(function()
        stored_settings = {}
        local GrimmorySettings, GrimmoryAPI = load_modules()
        api = GrimmoryAPI:new({ settings = GrimmorySettings:new() })
        api.getUri = function(_, request_path) return "https://server" .. request_path end
        api.getToken = function() return true, "access", "refresh", 3600 end
        path = os.tmpname()
        os.remove(path)
    end)

    after_each(function()
        os.remove(path)
        os.remove(path .. ".grimmory-part")
    end)

    teardown(function()
        for name in pairs(FAKES) do
            package.loaded[name] = nil
        end
        for _, name in ipairs({ "luasettings", "ltn12", "grimmory/http_client", "grimmory/settings",
            "grimmory/grimmory_api", "grimmory/partial_file" }) do
            package.loaded[name] = nil
        end
    end)

    it("gives the file its name once it is complete", function()
        local during
        respond = function(request)
            request.sink("first ")
            during = read(path)
            request.sink("second")
            request.sink(nil)
            return 1, 200, {}
        end

        assert.is_true(api:downloadBook(5, path))
        assert.is_nil(during)
        assert.are.equal("first second", read(path))
        assert.is_nil(read(path .. ".grimmory-part"))
    end)

    it("leaves nothing behind when it fails, and an existing file as it was", function()
        local file = io.open(path, "wb")
        file:write("the book")
        file:close()
        respond = function(request)
            request.sink("half")
            return nil, "closed"
        end

        assert.is_false((api:downloadBook(5, path)))
        assert.are.equal("the book", read(path))
        assert.is_nil(read(path .. ".grimmory-part"))
    end)
end)
