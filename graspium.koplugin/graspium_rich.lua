--[[
graspium.koplugin: the answer as HTML for the answer panel, without any KOReader dependency.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

From 0.5.0 the plugin asks POST /ask for `format = "rich"`. The server then sends `answer_html`
beside the plain `answer`: the same text with a few key terms in bold and titles or quoted words
in italics, as `<p>`, `<b>` and `<i>` only, everything else escaped. The answer panel renders it
with KOReader's MuPDF HTML widget (graspium_panel.lua). This module builds that HTML, checks the
server's part against the same allowlist (anything else falls back to the plain answer), and holds
the pure parts of the panel: where it goes on the screen and the text of the waiting indicator.
]]

local M = {}

--- The tags the panel renders. Anything else in `answer_html` makes the plugin use `answer`.
M.ALLOWED_TAGS = { p = true, b = true, i = true, br = true }

--- Text as HTML text: & < > " escaped.
function M.escape(s)
    return (tostring(s or ""):gsub("[&<>\"]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" }))
end

--- True when `html` holds no tag outside ALLOWED_TAGS, no attribute and no stray < or >.
function M.isSafeHtml(html)
    if type(html) ~= "string" or html == "" then return false end
    local rest = html:gsub("<(/?)(%a+)%s*(/?)>", function(_close, name, _self_close)
        if M.ALLOWED_TAGS[name:lower()] then return "" end
        return "<x>"
    end)
    return not rest:find("[<>]")
end

--- Plain text as HTML: escaped, a blank line starts a paragraph, a single newline is a <br>.
function M.plainToHtml(text)
    local out = {}
    text = tostring(text or ""):gsub("\r\n", "\n")
    for para in (text .. "\n\n"):gmatch("(.-)\n%s*\n") do
        para = para:gsub("^%s+", ""):gsub("%s+$", "")
        if para ~= "" then
            out[#out + 1] = "<p>" .. M.escape(para):gsub("\n", "<br>") .. "</p>"
        end
    end
    return table.concat(out)
end

--- The answer's own HTML: the server's `answer_html` when it is safe, else the plain `answer`.
-- Returns html, used_rich (true when the server's HTML was used).
function M.answerHtml(data)
    if type(data) ~= "table" then return "", false end
    if M.isSafeHtml(data.answer_html) then return data.answer_html, true end
    return M.plainToHtml(data.answer), false
end

--- Cuts text to at most `max` bytes at a UTF-8 character boundary, with "…" when cut.
function M.truncate(text, max)
    text = tostring(text or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    if #text <= max then return text end
    return (text:sub(1, max):gsub("[\192-\255][\128-\191]*$", ""):gsub("[\128-\191]+$", ""):gsub(" $", "")) .. "…"
end

--- The panel's title: what was asked. The question (mode ask), the passage in quotation marks
-- (mode explain), or `fallback` (recap, or nothing to show).
function M.panelTitle(q, fallback)
    if type(q) == "table" then
        if q.mode == "ask" and type(q.question) == "string" and q.question ~= "" then
            return M.truncate(q.question, 90)
        end
        local sel = q.selection
        if q.mode == "explain" and type(sel) == "table" and type(sel.text) == "string" and sel.text ~= "" then
            return "“" .. M.truncate(sel.text, 80) .. "”"
        end
    end
    return fallback or ""
end

--- The panel's body: the answer. What was asked is the panel's title (panelTitle), the page its
-- subtitle, so a short answer fits the panel without scrolling.
function M.body(_q, data)
    return (M.answerHtml(data))
end

--- The stylesheet of the answer, like KOReader's TextViewer for HTML (line height 1.3, no
-- margins) in the font of its plain text viewer (x_smallinfofont = Noto Sans).
function M.css(justified)
    return [[
@page { margin: 0; font-family: 'Noto Sans'; }
body { margin: 0; line-height: 1.3; font-family: 'Noto Sans';]] .. (justified and " text-align: justify;" or "") .. [[ }
p { margin: 0 0 0.6em 0; }
]]
end

-- Waiting --------------------------------------------------------------------------------------------

M.TICK_SECONDS = 1

--- After this many seconds the waiting text changes to the "still working" sentence.
M.SLOW_SECONDS = 15

--- The waiting indicator, one step per tick: a dot moving across three places ("•  ·  ·").
-- A few glyphs, so each step is a small, fast e-ink refresh. No seconds: a running counter
-- reads as a countdown.
function M.waitLine(step)
    local pos = (tonumber(step) or 0) % 3
    local dots = {}
    for i = 0, 2 do dots[#dots + 1] = (i == pos) and "•" or "·" end
    return table.concat(dots, "  ")
end

-- Placement ------------------------------------------------------------------------------------------

--- Where the panel goes: the side where it does not cover the selected passage. "bottom" when
-- the passage ends above the panel, else "top" when it starts below a panel up there, else the
-- side that covers fewer pixels of it (KOReader's dictionary popup moves out of the way alike).
-- box = { top = y, bottom = y } in screen pixels or nil (no selection); panel_h defaults to half.
function M.placement(box, screen_h, panel_h)
    if type(box) ~= "table" or not tonumber(box.top) or not tonumber(box.bottom) or not tonumber(screen_h) then
        return "bottom"
    end
    panel_h = tonumber(panel_h) or screen_h / 2
    if box.bottom <= screen_h - panel_h then return "bottom" end
    if box.top >= panel_h then return "top" end
    local covered_bottom = box.bottom - math.max(box.top, screen_h - panel_h)
    local covered_top = math.min(box.bottom, panel_h) - box.top
    if covered_top < covered_bottom then return "top" end
    return "bottom"
end

--- The bounding top/bottom of a list of screen boxes ({x, y, w, h}), or nil.
function M.boxSpan(boxes)
    if type(boxes) ~= "table" then return nil end
    local top, bottom
    for _, b in ipairs(boxes) do
        if type(b) == "table" and tonumber(b.y) and tonumber(b.h) then
            if not top or b.y < top then top = b.y end
            if not bottom or b.y + b.h > bottom then bottom = b.y + b.h end
        end
    end
    if not top then return nil end
    return { top = top, bottom = bottom }
end

return M
