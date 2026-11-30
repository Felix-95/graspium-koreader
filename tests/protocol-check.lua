--[[
graspium.koplugin: runs the whole plugin contract against a server, one line per endpoint.
Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later

  luajit tests/protocol-check.lua --base http://127.0.0.1:8787 --code K7M2Q9XA [--epub book.epub] [--unpair] [--stream]
  luajit tests/protocol-check.lua --base http://localhost:3000 --token <device token> ...

Uses the plugin's own request builders and response parser (graspium_api.lua). The bytes go out
through curl (default) or, with --transport luasocket, through the plugin's own reader transport
graspium_http.lua on LuaSocket + LuaSec, the same stack KOReader ships (see tests/README section in
../README.md for installing them for LuaJIT). --base is required on purpose: point it at the mock
(tests/mock/server.mjs), a dev server, or production with a test account only.
The token and the pairing code are never printed. --unpair revokes the token at the end.

Options for a run against a real server:
  --fingerprint FP        a book the account already has: resolve it by this partial MD5 and ask
                          the questions about it (no upload needed for the questions)
  --percent P --page N --pages N --xpointer XP   the reading position sent with resolve/ask
  --epub PATH --title T --authors A   the book that is uploaded if unknown, and used for highlights
  --asks explain,ask-selection,ask,recap   which questions to send (each one is a real AI call)
  --selection S --question Q   texts for the questions; --hl1 S --hl2 S texts for two highlights
  --upload-question Q     one extra question about the uploaded book (only with --fingerprint)
  --asks ""               no question at all (no AI call)
  --pull-hook CMD         run after the push with GRASPIUM_BOOK_ID set: it must create one
                          highlight in Graspium; the next sync must deliver it (pull)
  --delete-hook CMD       run with GRASPIUM_SERVER_ID set: it must delete that highlight in
                          Graspium; the next sync must answer deleted:true for it
Without --epub it builds tests/.tmp/protocol-check.epub with tests/fixtures/make-epub.sh.
v0.2 steps: PUT /position then GET /position (the push must come back as the same word and time),
GET /library and the download of one listed book (the uploaded/known one when listed) through the
transport's streamed file sink, compared by partial MD5 with the listed fingerprint and by full MD5
with --epub.
Exit code 0 when every step passed.
]]

local here = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../graspium.koplugin/?.lua;" .. here .. "/lib/?.lua;" .. package.path

local Api = require("graspium_api")
local json = require("graspium_json")
local curl = require("curl_transport")
local pmd5 = require("partial_md5")
local Ann = require("graspium_annotations")

local opts = {}
do
    local i = 1
    while i <= #arg do
        local a = arg[i]
        if a == "--unpair" or a == "--stream" then
            opts[a:sub(3)] = true
        elseif a:match("^%-%-") then
            opts[a:sub(3)] = arg[i + 1]
            i = i + 1
        end
        i = i + 1
    end
end

if not opts.base or not (opts.code or opts.token) then
    io.stderr:write("usage: luajit tests/protocol-check.lua --base URL (--code CODE | --token TOKEN) [options, see the header]\n")
    os.exit(2)
end

local tmpdir = os.getenv("GRASPIUM_TEST_TMP") or (here .. "/.tmp")
os.execute("mkdir -p '" .. tmpdir .. "'")

-- The transport ------------------------------------------------------------------------------------
local transport, transport_name = curl.transport, "curl"
if opts.transport == "luasocket" then
    -- KOReader's socketutil (frontend/socketutil.lua) is not on a desktop; this is the part
    -- graspium_http.lua uses: the block timeout of LuaSocket's http module and a table sink.
    package.preload["socketutil"] = function()
        local http, ltn12 = require("socket.http"), require("ltn12")
        local su = {}
        function su:set_timeout(block) http.TIMEOUT = block end
        function su:reset_timeout() http.TIMEOUT = 60 end
        su.table_sink = ltn12.sink.table
        su.file_sink = ltn12.sink.file
        return su
    end
    local Http = require("graspium_http")
    transport, transport_name = Http.transport, "luasocket (graspium_http.lua)"
elseif opts.transport and opts.transport ~= "curl" then
    io.stderr:write("--transport is curl or luasocket\n")
    os.exit(2)
end

local function now_ms()
    local ok, socket = pcall(require, "socket")
    if ok and socket.gettime then return socket.gettime() * 1000 end
    return os.time() * 1000
end

local results = { pass = 0, fail = 0 }
local step_started = now_ms()
local function line(ok, what, detail)
    results[ok and "pass" or "fail"] = results[ok and "pass" or "fail"] + 1
    print(string.format("%s  %-36s %6d ms  %s", ok and "PASS" or "FAIL", what, math.floor(now_ms() - step_started + 0.5), detail or ""))
    step_started = now_ms()
end
local function start() step_started = now_ms() end

local function describe(data, err)
    if data then return "ok" end
    return string.format("%s%s: %s", err.code, err.status and (" (" .. err.status .. ")") or "", Api.errorText(err))
end

local function sh_quote(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function hook(cmd, env)
    local prefix = {}
    for k, v in pairs(env) do prefix[#prefix + 1] = k .. "=" .. sh_quote(v) end
    return os.execute(table.concat(prefix, " ") .. " " .. cmd)
end

print("transport: " .. transport_name .. ", base " .. opts.base)
local client = Api.new{ base_url = opts.base, token = opts.token, transport = transport, plugin_version = "0.1.0-check" }

-- 1. Pairing
if opts.code then
    start()
    local data, err = client:call(client:pairRequest(Api.normalizeCode(opts.code) or opts.code, "protocol check", "protocol-check"))
    if data and type(data.token) == "string" and data.token ~= "" then
        client.token = data.token
        line(true, "POST /pair", "token received (" .. #data.token .. " chars), account " .. tostring(data.account_label)
            .. (type(data.account_id) == "string" and ", account_id present" or ""))
    else
        line(false, "POST /pair", describe(data, err) .. (data and " (no token in reply)" or ""))
        print(string.format("%d passed, %d failed", results.pass, results.fail))
        os.exit(1)
    end
end

-- 2. /me
do
    start()
    local data, err = client:call(client:meRequest())
    line(data ~= nil and type(data.account_label) == "string", "GET /me",
        data and string.format("account %s, plan %s, asks left %s", tostring(data.account_label), tostring(data.plan),
            json.isnull(data.asks_left_today) and "unlimited" or tostring(data.asks_left_today)) or describe(data, err))
end

-- With --fingerprint the book is real: no made-up xpointer, only what --xpointer names.
local default_xpointer = "/body/DocFragment[2]/body/p[300]/text().0"
if opts.fingerprint then default_xpointer = nil end
local position = {
    percent = tonumber(opts.percent or 0.25),
    xpointer = opts.xpointer or default_xpointer,
    page = tonumber(opts.page or 30),
    pages = tonumber(opts.pages or 120),
}

-- 3. A book the account already has, by its fingerprint alone
local ask_book
if opts.fingerprint then
    start()
    local known = { fingerprint = opts.fingerprint }
    local d, e = client:call(client:resolveRequest(known, position))
    line(d ~= nil and d.known == true and d.ready == true, "POST /book/resolve (known book)",
        d and string.format("known=%s ready=%s title %s", tostring(d.known), tostring(d.ready), tostring(d.title)) or describe(d, e))
    ask_book = known
end

-- 4. The uploaded book
local epub = opts.epub
if not epub then
    epub = tmpdir .. "/protocol-check.epub"
    os.execute("GRASPIUM_TEST_TMP='" .. tmpdir .. "' bash '" .. here .. "/fixtures/make-epub.sh' '" .. epub .. "' >/dev/null")
end
local fh = assert(io.open(epub, "rb"), "cannot open " .. epub)
local size = fh:seek("end")
fh:close()
local book = {
    fingerprint = pmd5.of(epub, tmpdir),
    title = opts.title or "Plugin Test Book",
    authors = opts.authors or "Test Author",
    file_size = size,
    path = epub,
    size = size,
    filename = epub:match("([^/]+)$"),
}
local book_position = { percent = tonumber(opts.percent or 0.25), xpointer = opts.xpointer or "/body/DocFragment[2]/body/p[300]/text().0",
    page = tonumber(opts.page or 30), pages = tonumber(opts.pages or 120) }
if not opts.fingerprint then book_position = position end
ask_book = ask_book or book

start()
local resolved, rerr = client:call(client:resolveRequest(book, book_position))
line(resolved ~= nil, "POST /book/resolve",
    resolved and string.format("fingerprint %s… known=%s ready=%s", book.fingerprint:sub(1, 8), tostring(resolved.known), tostring(resolved.ready))
    or describe(resolved, rerr))
local book_id = resolved and resolved.known and resolved.book_id or nil

-- Unknown book: ask must say book_unknown, then upload
if resolved and resolved.known == false then
    start()
    local d, e = client:call(client:askRequest{ fingerprint = book.fingerprint, position = book_position, mode = "recap" })
    line(d == nil and e.code == "book_unknown", "POST /ask (unknown book)", d and "answered although the book is unknown" or describe(d, e))

    start()
    local req = client:uploadRequest(book)
    curl.stats.max_chunk, curl.stats.chunks = 0, 0
    local up, uerr = client:call(req)
    book_id = up and up.book_id or book_id
    line(up ~= nil and up.book_id ~= nil, "POST /books (streamed multipart)",
        up and string.format("%d bytes, ready=%s%s", req.length, tostring(up.ready),
            transport_name == "curl" and string.format(", %d chunks (largest %d)", curl.stats.chunks, curl.stats.max_chunk) or "")
        or describe(up, uerr))
end

-- Wait until ready
do
    start()
    local tries, ready, last = 0, resolved and resolved.ready, nil
    local max_tries = tonumber(opts["max-polls"] or 60)
    while not ready and tries < max_tries do
        tries = tries + 1
        local d, e = client:call(client:resolveRequest(book, book_position))
        last = d and "" or describe(d, e)
        if d and d.known and d.ready then ready = true break end
        if not d then break end
        os.execute("sleep " .. tostring(opts["poll-seconds"] or 1))
    end
    line(ready == true, "POST /book/resolve (poll ready)", ready and string.format("ready after %d poll(s)", tries) or ("not ready " .. (last or "")))
end

-- 5. Asking (every one of these is a real AI call on a real server)
local ask_defs = {
    explain = { mode = "explain", selection = opts.selection or "a ledger of salt" },
    ["ask-selection"] = { mode = "ask", question = opts.question or "Why does the keeper count the ships?", selection = opts.selection or "counted the ships" },
    ask = { mode = "ask", question = opts.question or "Who is the keeper?" },
    recap = { mode = "recap" },
}
local function ask_line(label, q)
    start()
    local d, e = client:call(client:askRequest(q))
    line(d ~= nil and type(d.answer) == "string" and d.answer ~= "", label,
        d and string.format("%d chars, label %s", #d.answer, json.isnull(d.position_page_label) and "null" or tostring(d.position_page_label))
        or describe(d, e))
end
for name in (opts.asks or "explain,ask-selection,ask,recap"):gmatch("[^,]+") do
    local def = assert(ask_defs[name], "unknown ask " .. name)
    local q = { mode = def.mode, selection = def.selection, question = def.question,
        fingerprint = ask_book.fingerprint, position = ask_book == book and book_position or position, language = opts.language or "en" }
    ask_line("POST /ask (" .. name .. ")", q)
end
if opts["upload-question"] and opts.fingerprint then
    ask_line("POST /ask (uploaded book)", { mode = "ask", question = opts["upload-question"], fingerprint = book.fingerprint,
        position = book_position, language = opts.language or "en" })
end

if opts.stream then
    start()
    local req = client:askRequest{ fingerprint = ask_book.fingerprint, position = ask_book == book and book_position or position, mode = "recap", language = opts.language or "en" }
    req.headers["Accept"] = "text/event-stream"
    local d, e = client:call(req)
    line(d ~= nil and type(d.answer) == "string" and d.answer ~= "", "POST /ask (SSE)", d and (#d.answer .. " chars") or describe(d, e))
end

do
    start()
    local d, e = client:call(client:askRequest{ fingerprint = ask_book.fingerprint, position = position, mode = "explain" })
    line(d == nil and e.code == "bad_request", "POST /ask (explain without text)", d and "accepted an invalid request" or describe(d, e))
end

-- 6. Highlights, on the uploaded book
do
    local h1 = { client_id = "2026-11-23 10:00:01", text = opts.hl1 or "a ledger of salt", note = "check", chapter = "Chapter One",
        pos0 = "/body/DocFragment[2]/body/p[3]/text().80", pos1 = "/body/DocFragment[2]/body/p[3]/text().96",
        page = 1, color = "yellow", created_at = Ann.toIso("2026-11-23 10:00:01"), updated_at = Ann.toIso("2026-11-23 10:00:01"), deleted = false }
    local h2 = { client_id = "2026-11-23 10:00:02", text = opts.hl2 or "the ships that never came", note = nil, chapter = "Chapter One",
        pos0 = "/body/DocFragment[2]/body/p[4]/text().40", pos1 = "/body/DocFragment[2]/body/p[4]/text().65",
        page = 1, color = "yellow", created_at = Ann.toIso("2026-11-23 10:00:02"), updated_at = Ann.toIso("2026-11-23 10:00:02"), deleted = false }
    start()
    local d, e = client:call(client:syncRequest(book.fingerprint, { h1, h2 }, nil))
    local ok = d ~= nil and type(d.sync_time) == "string" and type(d.server_highlights) == "table"
    line(ok, "POST /highlights/sync (push 2)",
        d and string.format("accepted %s, %d from server, sync_time %s", tostring(d.accepted), #(d.server_highlights or {}), tostring(d.sync_time))
        or describe(d, e))
    local last_sync = ok and d.sync_time or nil
    if ok then
        start()
        h2.deleted = true
        h2.updated_at = Ann.toIso("2026-11-23 10:05:00")
        local d2, e2 = client:call(client:syncRequest(book.fingerprint, { h1, h2 }, last_sync))
        line(d2 ~= nil and d2.accepted == 2, "POST /highlights/sync (delete 1)",
            d2 and string.format("accepted %s, %d from server", tostring(d2.accepted), #(d2.server_highlights or {})) or describe(d2, e2))
        last_sync = d2 and d2.sync_time or last_sync
    end

    -- Pull: a highlight made in Graspium reaches the reader, and its deletion in Graspium too.
    if ok and opts["pull-hook"] and book_id then
        start()
        local hooked = hook(opts["pull-hook"], { GRASPIUM_BOOK_ID = book_id })
        local d3, e3 = client:call(client:syncRequest(book.fingerprint, { h1 }, last_sync))
        local actions = d3 and Ann.planApply(d3.server_highlights, {}, Ann.newState()) or {}
        local locate
        for _, a in ipairs(actions) do if a.kind == "locate" or a.kind == "add" then locate = a end end
        line((hooked == 0 or hooked == true) and locate ~= nil, "POST /highlights/sync (pull)",
            d3 and string.format("%d from server, plan: %s", #(d3.server_highlights or {}), locate and (locate.kind .. " " .. locate.server_id) or "nothing to place")
            or describe(d3, e3))
        if locate and opts["delete-hook"] then
            -- Place it as the plugin does (a new local datetime, remembered with its server_id).
            local state = Ann.newState()
            local item = Ann.serverToItem(locate.hl, "/body/DocFragment[3]/body/p[1]/text().0", "/body/DocFragment[3]/body/p[1]/text().9", {}, {})
            Ann.rememberApplied(state, item, locate.server_id)
            local annotations = { item }
            start()
            local deleted_hook = hook(opts["delete-hook"], { GRASPIUM_SERVER_ID = locate.server_id })
            local list = Ann.buildPush(annotations, state)
            local d4, e4 = client:call(client:syncRequest(book.fingerprint, list, d3.sync_time))
            local plan = d4 and Ann.planApply(d4.server_highlights, annotations, state) or {}
            local deletes = 0
            for _, a in ipairs(plan) do if a.kind == "delete" then deletes = deletes + 1 end end
            line((deleted_hook == 0 or deleted_hook == true) and deletes == 1, "POST /highlights/sync (deleted in Graspium)",
                d4 and string.format("%d from server, plan: %d delete(s)", #(d4.server_highlights or {}), deletes) or describe(d4, e4))
        end
    end
end

-- 7. Reading position both ways, the library and one download (plugin v0.2)
local function file_md5(path)
    local p = io.popen("md5 -q '" .. path .. "' 2>/dev/null || md5sum '" .. path .. "' | cut -d' ' -f1")
    local out = p:read("*a"):gsub("%s+", "")
    p:close()
    return out
end
do
    local pos_book = (book_id and book) or ask_book
    local pos = pos_book == book and book_position or position
    start()
    local d, e = client:call(client:positionPutRequest(pos_book.fingerprint, pos))
    local pushed = d ~= nil and d.known == true and type(d.status) == "string"
    line(pushed, "PUT /position", d and string.format("status %s, word %s, updated_at_ms %s", tostring(d.status), tostring(d.word),
        tostring(d.updated_at_ms)) or describe(d, e))
    start()
    local g, ge = client:call(client:positionGetRequest(pos_book.fingerprint))
    local p = g and type(g.position) == "table" and g.position or nil
    -- Right after our own push Graspium's position is ours: same word, same time (what the plugin
    -- recognises as its own and does not jump to).
    local echo = p and pushed and p.word == d.word and p.updated_at_ms == d.updated_at_ms
    line(g ~= nil and g.known == true and (p == nil or type(p.xpointer) == "string") and (not pushed or not p or echo), "GET /position",
        g and (p and string.format("word %s, %s, xpointer %s", tostring(p.word), echo and "= the push (echo)" or "differs from the push",
            tostring(p.xpointer)) or "position null (seed or no anchors)") or describe(g, ge))

    start()
    local lib, le = client:call(client:libraryRequest())
    local entry
    for _, b in ipairs(lib and lib.books or {}) do
        if b.fingerprint == book.fingerprint then entry = b end
    end
    if not entry and lib and lib.books then
        for _, b in ipairs(lib.books) do if type(b.fingerprint) == "string" then entry = b break end end
    end
    line(lib ~= nil and type(lib.books) == "table", "GET /library", lib and string.format("%d of %s books, %s", #lib.books,
        tostring(lib.total), entry and ("downloading “" .. tostring(entry.filename) .. "”") or "no book with a fingerprint") or describe(lib, le))
    if entry then
        start()
        local dest = tmpdir .. "/protocol-check-download.epub"
        os.remove(dest)
        local req = client:fileRequest(entry.id, dest)
        req.timeouts = { block = 30, total = 300 }
        local status, headers, _body, terr = transport(req)
        local f = io.open(dest, "rb")
        local size = f and f:seek("end") or 0
        if f then f:close() end
        local fp = f and pmd5.of(dest, tmpdir) or nil
        local same_fp = fp == entry.fingerprint
        local same_md5 = entry.fingerprint ~= book.fingerprint or (f and file_md5(dest) == file_md5(epub))
        line(status == 200 and f ~= nil and same_fp and same_md5 and not io.open(dest .. ".part", "rb"),
            "GET /library/:id/file",
            status and string.format("%d bytes, fingerprint %s Graspium's%s, %s", size, same_fp and "=" or "≠",
                entry.fingerprint == book.fingerprint and (same_md5 and ", MD5 = the uploaded file" or ", MD5 ≠ the uploaded file") or "",
                tostring(headers and headers["content-disposition"])) or ("transport: " .. tostring(terr)))
    end
end

-- 8. A wrong token is refused with a sentence
do
    start()
    local bad = Api.new{ base_url = opts.base, token = "not-a-real-token", transport = transport }
    local d, e = bad:call(bad:meRequest())
    line(d == nil and e.code == "unauthorized" and e.message ~= nil, "GET /me (bad token)", d and "accepted a bad token" or describe(d, e))
end

-- 9. Unpair
if opts.unpair then
    start()
    local d, e = client:call(client:unpairRequest())
    line(d ~= nil, "DELETE /session", d and "token revoked" or describe(d, e))
    start()
    local d2, e2 = client:call(client:meRequest())
    line(d2 == nil and e2.code == "unauthorized", "GET /me (after unpair)", d2 and "token still works" or describe(d2, e2))
end

print(string.format("%d passed, %d failed", results.pass, results.fail))
os.exit(results.fail == 0 and 0 or 1)
