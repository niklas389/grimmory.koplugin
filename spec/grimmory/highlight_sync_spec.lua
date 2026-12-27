local assert = require 'luassert'

package.path = "grimmory.koplugin/?.lua;" .. package.path

-- Highlights between the device and Grimmory, with the plugin's own merge
-- and document settings code, against a small server in memory.

local quiet = function() end
local BOOK = "/books/a.epub"

local doc_store -- path -> doc settings
local server

local function copy(value)
    if type(value) ~= "table" then
        return value
    end
    local result = {}
    for k, v in pairs(value) do
        result[k] = copy(v)
    end
    return result
end

local FAKES = {
    ["grimmory/logger"] = { new = function() return { err = quiet, warn = quiet, info = quiet, dbg = quiet } end },
    ["gettext"] = function(text) return text end,
    ["readcollection"] = {},
    ["ffi/MD5"] = {},
    ["util"] = {},
    ["cache"] = { new = function() return {} end },
    ["grimmory/fingerprint"] = {},
    ["docsettings"] = {
        -- Like KOReader's: what is not flushed is lost
        open = function(_, path)
            local data = copy(doc_store[path] or {})
            return {
                readSetting = function(_, key) return data[key] end,
                saveSetting = function(_, key, value) data[key] = value end,
                delSetting = function(_, key) data[key] = nil end,
                flush = function() doc_store[path] = copy(data) end,
            }
        end,
    },
    ["document/documentregistry"] = {
        hasProvider = function() return true end,
        openDocument = function()
            return { loadDocument = function() return true end, getHTMLFromXPointer = quiet, close = quiet }
        end,
    },
    ["grimmory/cfi_resolver"] = {
        new = function()
            return {
                xpointerRangeToCFI = function(_, a, b) return a .. "," .. b end,
                cfiRangeToXPointers = function(_, cfi) return cfi:match("^(.*),(.*)$") end,
            }
        end,
    },
}

local TESTED = {
    "grimmory/synchronize", "grimmory/sync/push", "grimmory/sync/books", "grimmory/sync/shelves",
    "grimmory/sync/smart", "grimmory/doc_metadata", "grimmory/reading/annotations",
}

local function highlight(at, id)
    return { pos0 = at .. "s", pos1 = at .. "e", text = at, color = "yellow", drawer = "lighten", grimmory_id = id }
end

describe("Highlights", function()
    local sync

    before_each(function()
        for name, fake in pairs(FAKES) do
            package.loaded[name] = fake
        end
        for _, name in ipairs(TESTED) do
            package.loaded[name] = nil
        end

        doc_store = {}
        server = { books = { [5] = true }, annotations = {}, next_id = 100, linked = 5, fail = {} }

        local api = {
            isGrimmoryFormat = function() return true end,
            getServerVersion = function() return true, "v1" end,
            getAppBookDetail = function(_, id)
                if server.fail.detail then
                    return false, "Gateway timeout"
                elseif server.books[id] then
                    return true, { id = id }
                end
                return false, "Book not found with ID: " .. id
            end,
            -- As the server: an empty list for a book it does not have
            getAnnotations = function(_, book_id)
                local list = {}
                for id, a in pairs(server.annotations) do
                    if a.book_id == book_id then
                        table.insert(list, { id = id, cfi = a.cfi, text = a.text, color = a.color, style = a.style })
                    end
                end
                return true, list
            end,
            createAnnotation = function(_, book_id, cfi, _, text, color, style)
                if server.fail.create then
                    return false, "timeout", 0
                elseif not server.books[book_id] then
                    return false, "Book not found with ID: " .. book_id, 404
                end
                for _, a in pairs(server.annotations) do
                    if a.book_id == book_id and a.cfi == cfi then
                        return false, "Annotation already exists at this location", 409
                    end
                end
                server.next_id = server.next_id + 1
                server.annotations[server.next_id] =
                    { book_id = book_id, cfi = cfi, text = text, color = color, style = style }
                return true, { id = server.next_id }, 201
            end,
            updateAnnotation = function(_, id, color, style)
                server.annotations[id].color = color
                server.annotations[id].style = style
                return true
            end,
            deleteAnnotation = function(_, id)
                if server.fail.delete then
                    return false, server.fail.delete
                end
                server.annotations[id] = nil
                return true, 204
            end,
        }

        local GrimmorySynchronize = require("grimmory/synchronize")
        local doc_metadata = require("grimmory/doc_metadata"):new()
        sync = GrimmorySynchronize:new({
            api = api,
            doc_metadata = doc_metadata,
            reading_annotations = require("grimmory/reading/annotations"):new(doc_metadata),
            reading_progress_manager = {},
            settings = {
                getSyncBookInfo = function() return false end,
                getSyncAnnotations = function() return true end,
                getSyncReadingProgress = function() return false end,
                getSyncReadingSessions = function() return false end,
            },
            repository = {
                upsertBook = function() return true, 1, server.linked end,
                setGrimmoryId = function(_, _, id) server.linked = id end,
                findOtherGrimmoryIdForPath = function() return server.replaced_by end,
            },
        })
        sync.associateBook = function() return nil end
    end)

    teardown(function()
        for name in pairs(FAKES) do
            package.loaded[name] = nil
        end
        for _, name in ipairs(TESTED) do
            package.loaded[name] = nil
        end
    end)

    local function syncBook()
        local result
        sync:synchronizeBook(BOOK, false, function(event)
            if event.state == "book-sync-result" then
                result = event.result
            end
        end)
        return result
    end

    local function onDevice()
        local texts = {}
        for _, a in ipairs((doc_store[BOOK] or {}).annotations or {}) do
            table.insert(texts, a.text)
        end
        table.sort(texts)
        return texts
    end

    local function onServer(book_id)
        local texts = {}
        for _, a in pairs(server.annotations) do
            if a.book_id == book_id then
                table.insert(texts, a.text)
            end
        end
        table.sort(texts)
        return texts
    end

    it("are sent, linked, and removed here when deleted in Grimmory", function()
        doc_store[BOOK] = { annotations = { highlight("A"), highlight("B") } }
        syncBook()
        assert.are.same({ "A", "B" }, onServer(5))

        for id, a in pairs(server.annotations) do
            if a.text == "A" then
                server.annotations[id] = nil
            end
        end
        syncBook()
        assert.are.same({ "B" }, onDevice())
    end)

    it("stay on the device when the book is gone from Grimmory", function()
        doc_store[BOOK] = { annotations = { highlight("A") } }
        syncBook()
        server.books, server.annotations = {}, {}

        local result = syncBook()

        assert.is_false(result.linked)
        assert.is_nil(server.linked)
        assert.are.same({ "A" }, onDevice())
    end)

    it("are sent to the book that replaced theirs", function()
        doc_store[BOOK] = { annotations = { highlight("A") } }
        syncBook()
        server.books, server.annotations, server.replaced_by = { [9] = true }, {}, 9

        syncBook()

        assert.are.equal(9, server.linked)
        assert.are.same({ "A" }, onDevice())
        assert.are.same({ "A" }, onServer(9))
    end)

    it("stay when linked to a replacement by an older version", function()
        doc_store[BOOK] = { annotations = { highlight("A", 3) } }

        syncBook()
        assert.are.same({ "A" }, onDevice())
        syncBook()
        assert.are.same({ "A" }, onServer(5))
    end)

    it("stay when the server cannot say whether it has the book", function()
        doc_store[BOOK] = { annotations = { highlight("A") } }
        syncBook()
        server.annotations, server.fail.detail = {}, true

        assert.is_true(syncBook().annotations_failed)
        assert.are.same({ "A" }, onDevice())
    end)

    it("changed on the device survive a failed sync", function()
        doc_store[BOOK] = { annotations = { highlight("A") } }
        syncBook()
        doc_store[BOOK].modified_grimmory_annotations = { 101 }
        doc_store[BOOK].annotations[1].color = "red"

        server.fail.create = true
        assert.is_true(syncBook().annotations_failed)
        assert.are.same({ "A" }, onDevice())

        server.fail.create = nil
        syncBook()
        assert.are.same({ "A" }, onDevice())
        assert.are.same({ "A" }, onServer(5))
        assert.are.equal("red", doc_store[BOOK].annotations[1].color)
    end)

    it("deleted on the device do not come back when the server was not reached", function()
        doc_store[BOOK] = { annotations = { highlight("A") } }
        syncBook()
        doc_store[BOOK].annotations = {}
        doc_store[BOOK].modified_grimmory_annotations = { 101 }

        server.fail.delete = 502
        syncBook()
        assert.are.same({}, onDevice())
        assert.are.same({ 101 }, doc_store[BOOK].modified_grimmory_annotations)

        server.fail.delete = nil
        syncBook()
        assert.are.same({}, onDevice())
        assert.are.same({}, onServer(5))
    end)

    it("count as deleted when an older server answers 500 for one that is gone", function()
        doc_store[BOOK] = { annotations = {}, modified_grimmory_annotations = { 7 } }
        server.fail.delete = 500

        assert.is_true(sync:pushPendingAnnotations(BOOK))
        assert.is_nil(doc_store[BOOK].modified_grimmory_annotations)
    end)

    it("already in Grimmory are linked instead of failing with every sync", function()
        server.annotations[42] = { book_id = 5, cfi = "As,Ae", text = "A", color = "#FFC107", style = "highlight" }
        doc_store[BOOK] = { annotations = { highlight("A") } }
        doc_store[BOOK].annotations[1].color = "red"

        assert.is_true(sync:pushPendingAnnotations(BOOK))

        assert.are.equal(42, doc_store[BOOK].annotations[1].grimmory_id)
        assert.are.equal("#FB523C", server.annotations[42].color)
    end)

    it("of a book that is gone are not pending forever", function()
        doc_store[BOOK] = { annotations = { highlight("A") } }
        server.books = {}

        assert.is_true(sync:pushPendingAnnotations(BOOK))
        assert.is_nil(server.linked)
    end)
end)
