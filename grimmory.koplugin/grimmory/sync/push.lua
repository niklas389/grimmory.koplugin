--[[
Sync: sending reading progress, reading sessions and highlights to Grimmory
(and highlights back), and what earlier syncs could not send.  Methods of
GrimmorySynchronize (grimmory/synchronize.lua).
--]]

local GrimmoryLogger = require("grimmory/logger")
local ServerErrors = require("grimmory/server_errors")
local SyncEvents = require("grimmory/sync/events")

local logger = GrimmoryLogger:new()
local stage = SyncEvents.stage

---@class GrimmorySynchronizeMethods
local GrimmorySynchronize = {}

---@param book_id integer
---@param callback function
function GrimmorySynchronize:pushBookProgress(book_id, callback)
    if not self.settings:getSyncReadingProgress() then
        logger:info("Reading progress skipped because feature is disabled for:", book_id)
        return
    end

    local progress_ok, progress = self.repository:getReadingProgress(book_id)

    if not progress_ok or progress == nil then
        logger:dbg("No local reading progress for book:", book_id)
        return
    end

    local sync_status_ok, last_synced_at = self.repository:getBookSyncTimestamp(book_id, "progress")

    if not sync_status_ok then
        logger:err("Unable to get sync status for book, not blindly syncing:", book_id)
        return
    end

    if last_synced_at ~= nil and last_synced_at >= progress.end_time then
        logger:dbg("Book progress already synced, skipping:", book_id, "-", last_synced_at)
        return
    end

    logger:info("Synchronizing reading progress for:", book_id, ";", last_synced_at, "->", progress.end_time)
    local ok, push_error = self.reading_progress_manager:pushRemoteProgress(progress)

    if not ok and ServerErrors.isBookNotFound(push_error) then
        -- Grimmory does not have this file (e.g. a book only on the device):
        -- nothing to send, and no failure to retry with every sync
        logger:info("Book not in Grimmory, reading progress not sent:", progress.book_path)
        self.repository:updateBookSyncTimestamp(book_id, "progress", progress.end_time)
        return
    end

    if ok then
        callback({
            state = "progress-pushed",
            book_path = progress.book_path,
            book_md5 = progress.book_md5,
        })

        self.repository:updateBookSyncTimestamp(book_id, "progress", progress.end_time)
    else
        callback({
            state = "progress-failed",
            book_path = progress.book_path,
            book_md5 = progress.book_md5,
        })
    end
end

--- The linked Grimmory book is gone (deleted, or replaced by a new upload
--- with a new ID).  Link the file to the Grimmory book of another record of
--- it (downloaded again since), or to none.
---@param gone_id integer
---@return integer | nil new_id
function GrimmorySynchronize:relinkGoneBook(book_id, book_path, gone_id)
    local new_id = self.repository:findOtherGrimmoryIdForPath(book_id, book_path, gone_id)

    logger:info("Book gone from Grimmory:", book_path, gone_id, "->", new_id or "no longer linked")
    self.repository:setGrimmoryId(book_id, new_id)

    -- Its highlights went with it: send them again if it is linked again
    -- (not in the way of the sessions, should the file be unreadable)
    local ok, forget_error = pcall(function()
        self.doc_metadata:forgetAnnotationIdsOfOtherBook(book_path, nil)
    end)
    if not ok then
        logger:err("Could not reset the highlights of:", book_path, "-", forget_error)
    end

    return new_id
end

---@param book_id integer
---@param callback function
---@param is_retry boolean | nil Sent again after the book was linked to its new Grimmory ID
function GrimmorySynchronize:pushBookSessions(book_id, callback, is_retry)
    if not self.settings:getSyncReadingSessions() then
        -- Since the reading session sync is disabled, skip them.
        logger:dbg("Reading sessions skipped because feature is disabled for:", book_id)
        return
    end

    local threshold_pages = self.settings:getSessionThresholdPages()
    local threshold_seconds = self.settings:getSessionThresholdSeconds()

    logger:info("Synchronizing reading sessions for:", book_id)

    local sessions = self.repository:getPendingSessions(book_id)

    for _, session in ipairs(sessions) do
        local total_seconds = session.end_time - session.start_time
        local total_pages = session.end_page - session.start_page + 1

        if total_seconds < threshold_seconds then
            logger:info("Skipped session below time threshold for book", book_id)
            callback({
                state = "session-skip",
                bookPath = session.book_path,
                since = session.end_time,
            })

        elseif total_pages < threshold_pages then
            logger:info("Skipped session below page threshold for book", book_id)
            callback({
                state = "session-skip",
                bookPath = session.book_path,
                since = session.end_time,
            })

        elseif session.grimmory_id == nil then
            logger:err("Session failed recording with error for book: ", book_id, " - ", "No Grimmory ID")
            callback({
                state = "session-error",
                bookPath = session.book_path,
            })

            -- If an error happens for this session we bail early so
            -- retries can happen again later
            break
        else
            logger:dbg(
                "Recording session",
                session.grimmory_id,
                session.book_path,
                session.start_time,
                session.end_time,
                session.start_progress,
                session.end_progress,
                session.start_page,
                session.end_page
            )

            local ok, body = self.api:recordSession(
                session.grimmory_id,
                session.start_time,
                session.end_time,
                session.start_progress,
                session.end_progress,
                tostring(session.start_page),
                tostring(session.end_page),
                self.api.bookTypeOf(session.book_path)
            )

            if ok then
                logger:info("Session recorded successfully for book:", book_id)
                callback({
                    state = "session-recorded",
                    bookPath = session.book_path,
                    since = session.end_time,
                })

                self.repository:updateBookSyncTimestamp(book_id, "sessions", session.end_time)
            elseif not is_retry and ServerErrors.isBookNotFound(body) then
                -- A copy of the same file linked to the current book
                -- (downloaded again) takes the sessions
                if self:relinkGoneBook(book_id, session.book_path, session.grimmory_id) then
                    return self:pushBookSessions(book_id, callback, true)
                end

                -- Nowhere to record them: drop them instead of failing with
                -- every sync
                logger:info("Reading sessions dropped:", session.book_path)
                self.repository:updateBookSyncTimestamp(book_id, "sessions", sessions[#sessions].end_time)
                callback({
                    state = "sessions-dropped",
                    bookPath = session.book_path,
                })
                break
            else
                logger:err("Session failed recording with error for book: ", book_id, session.book_path, " - ", body)
                callback({
                    state = "session-error",
                    bookPath = session.book_path,
                    since = session.end_time,
                    -- Why, as the server says (shown after the sync)
                    message = type(body) == "string" and body or nil,
                })

                -- If an error happens for this session we bail early so
                -- retries can happen again later
                break
            end
        end
    end
end

--- Delete the changed and removed highlights on the server (changed ones are
--- sent again as new ones).
---@return { [string]: boolean } deleted Grimmory IDs that are gone there now
---@return integer failed Not deleted, to be tried again
function GrimmorySynchronize:deleteModifiedAnnotations(book_path)
    local deleted = {}
    local failed = 0

    -- (A copy: the list changes meanwhile)
    local modified_ids = {}
    for _, modified_id in ipairs(self.doc_metadata:getModifiedGrimmoryAnnotations(book_path)) do
        table.insert(modified_ids, modified_id)
    end

    for _, modified_id in ipairs(modified_ids) do
        logger:dbg("Deleting annotation from Grimmory:", book_path, "-", modified_id)
        local ok, code = self.api:deleteAnnotation(modified_id)

        if ok or not ServerErrors.isTemporary(code) then
            -- Other errors count as deleted, too: older servers answer 5xx
            -- instead of 404 for one that is gone (grimmory-tools/grimmory#1858)
            deleted[tostring(modified_id)] = true
        else
            failed = failed + 1
        end
    end

    if next(deleted) == nil then
        return deleted, failed
    end

    -- Changed ones are new from now on, whatever happens to this sync: with
    -- the old ID they would never be sent again, and be removed from the
    -- device by the next one (as deleted in Grimmory)
    local annotations = self.doc_metadata:getAnnotations(book_path)
    local changed = false
    for _, annotation in ipairs(annotations) do
        if annotation.grimmory_id ~= nil and deleted[tostring(annotation.grimmory_id)] then
            annotation.grimmory_id = nil
            changed = true
        end
    end
    if changed then
        self.doc_metadata:setAnnotations(book_path, annotations)
    end
    for _, modified_id in ipairs(modified_ids) do
        if deleted[tostring(modified_id)] then
            self.doc_metadata:removeModifiedGrimmoryAnnotation(book_path, modified_id)
        end
    end

    return deleted, failed
end

--- A highlight Grimmory already has at the same place (e.g. sent before,
--- but the answer got lost): take over its ID, and send how it looks now.
---@return integer | nil remote_id
function GrimmorySynchronize:adoptExistingAnnotation(book_grimmory_id, annotation)
    local ok, remote_annotations = self.api:getAnnotations(book_grimmory_id)
    if not ok then
        return nil
    end

    for _, remote in ipairs(remote_annotations) do
        if remote.cfi == annotation.cfi then
            if not self.api:updateAnnotation(remote.id, annotation.color, annotation.style, annotation.note) then
                return nil
            end
            return remote.id
        end
    end

    return nil
end

---@param book_path string
---@param book_grimmory_id integer
---@return { sent: integer, deleted: integer, failed: integer, refused: integer, book_gone: boolean } counts
---  failed: to be tried again; refused: Grimmory does not take them (e.g. too long);
---  book_gone: Grimmory does not have the book any more, nothing was sent
function GrimmorySynchronize:pushBookAnnotations(book_path, book_grimmory_id)
    local counts = { sent = 0, deleted = 0, failed = 0, refused = 0, book_gone = false }

    self.doc_metadata:forgetAnnotationIdsOfOtherBook(book_path, book_grimmory_id)

    local deleted, delete_failed = self:deleteModifiedAnnotations(book_path)
    for _ in pairs(deleted) do
        counts.deleted = counts.deleted + 1
    end
    counts.failed = delete_failed

    ---@type { [integer]: integer }
    local remote_ids_by_local_index = {}

    -- (Read after the deletion: changed ones have no ID now)
    for _, annotation in ipairs(self.reading_annotations:getAnnotations(book_path)) do
        if annotation.id == nil and annotation.cfi == nil then
            logger:warn("Skipping annotation without CFI:", book_path)
        elseif annotation.id == nil then
            -- This is a "new" annotation.
            local create_ok, created, code = self.api:createAnnotation(
                book_grimmory_id,
                annotation.cfi,
                annotation.chapter,
                annotation.text,
                annotation.color,
                annotation.style,
                annotation.note
            )

            local remote_id = nil
            if create_ok then
                remote_id = type(created) == "table" and tonumber(created.id) or nil
            elseif code == 409 then
                remote_id = self:adoptExistingAnnotation(book_grimmory_id, annotation)
            elseif ServerErrors.isBookNotFound(created) then
                counts.book_gone = true
                break
            end

            if create_ok or remote_id then
                logger:dbg("Sent annotation for book:", book_path)
                counts.sent = counts.sent + 1
                if remote_id and annotation.local_index then
                    remote_ids_by_local_index[annotation.local_index] = remote_id
                end
            elseif code == 400 then
                logger:err("Annotation refused by Grimmory:", book_path, "-", created)
                counts.refused = counts.refused + 1
            else
                logger:err("Failed to push annotation:", book_path, "-", created)
                counts.failed = counts.failed + 1
            end
        end
    end

    if next(remote_ids_by_local_index) ~= nil then
        -- Link the local annotations to what was just created, so they are
        -- matched by ID (not only by position) and never pushed twice.
        local doc_annotations = self.doc_metadata:getAnnotations(book_path)

        for local_index, remote_id in pairs(remote_ids_by_local_index) do
            if doc_annotations[local_index] ~= nil then
                doc_annotations[local_index].grimmory_id = remote_id
            end
        end

        self.doc_metadata:setAnnotations(book_path, doc_annotations)
        self.doc_metadata:setAnnotationsBook(book_path, book_grimmory_id)
    end

    return counts
end

---@param book_path string
---@param book_grimmory_id integer
---@return { added: integer, updated: integer, removed: integer } | nil counts nil: not applied
---@return boolean | nil failed They could not be loaded or must not be applied (yet)
---@param book_exists boolean | nil Grimmory was asked: it has the book
function GrimmorySynchronize:pullBookAnnotations(book_path, book_grimmory_id, book_exists)
    if #self.doc_metadata:getModifiedGrimmoryAnnotations(book_path) > 0 then
        -- Changes not sent yet (no connection): the server's older state
        -- would undo them, and bring deleted highlights back
        logger:warn("Changed highlights not sent yet, not pulling:", book_path)
        return nil, true
    end

    local annotations_ok, annotations = self.api:getAnnotations(book_grimmory_id)

    if not annotations_ok or annotations == nil then
        logger:err("Failed pulling annotations from Grimmory:", book_grimmory_id)
        return nil, true
    end

    local remote_ids = {}
    for _, annotation in ipairs(annotations) do
        remote_ids[tostring(annotation.id)] = true
    end
    local has_ids, has_common_ids = false, false
    for _, annotation in ipairs(self.doc_metadata:getAnnotations(book_path)) do
        if annotation.grimmory_id ~= nil then
            has_ids = true
            has_common_ids = has_common_ids or remote_ids[tostring(annotation.grimmory_id)] == true
        end
    end

    if has_ids and #annotations == 0 and not book_exists then
        -- The server answers the same for a book it does not have (any
        -- more): not a reason to remove the highlights here
        logger:warn("No highlights in Grimmory, but unknown whether it has the book:", book_path)
        return nil, true
    end

    if has_ids and not has_common_ids and self.doc_metadata:getAnnotationsBook(book_path) == nil then
        -- Linked by an older version, and Grimmory knows none of them: they
        -- probably belong to the book this one replaced.  Keep them (the
        -- next sync sends them) rather than removing them all.
        self.doc_metadata:forgetAnnotationIdsOfOtherBook(book_path, nil)
    end

    logger:dbg("Writing annotations to:", book_path)

    local counts = self.reading_annotations:applyAnnotations(book_path, annotations)
    if counts and #annotations > 0 then
        self.doc_metadata:setAnnotationsBook(book_path, book_grimmory_id)
    end
    return counts
end

---@param book_id integer
---@param callback function
function GrimmorySynchronize:pushBookMetadata(book_id, callback)
    self:pushBookProgress(book_id, callback)
    self:pushBookSessions(book_id, callback)
end

function GrimmorySynchronize:pushAllPendingBookMetadata(callback)
    local book_ids = self.repository:getBooksPendingSync(
        self.settings:getSyncReadingSessions(),
        self.settings:getSyncReadingProgress()
    )

    for index, book_id in ipairs(book_ids) do
        if book_id == nil then
            break
        end

        stage(callback, "push", index, #book_ids)
        local ok, push_error = pcall(self.pushBookMetadata, self, book_id, callback)
        if not ok then
            -- Counts as failed (so it is tried again), like an answer that is one
            logger:err("Reading progress not sent:", book_id, "-", push_error)
            callback({ state = "progress-failed" })
        end

        callback({
            state = "book-push-metadata",
            book_id = book_id,
            pushed_books = index,
            total_books = #book_ids,
        })
    end
end

---@return number | nil percent The position taken over from Grimmory, if any
---@param server_progress GrimmoryServerProgress | nil From the book list, if known
function GrimmorySynchronize:pullBookProgress(book_path, server_progress)
    if not self.settings:getSyncReadingProgress() then
        return nil
    end

    local ui = self.reading_progress_manager.ui
    if ui and ui.document and ui.document.file == book_path then
        -- This runs in the sync subprocess, where navigating the open
        -- document has no effect.  The open book is handled in the
        -- foreground by the "Go to latest location" confirmation.
        logger:dbg("Skipping progress pull for open book:", book_path)
        return nil
    end

    -- Only adopt remote progress when it is newer than what was recorded
    -- locally, otherwise local reading that has not been pushed yet (e.g.
    -- a failed push) would be overwritten by older remote progress.
    local _, _, progress = self.reading_progress_manager:getNewerProgressForBook(
        book_path, server_progress and server_progress.koreader_percent)

    if progress then
        self.reading_progress_manager:applyProgress(progress)
        return tonumber(progress.end_progress) or 0
    end

    return nil
end

--- Push the highlights of one book (new, changed and deleted ones).
---@return boolean done Nothing is left to push (also: not a Grimmory book)
function GrimmorySynchronize:pushPendingAnnotations(book_path)
    local _, book_id, grimmory_id = self.repository:upsertBook(book_path)

    for _ = 1, 2 do
        if grimmory_id == nil then
            grimmory_id = self:associateBook(book_path)
        end
        if grimmory_id == nil then
            logger:info("Not a Grimmory book, no highlights to push:", book_path)
            return true
        end

        local counts = self:pushBookAnnotations(book_path, grimmory_id)
        if not counts.book_gone then
            return counts.failed == 0
        end
        -- Once more, with the book that replaced it (if there is one)
        grimmory_id = self:relinkGoneBook(book_id, book_path, grimmory_id)
    end

    return false
end

--- Push what earlier syncs could not send: per book its reading progress
--- and sessions and / or its highlights.  Each book that is done is
--- reported ("pending-synced"), so the main process can forget it.
---@param pending table | nil settings:getPendingSyncBooks()
---@param open_book_path string | nil Its highlights wait until it is closed
---  (the reader would overwrite the IDs written for them)
function GrimmorySynchronize:pushPendingBooks(pending, open_book_path, callback)
    local lfs = require("libs/libkoreader-lfs")

    local paths = {}
    for book_path in pairs(pending or {}) do
        table.insert(paths, book_path)
    end
    table.sort(paths)

    for index, book_path in ipairs(paths) do
        local kinds = pending[book_path]
        stage(callback, "highlights", index, #paths)

        local function done(kind)
            callback({ state = "pending-synced", book_path = book_path, kind = kind })
        end

        if lfs.attributes(book_path, "mode") ~= "file" then
            -- Deleted meanwhile: nothing left to send
            logger:info("Pending book is gone:", book_path)
            if kinds.progress then
                done("progress")
            end
            if kinds.annotations then
                done("annotations")
            end
        else
            if kinds.progress then
                local failed = false
                local ok, push_error = pcall(self.pushBookProgressAndSessions, self, book_path, function(state)
                    local name = type(state) == "table" and state.state
                    if name == "progress-failed" or name == "session-error" then
                        failed = true
                    end
                    callback(state)
                end)
                if ok and not failed then
                    done("progress")
                else
                    logger:err("Pending progress not sent:", book_path, push_error)
                end
            end

            if kinds.annotations and book_path ~= open_book_path then
                if not self.settings:getSyncAnnotations() then
                    done("annotations")
                else
                    local ok, result = pcall(self.pushPendingAnnotations, self, book_path)
                    if ok and result then
                        done("annotations")
                    else
                        logger:err("Pending highlights not sent:", book_path, result)
                    end
                end
            end
        end
    end
end

function GrimmorySynchronize:pushBookProgressAndSessions(book_path, callback)
    if not self.api.isGrimmoryFormat(book_path) then
        -- E.g. a .txt or an image opened in KOReader: never a Grimmory book
        logger:dbg("Not a Grimmory book format, nothing to send:", book_path)
        return
    end

    if not self:checkForHealthyServer() then
        error("Cannot connect to valid server")
    end

    local book_ok, book_id, grimmory_id = self.repository:upsertBook(book_path)

    if not book_ok or not book_id then
        error("Could not track book")
    end

    -- Progress goes by the file's fingerprint: Grimmory finds its book also
    -- when the book is not linked here
    logger:info("Pushing reading progress:", book_path)
    self:pushBookProgress(book_id, callback)

    if not self.settings:getSyncReadingSessions() then
        return
    end

    if grimmory_id == nil then
        -- Sessions are recorded against the Grimmory book, so link it once
        -- (the association is stored, later closes skip this search).
        logger:info("Searching Grimmory for book:", book_path)
        grimmory_id = self:associateBook(book_path)
    end

    if grimmory_id == nil then
        -- Not a Grimmory book: nothing to record the sessions against.
        logger:info("Book not found in Grimmory, not pushing sessions:", book_path)
        return
    end

    self:pushBookSessions(book_id, callback)

    logger:info("Done pushing reading progress:", book_path)
end

return GrimmorySynchronize
