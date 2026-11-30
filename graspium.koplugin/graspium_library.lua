--[[
graspium.koplugin: which Graspium books to download onto the reader. Pure Lua.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

The server lists the user's books (GET /library) with the fingerprint of the stored file. A book
is on the reader already when:
  - the plugin downloaded it before and the file is still there (the `downloaded` registry), or
  - a file with its fingerprint was opened here (KOReader keeps the partial MD5 in every book's
    metadata; the caller collects those from the reading history and the books it saw), or
  - the file the download would write exists and has that fingerprint (a run cut short after the
    rename, or the same book placed there by hand).
Everything else is planned, newest first, until the per-run cap (count and bytes) or the free
space (with a reserve) is reached. A book deleted in Graspium is simply no longer listed: nothing
on the reader is ever deleted.
]]

local M = {}

M.MAX_PER_RUN = 10
M.MAX_BYTES_PER_RUN = 300 * 1024 * 1024
M.RESERVE_BYTES = 100 * 1024 * 1024
-- Budget for a book the server does not know the size of.
M.UNKNOWN_SIZE = 5 * 1024 * 1024
-- The largest file one download may write (the server serves a user's own files up to 200 MB).
M.MAX_FILE_BYTES = 200 * 1024 * 1024

local UNSAFE = '[\\/:%*%?"<>|%%%c]'

--- A file name safe on FAT/exFAT and in KOReader, always ending in .epub.
function M.safeName(name)
    name = tostring(name or ""):gsub(UNSAFE, " "):gsub("%s+", " "):gsub("^[%s%.]+", ""):gsub("%s+$", "")
    name = name:gsub("%.[Ee][Pp][Uu][Bb]$", "")
    if #name > 120 then
        -- Cut by bytes, then drop a possibly cut UTF-8 character at the end.
        name = name:sub(1, 120):gsub("[\192-\255][\128-\191]*$", ""):gsub("%s+$", "")
    end
    if name == "" then name = "book" end
    return name .. ".epub"
end

--- `dir/name`, or `dir/name (2).epub` … when `taken(path)` says the name is used by another file.
-- nil when `name` … `name (99).epub` are all taken: an existing file is never overwritten.
function M.uniquePath(dir, name, taken)
    local stem = name:gsub("%.epub$", "")
    local path = dir .. "/" .. name
    local n = 2
    while taken(path) do
        if n >= 100 then return nil end
        path = string.format("%s/%s (%d).epub", dir, stem, n)
        n = n + 1
    end
    return path
end

--- The most bytes one download may write: twice the size Graspium lists (or that plus 8 MB for a
-- small book), never more than MAX_FILE_BYTES, and never into the second half of the free-space
-- reserve. A server that sends more than it announced cannot fill the reader.
function M.downloadCap(book, free_bytes)
    local cap = M.MAX_FILE_BYTES
    local declared = type(book) == "table" and tonumber(book.size) or nil
    if declared and declared > 0 then
        cap = math.min(cap, math.max(declared * 2, declared + 8 * 1024 * 1024))
    end
    local free = tonumber(free_bytes)
    if free then cap = math.min(cap, math.max(0, free - M.RESERVE_BYTES / 2)) end
    return math.floor(cap)
end

--- books: the server's list. ctx:
--   dir                  download folder
--   have_fp              set of fingerprints known on this reader
--   downloaded           registry { [book_id] = { path, fp } }
--   exists(path)         -> size in bytes, or nil
--   fingerprint_of(path) -> partial MD5 of a file
--   free_bytes           free space in dir, or nil when unknown
--   max_count, max_bytes optional overrides
-- Returns plan = { { book, path } ... }, adopt = { { book, path } ... } (already there, to record),
-- and counts { have, capped, no_space, no_name }.
function M.plan(books, ctx)
    local plan, adopt = {}, {}
    local counts = { have = 0, capped = 0, no_space = 0, no_name = 0 }
    local max_count = ctx.max_count or M.MAX_PER_RUN
    local max_bytes = ctx.max_bytes or M.MAX_BYTES_PER_RUN
    local free = tonumber(ctx.free_bytes)
    local planned_bytes = 0
    local claimed = {}
    for _, book in ipairs(books or {}) do
        if type(book) == "table" and type(book.id) == "string" then
            local fp = type(book.fingerprint) == "string" and book.fingerprint:lower() or nil
            local reg = ctx.downloaded and ctx.downloaded[book.id]
            local have = false
            if type(reg) == "table" and reg.path and ctx.exists(reg.path) then
                have = true
            elseif fp and ctx.have_fp and ctx.have_fp[fp] then
                have = true
            end
            local path
            if not have then
                local name = M.safeName(book.filename or ((book.title or "book") .. (book.author and (" - " .. book.author) or "")))
                local direct = ctx.dir .. "/" .. name
                if fp and ctx.exists(direct) and ctx.fingerprint_of(direct) == fp then
                    have = true
                    table.insert(adopt, { book = book, path = direct })
                else
                    -- FAT is case-insensitive: "A.epub" and "a.epub" are one file there.
                    path = M.uniquePath(ctx.dir, name, function(p) return claimed[p:lower()] or ctx.exists(p) ~= nil end)
                end
            end
            if have then
                counts.have = counts.have + 1
            elseif not path then
                counts.no_name = counts.no_name + 1
            else
                local size = tonumber(book.size) or M.UNKNOWN_SIZE
                if #plan >= max_count or (#plan > 0 and planned_bytes + size > max_bytes) then
                    counts.capped = counts.capped + 1
                elseif free and free - M.RESERVE_BYTES < planned_bytes + size then
                    counts.no_space = counts.no_space + 1
                else
                    planned_bytes = planned_bytes + size
                    claimed[path:lower()] = true
                    table.insert(plan, { book = book, path = path })
                end
            end
        end
    end
    return plan, adopt, counts
end

return M
