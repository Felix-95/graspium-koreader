--[[
graspium.koplugin: when to send the reading position and when to move to Graspium's. Pure Lua.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

The per-book state (kept in the plugin's settings by fingerprint, so it survives the book being
closed) holds what Graspium answered the last time the two sides agreed:
  { at_ms = <server time of Graspium's position, ms>, word = <Graspium's word>, pushed_xp = <the
    xpointer this reader sent last> }
Server times only: the reader's clock is not compared with the server's except in the one rule
KOReader's own progress sync uses too (a page turned here after Graspium's save keeps this place).
]]

local M = {}

M.PERIODIC_PAGES = 20
M.PERIODIC_SECONDS = 300

--- Whether the position should be sent: it changed since the last push (or `force`).
function M.shouldPush(state, xpointer, force)
    if force then return true end
    if type(xpointer) ~= "string" or xpointer == "" then return true end
    return not (type(state) == "table" and state.pushed_xp == xpointer)
end

--- Whether a push while reading is due: enough pages or enough time since the last one.
function M.periodicDue(pages_since, seconds_since)
    return (tonumber(pages_since) or 0) >= M.PERIODIC_PAGES
        or ((tonumber(pages_since) or 0) > 0 and (tonumber(seconds_since) or 0) >= M.PERIODIC_SECONDS)
end

--- What to do with Graspium's position. args:
--   remote       the server's `position` ({word, xpointer, updated_at_ms, ...}) or nil
--   state        the book's state (see above) or nil
--   remote_page  the page Graspium's xpointer is on in this layout, or nil when it does not resolve
--   local_page   the page the reader is on
--   last_turn    os.time() of the last page turned here in this session, or nil
-- Returns "jump" or "stay", and a reason.
function M.decidePull(args)
    local remote = args.remote
    if type(remote) ~= "table" or type(remote.xpointer) ~= "string" then return "stay", "no_position" end
    local at = tonumber(remote.updated_at_ms)
    local state = args.state or {}
    if at and tonumber(state.at_ms) and at <= tonumber(state.at_ms) then return "stay", "seen" end
    if not tonumber(args.remote_page) then return "stay", "unresolved" end
    if tonumber(args.remote_page) <= (tonumber(args.local_page) or 0) then return "stay", "not_further" end
    -- KOReader's own rule (kosync.koplugin/main.lua:897-903): a page turned here after Graspium
    -- saved its position is the newer act.
    if at and tonumber(args.last_turn) and tonumber(args.last_turn) * 1000 > at then return "stay", "read_here_since" end
    return "jump", "newer_and_further"
end

--- The state after a push or an applied pull: what the server answered.
function M.remember(state, data, pushed_xp)
    state = type(state) == "table" and state or {}
    -- A `superseded` push answers with a newer Graspium save the reader has not moved to: not seen,
    -- so the next pull can still move the reader there.
    if type(data) == "table" and data.status ~= "superseded" then
        if tonumber(data.updated_at_ms) then state.at_ms = tonumber(data.updated_at_ms) end
        if tonumber(data.word) then state.word = tonumber(data.word) end
    end
    if pushed_xp then state.pushed_xp = pushed_xp end
    return state
end

return M
