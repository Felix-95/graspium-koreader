--[[
graspium.koplugin: mapping between KOReader annotations and Graspium highlights. Pure Lua.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

A KOReader annotation (frontend/apps/reader/modules/readerannotation.lua, buildAnnotation) looks
like { datetime, datetime_updated, drawer, color, text, note, chapter, pageno, page, pos0, pos1 }.
`datetime` is the creation time ("YYYY-MM-DD HH:MM:SS", local time) and never changes, so it is
the `client_id`. `created_at` is that same wall time in ISO 8601 with
the device's UTC offset, so the server can derive the id KOReader's own JSON export uses.

Highlights made in Graspium arrive with a `server_id` and no position. Once placed on the reader
they get a local datetime like any annotation; the per-book sync state remembers
datetime -> server_id, and every later push sends that `server_id` along, so the server
updates its own highlight instead of creating a copy.

Every sync sends every highlight of the book. Deletions: we remember every id the server
has accepted. An id that was accepted before and is gone now is sent with `deleted = true` until a
sync succeeds. If the book suddenly has no highlights at all while we had pushed some, that looks
like lost settings rather than a decision, so automatic syncs send no deletions then (idea from
AnnotationSync.koplugin, annotations.lua get_deleted_annotations, MIT,
https://github.com/dani84bs/AnnotationSync.koplugin). A manual "Sync now" does send them.
]]

local M = {}

-- Time ------------------------------------------------------------------------------------------

local function parse_local(datetime)
    local y, mo, d, h, mi, s = tostring(datetime or ""):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[ T](%d%d):(%d%d):(%d%d)")
    if not y then return nil end
    return { year = tonumber(y), month = tonumber(mo), day = tonumber(d),
             hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) }
end

-- Epoch of a wall-clock time given in UTC fields. os.time() reads its table as local time, so
-- read it as local first, then correct by the local offset at that moment (DST included).
local function epoch_from_utc(fields)
    local e = os.time(fields)
    if not e then return nil end
    local u = os.date("!*t", e)
    u.isdst = os.date("*t", e).isdst
    return e + (e - os.time(u))
end

--- KOReader local "YYYY-MM-DD HH:MM:SS" to ISO 8601 with the device's UTC offset at that time,
-- for example "2026-11-23T10:00:01-07:00".
function M.toIso(datetime)
    local t = parse_local(datetime)
    if not t then return nil end
    local local_epoch = os.time({ year = t.year, month = t.month, day = t.day, hour = t.hour, min = t.min, sec = t.sec })
    local as_utc = epoch_from_utc(t)
    if not (local_epoch and as_utc) then return nil end
    local offset = as_utc - local_epoch -- seconds east of UTC
    local sign = offset < 0 and "-" or "+"
    offset = math.abs(offset)
    return string.format("%04d-%02d-%02dT%02d:%02d:%02d%s%02d:%02d", t.year, t.month, t.day, t.hour, t.min, t.sec,
        sign, math.floor(offset / 3600), math.floor(offset % 3600 / 60))
end

--- ISO 8601 (with Z or an offset, optional fraction) to KOReader local "YYYY-MM-DD HH:MM:SS".
function M.isoToLocal(iso)
    if type(iso) ~= "string" then return nil end
    local y, mo, d, h, mi, s, rest = iso:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
    if not y then return nil end
    local tz = 0
    local sign, oh, om = rest:match("([%+%-])(%d%d):?(%d%d)$")
    if sign then
        tz = (tonumber(oh) * 3600 + tonumber(om) * 60) * (sign == "-" and -1 or 1)
    end
    local epoch = epoch_from_utc({ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
        hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) })
    if not epoch then return nil end
    return os.date("%Y-%m-%d %H:%M:%S", epoch - tz)
end

-- Annotations -------------------------------------------------------------------------------------

--- True for a text highlight in a reflowable book (xpointer positions). Page bookmarks (no
-- drawer) and PDF highlights (positions are coordinate tables) are not synced in v1.
function M.isSyncable(item)
    return type(item) == "table" and item.drawer ~= nil
        and type(item.pos0) == "string" and type(item.pos1) == "string"
        and type(item.datetime) == "string"
end

--- A short summary of the synced highlights: how many, and a checksum over each one's change
-- time (or creation time). It changes with every add, delete and edit, including the edits
-- KOReader makes without an AnnotationsModified event (a note's text changed in place, the
-- highlighted text edited: those only set the item's datetime_updated).
function M.signature(annotations)
    local n, h = 0, 0
    for _, item in ipairs(annotations or {}) do
        if M.isSyncable(item) then
            n = n + 1
            local t = item.datetime_updated or item.datetime
            for i = 1, #t do h = (h * 31 + t:byte(i)) % 2147483647 end
        end
    end
    return n .. "|" .. h
end

function M.newState()
    return { known = {}, server = {}, last_sync = nil }
end

--- Makes sure an old or missing state table has every field.
-- known:    client_id -> { text, pos0, pos1, created_at, server_id }   (what the server has)
-- server:   client_id -> server_id                                       (came from Graspium)
-- unplaced: server_id -> true   (its text was not found in this book; not searched again)
function M.normalizeState(state)
    state = type(state) == "table" and state or {}
    state.known = type(state.known) == "table" and state.known or {}
    state.server = type(state.server) == "table" and state.server or {}
    state.unplaced = type(state.unplaced) == "table" and state.unplaced or {}
    return state
end

local function nz(s)
    if s == nil or s == "" then return nil end
    return s
end

--- One annotation in the contract's shape.
function M.toContract(item, state)
    local created = M.toIso(item.datetime)
    return {
        client_id = item.datetime,
        server_id = state and state.server[item.datetime] or nil,
        text = item.text or "",
        note = nz(item.note),
        chapter = nz(item.chapter),
        pos0 = item.pos0,
        pos1 = item.pos1,
        page = tonumber(item.pageno),
        color = nz(item.color),
        created_at = created,
        updated_at = M.toIso(item.datetime_updated) or created,
        deleted = false,
    }
end

--- Builds the list to push. Returns list, stats { live, deleted, skipped, deletions_held }.
-- Does not change `state`; call M.commitPush after the server accepted the list.
function M.buildPush(annotations, state, opts)
    opts = opts or {}
    state = M.normalizeState(state)
    local list, present = {}, {}
    local stats = { live = 0, deleted = 0, skipped = 0, deletions_held = false }
    for _, item in ipairs(annotations or {}) do
        if M.isSyncable(item) then
            local h = M.toContract(item, state)
            list[#list + 1] = h
            present[h.client_id] = true
            stats.live = stats.live + 1
        elseif type(item) == "table" and item.drawer ~= nil then
            stats.skipped = stats.skipped + 1
        end
    end
    local gone = {}
    for cid, info in pairs(state.known) do
        if not present[cid] then gone[#gone + 1] = { cid, info } end
    end
    if #gone > 0 and stats.live == 0 and not opts.force then
        stats.deletions_held = true
    else
        table.sort(gone, function(a, b) return a[1] < b[1] end)
        local now = M.toIso(os.date("%Y-%m-%d %H:%M:%S"))
        for _, g in ipairs(gone) do
            local info = type(g[2]) == "table" and g[2] or {}
            list[#list + 1] = {
                client_id = g[1],
                server_id = info.server_id or state.server[g[1]],
                text = info.text or "",
                pos0 = info.pos0,
                pos1 = info.pos1,
                created_at = info.created_at,
                updated_at = now,
                deleted = true,
            }
            stats.deleted = stats.deleted + 1
        end
    end
    return list, stats
end

--- After a successful push: remember what the server has now.
function M.commitPush(state, pushed, sync_time)
    state = M.normalizeState(state)
    for _, h in ipairs(pushed) do
        if h.deleted then
            state.known[h.client_id] = nil
            state.server[h.client_id] = nil
        else
            state.known[h.client_id] = { text = h.text, pos0 = h.pos0, pos1 = h.pos1,
                created_at = h.created_at, server_id = h.server_id }
        end
    end
    if sync_time then state.last_sync = sync_time end
    return state
end

--- Index of the local annotation for a server entry: by client_id when set, else by the
-- server_id we remembered when we placed it.
function M.findLocal(annotations, state, client_id, server_id)
    for i, item in ipairs(annotations or {}) do
        if M.isSyncable(item) then
            if client_id and item.datetime == client_id then return i end
            if not client_id and server_id and state.server[item.datetime] == server_id then return i end
        end
    end
end

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function str(v)
    if type(v) == "string" and v ~= "" then return v end
    return nil
end

--- Decides what to do with the `server_highlights` of a sync reply. Pure: returns actions.
--   { kind = "delete", index, client_id }
--   { kind = "update", index, note, color, client_id }   (note/colour changed in Graspium)
--   { kind = "add", hl, server_id }                       (has xpointers; Graspium sends none today)
--   { kind = "locate", hl, server_id, near }              (find hl.text in the book, near `near`)
--   { kind = "skip", reason, hl }
function M.planApply(server_highlights, annotations, state)
    state = M.normalizeState(state)
    local actions = {}
    for _, hl in ipairs(server_highlights or {}) do
        if type(hl) ~= "table" then
            actions[#actions + 1] = { kind = "skip", reason = "malformed", hl = hl }
        else
            -- A JSON null decodes to a sentinel (userdata or table), never to a string or number.
            local sid = hl.server_id
            local server_id = (type(sid) == "string" and sid ~= "" or type(sid) == "number") and tostring(sid) or nil
            local client_id = str(hl.client_id)
            local index = M.findLocal(annotations, state, client_id, server_id)
            if hl.deleted == true then
                if index then
                    actions[#actions + 1] = { kind = "delete", index = index,
                        client_id = annotations[index].datetime }
                end
            elseif index then
                local item = annotations[index]
                local note, color = str(hl.note), str(hl.color)
                -- A note Graspium had to cut never replaces the longer one it was cut from.
                if hl.note_truncated == true and note and type(item.note) == "string"
                    and #item.note > #note and item.note:sub(1, #note) == note then
                    note = item.note
                end
                if note ~= item.note or (color and color ~= item.color) then
                    actions[#actions + 1] = { kind = "update", index = index, note = note,
                        color = color or item.color, client_id = item.datetime }
                end
            elseif client_id then
                -- The server names one of this reader's own highlights that is not here any more
                -- (deleted locally, the tombstone is on its way): nothing to place.
                actions[#actions + 1] = { kind = "skip", reason = "local_gone", hl = hl }
            elseif not server_id then
                actions[#actions + 1] = { kind = "skip", reason = "no_id", hl = hl }
            elseif str(hl.pos0) and str(hl.pos1) then
                actions[#actions + 1] = { kind = "add", server_id = server_id, hl = hl }
            elseif trim(hl.text) ~= "" then
                actions[#actions + 1] = { kind = "locate", server_id = server_id, hl = hl, near = str(hl.near_xpointer) }
            else
                actions[#actions + 1] = { kind = "skip", reason = "no_position", hl = hl }
            end
        end
    end
    -- Order matters, because indexes shift: updates first (indexes as computed), then deletions
    -- from the end, then the additions (KOReader inserts them in position order, anywhere).
    local updates, deletes, rest = {}, {}, {}
    for _, a in ipairs(actions) do
        if a.kind == "update" then
            updates[#updates + 1] = a
        elseif a.kind == "delete" then
            deletes[#deletes + 1] = a
        else
            rest[#rest + 1] = a
        end
    end
    table.sort(deletes, function(x, y) return x.index > y.index end)
    local ordered = updates
    local deleted_index = {}
    for _, a in ipairs(deletes) do
        -- Two entries naming the same annotation (two annotations sharing one datetime) must
        -- delete it once: a second removeItemByIndex at that index would hit its neighbour.
        if not deleted_index[a.index] then
            deleted_index[a.index] = true
            ordered[#ordered + 1] = a
        end
    end
    for _, a in ipairs(rest) do ordered[#ordered + 1] = a end
    return ordered
end

--- A KOReader annotation item for a server highlight at pos0..pos1.
-- The datetime must be unique among the book's annotations; `taken` is a set of used ones.
function M.serverToItem(hl, pos0, pos1, defaults, taken)
    defaults = defaults or {}
    local datetime = M.isoToLocal(hl.created_at) or os.date("%Y-%m-%d %H:%M:%S")
    if taken then
        local t = parse_local(datetime)
        local epoch = t and os.time(t) or os.time()
        while taken[datetime] do
            epoch = epoch + 1
            datetime = os.date("%Y-%m-%d %H:%M:%S", epoch)
        end
        taken[datetime] = true
    end
    return {
        page = pos0,
        pos0 = pos0,
        pos1 = pos1,
        text = trim(hl.text),
        note = str(hl.note),
        chapter = str(hl.chapter),
        datetime = datetime,
        drawer = defaults.drawer or "lighten",
        color = str(hl.color) or defaults.color or "yellow",
    }
end

--- After placing a Graspium highlight on the reader: remember its server_id, and count it as
-- something the server has, so deleting it on the reader before the next push still sends a
-- tombstone (with the server_id) instead of having it placed again.
function M.rememberApplied(state, item, server_id)
    state = M.normalizeState(state)
    if server_id then
        state.unplaced[server_id] = nil
        state.server[item.datetime] = server_id
        state.known[item.datetime] = { text = item.text, pos0 = item.pos0, pos1 = item.pos1,
            created_at = M.toIso(item.datetime), server_id = server_id }
    end
    return state
end

--- The sync state belongs to one Graspium account. Paired with another one (a different
-- `account_id` from /pair or /me), the state starts over: the old account's server ids and
-- the list of what it holds mean nothing there, and stale deletions must not reach it.
function M.forAccount(state, account_id)
    state = M.normalizeState(state)
    if type(account_id) ~= "string" or account_id == "" then return state end
    if state.account_id ~= nil and state.account_id ~= account_id then
        state = M.normalizeState(M.newState())
    end
    state.account_id = account_id
    return state
end

--- The sync state also belongs to one Graspium book. Graspium answers every sync with the
-- `book_id` the fingerprint names now; a different one than stored means the book was deleted in
-- Graspium and added again, so every remembered server_id names a row of the old book, and the
-- server would answer each of them `deleted`. Returns the state and true when it started over:
-- the caller then ignores that reply and syncs again without ids, which matches or creates the
-- highlights and deletes nothing.
function M.forBook(state, book_id)
    state = M.normalizeState(state)
    if type(book_id) ~= "string" or book_id == "" then return state, false end
    if state.book_id ~= nil and state.book_id ~= book_id then
        local fresh = M.normalizeState(M.newState())
        fresh.account_id = state.account_id
        fresh.book_id = book_id
        return fresh, true
    end
    state.book_id = book_id
    return state, false
end

--- Search patterns for locating a highlight by its text (crengine's findAllText).
-- Short text: one pattern, `suffix` is nil. Long text: the first and the last ~max_chars,
-- cut at word boundaries; the caller takes the start of the first and the end of the last.
function M.searchPatterns(text, max_chars)
    local s = trim(text):gsub("%s+", " ")
    max_chars = max_chars or 200
    if #s <= max_chars then return s, nil end
    local prefix = s:sub(1, max_chars):gsub("%s+%S*$", "")
    local suffix = s:sub(-max_chars):gsub("^%S*%s+", "")
    return prefix, suffix
end

return M
