local assert = require 'luassert'

package.path = "grimmory.koplugin/?.lua;" .. package.path

-- The clean up at the end of the book pull (which may delete files), shelf
-- collections, and failures of a sync.

local quiet = function() end

local files -- path -> age in seconds
local collections

local FAKES = {
    ["grimmory/logger"] = { new = function() return { err = quiet, warn = quiet, info = quiet, dbg = quiet } end },
    ["gettext"] = function(text) return text end,
    ["ffi/MD5"] = {},
    ["grimmory/fingerprint"] = { partialMD5 = function(path) return path end },
    ["libs/libkoreader-lfs"] = {
        attributes = function(path) return files[path] and os.time() - files[path] end,
    },
    ["util"] = {
        makePath = function() return true end,
        fileExists = function(path) return files[path] ~= nil end,
        removeFile = function(path) files[path] = nil return true end,
        findFiles = function(_, callback)
            local paths = {}
            for path in pairs(files) do
                table.insert(paths, path)
            end
            for _, path in ipairs(paths) do
                callback(path)
            end
        end,
    },
}

local TESTED = {
    "grimmory/synchronize", "grimmory/sync/push", "grimmory/sync/books", "grimmory/sync/shelves",
    "grimmory/sync/smart", "grimmory/partial_file",
}

describe("Synchronizing", function()
    local sync, server_books, server_total, ui

    before_each(function()
        collections = { coll = { favorites = {} }, coll_settings = { favorites = {} } }
        package.loaded["readcollection"] = {
            default_collection_name = "favorites",
            coll = collections.coll,
            coll_settings = collections.coll_settings,
            write = quiet,
            removeItem = quiet,
            getOrderedCollection = function() return {} end,
            addCollection = function(self, name)
                self.coll[name], self.coll_settings[name] = {}, {}
            end,
            renameCollection = function(self, old, new)
                self.coll[new], self.coll_settings[new] = self.coll[old], self.coll_settings[old]
                self.coll[old], self.coll_settings[old] = nil, nil
            end,
            removeCollection = function(self, name)
                self.coll[name], self.coll_settings[name] = nil, nil
            end,
        }
        for name, fake in pairs(FAKES) do
            package.loaded[name] = fake
        end
        for _, name in ipairs(TESTED) do
            package.loaded[name] = nil
        end

        files = { ["/b/1.epub"] = 0, ["/b/2.epub"] = 0 }
        server_books = { { id = 1, primary_file = { filename = "1.epub" }, metadata = {} } }
        server_total = 1
        ui = {}

        sync = require("grimmory/synchronize"):new({
            settings = {
                getDownloadsBooks = function() return true end,
                getDownloadDirectory = function() return "/b" end,
                getDownloadEverything = function() return true end,
                getDownloadRemoveBooks = function() return true end,
                getSyncBookInfo = function() return false end,
                getSyncReadingProgress = function() return false end,
                getSyncReadingSessions = function() return true end,
                getSyncShelves = function() return true end,
                getSyncRetainEmptyShelves = function() return false end,
                isKeptBook = function() return false end,
            },
            repository = {
                upsertBook = quiet,
                findBooksByGrimmoryId = function(_, id)
                    local path = "/b/" .. id .. ".epub"
                    return true, { { id = id, book_path = path, book_md5 = path } }
                end,
                findBookByFile = function(_, path)
                    local id = tonumber(path:match("(%d+)%.epub$"))
                    return true, id, id
                end,
                getBooksPendingSync = function() return { 1, 2 } end,
            },
            doc_metadata = { purge = quiet },
            reading_progress_manager = { ui = ui },
            api = {
                getBooks = function()
                    local index = 0
                    return function()
                        index = index + 1
                        return server_books[index], index, server_total
                    end
                end,
            },
        })
    end)

    teardown(function()
        for name in pairs(FAKES) do
            package.loaded[name] = nil
        end
        package.loaded["readcollection"] = nil
        for _, name in ipairs(TESTED) do
            package.loaded[name] = nil
        end
    end)

    it("removes a book gone from Grimmory", function()
        sync:pullBooks(quiet)
        assert.is_not_nil(files["/b/1.epub"])
        assert.is_nil(files["/b/2.epub"])
    end)

    it("does not remove the book being read", function()
        ui.document = { file = "/b/2.epub" }
        sync:pullBooks(quiet)
        assert.is_not_nil(files["/b/2.epub"])
    end)

    it("removes nothing when the book list is incomplete or empty", function()
        server_total = 2
        sync:pullBooks(quiet)
        assert.is_not_nil(files["/b/2.epub"])

        server_books, server_total = {}, 0
        sync:pullBooks(quiet)
        assert.is_not_nil(files["/b/1.epub"])
        assert.is_not_nil(files["/b/2.epub"])
    end)

    it("removes what stopped downloads left behind, not a running one", function()
        files["/b/3.epub.grimmory-part"] = 7200
        files["/b/4.epub.grimmory-part"] = 5
        sync:pullBooks(quiet)
        assert.is_nil(files["/b/3.epub.grimmory-part"])
        assert.is_not_nil(files["/b/4.epub.grimmory-part"])
    end)

    it("uses a file that changed on the device instead of downloading it again", function()
        sync.repository.findBooksByGrimmoryId = function()
            return true, { { id = 1, book_path = "/b/1.epub", book_md5 = "before" } }
        end
        assert.are.equal("/b/1.epub", sync:getBookDownloadPath(server_books[1]))
    end)

    it("does not overwrite another collection when a shelf is renamed", function()
        collections.coll["Old"], collections.coll_settings["Old"] = {}, { connectorId = 7 }
        collections.coll["Mine"], collections.coll_settings["Mine"] = { "book" }, {}
        sync.api.getShelves = function() return true, { { id = 7, name = "Mine" } } end

        sync:synchronizeShelves(quiet)

        assert.are.same({ "book" }, collections.coll["Mine"])
        assert.is_not_nil(collections.coll["Old"])
    end)

    it("keeps KOReader's favorites", function()
        collections.coll_settings.favorites.connectorId = 7
        sync.api.getShelves = function() return true, { { id = 7, name = "Best" } } end

        sync:synchronizeShelves(quiet)
        sync:removeEmptyShelves(quiet)

        assert.is_not_nil(collections.coll.favorites)
    end)

    it("reports a book whose progress could not be sent, and goes on", function()
        local pushed, states = {}, {}
        sync.pushBookMetadata = function(_, book_id)
            table.insert(pushed, book_id)
            if book_id == 1 then
                error("broken")
            end
        end

        sync:pushAllPendingBookMetadata(function(event) table.insert(states, event.state) end)

        assert.are.same({ 1, 2 }, pushed)
        local failures = 0
        for _, state in ipairs(states) do
            if state == "progress-failed" then
                failures = failures + 1
            end
        end
        assert.are.equal(1, failures)
    end)
end)
