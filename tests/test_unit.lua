-- graspium.koplugin: unit tests of the pure modules.
-- Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later
--   luajit tests/test_unit.lua            (run from koreader-plugin/)

local here = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."
local T = dofile(here .. "/lib/testlib.lua")
T.setup_paths(here)

local json = require("graspium_json")
local Api = require("graspium_api")
local Bgjob = require("graspium_bgjob")
local Ann = require("graspium_annotations")

print("JSON (" .. json.backend .. ")")

T.test("encodes nested values with null and sorted keys", function()
    local s = json.encode({ b = 1, a = { json.null, true, "x\n\"y\"" }, c = 0.25 })
    T.eq(s, '{"a":[null,true,"x\\n\\"y\\""],"b":1,"c":0.25}')
end)

T.test("empty array marked with json.array stays []", function()
    T.eq(json.encode({ list = json.array({}) }), '{"list":[]}')
end)

T.test("decodes unicode escapes and surrogate pairs", function()
    local v = json.decode('{"t":"\\u00e9\\u201c\\ud83d\\ude00","n":-1.5e2,"z":null}')
    T.eq(v.t, "é“😀")
    T.eq(v.n, -150)
    T.ok(json.isnull(v.z))
end)

T.test("rejects trailing garbage", function()
    T.ok(not pcall(json.decode, '{"a":1} x'))
end)

print("API requests")

local function client(token)
    return Api.new{ base_url = "http://127.0.0.1:1/", token = token, plugin_version = "0.1.0" }
end

T.test("normalizeCode accepts 8 characters, uppercases, strips spaces and dashes", function()
    T.eq(Api.normalizeCode("k7m2-q9xa"), "K7M2Q9XA")
    T.eq(Api.normalizeCode(" K7M2 Q9XA "), "K7M2Q9XA")
    T.eq(Api.normalizeCode("K7M2Q9X"), nil)
    T.eq(Api.normalizeCode("K7M2Q9XA1"), nil)
    T.eq(Api.normalizeCode("K7M2Q9X!"), nil)
end)

T.test("normalizeBaseUrl trims, adds https, drops trailing slash", function()
    T.eq(Api.normalizeBaseUrl(" graspium.com/ "), "https://graspium.com")
    T.eq(Api.normalizeBaseUrl("http://localhost:3000///"), "http://localhost:3000")
    T.eq(Api.normalizeBaseUrl(""), "https://graspium.com")
    T.eq(Api.normalizeBaseUrl(nil), "https://graspium.com")
end)

T.test("plain http only for a local dev server; any other host gets https (token never in clear)", function()
    T.eq(Api.normalizeBaseUrl("http://graspium.com"), "https://graspium.com")
    T.eq(Api.normalizeBaseUrl("HTTP://evil.example:8080/x/"), "https://evil.example:8080/x")
    T.eq(Api.normalizeBaseUrl("http://192.168.1.20:3000"), "http://192.168.1.20:3000")
    T.eq(Api.normalizeBaseUrl("http://10.0.0.5:3000"), "http://10.0.0.5:3000")
    T.eq(Api.normalizeBaseUrl("http://172.20.1.1"), "http://172.20.1.1")
    T.eq(Api.normalizeBaseUrl("http://172.40.1.1"), "https://172.40.1.1")
    T.eq(Api.normalizeBaseUrl("http://my-app.localhost:8080"), "http://my-app.localhost:8080")
    T.eq(Api.normalizeBaseUrl("http://macbook.local:3000"), "http://macbook.local:3000")
    T.eq(Api.normalizeBaseUrl("http://127.0.0.1:8797"), "http://127.0.0.1:8797")
    T.eq(Api.normalizeBaseUrl("http://0127.0.0.1"), "https://0127.0.0.1")
    T.eq(Api.normalizeBaseUrl("http://010.1.2.3"), "https://010.1.2.3")
end)

T.test("resolve sends the file size the plugin knows as `size`", function()
    local b = json.decode(client("t"):resolveRequest({ fingerprint = "fp", size = 183007 }, nil).body)
    T.eq(b.file_size, 183007)
end)

T.test("pair request has no Authorization and the contract fields", function()
    local req = client("secret"):pairRequest("K7M2Q9XA", "Kobo spaBW", "Kobo_spaBW")
    T.eq(req.method, "POST")
    T.eq(req.url, "http://127.0.0.1:1/api/koreader/plugin/v1/pair")
    T.eq(req.headers.Authorization, nil)
    T.eq(req.headers["X-Graspium-Token"], nil)
    local b = json.decode(req.body)
    T.eq(b.code, "K7M2Q9XA")
    T.eq(b.device_name, "Kobo spaBW")
    T.eq(b.device_model, "Kobo_spaBW")
    T.eq(b.plugin_version, "0.1.0")
    T.eq(req.headers["Content-Length"], tostring(#req.body))
end)

T.test("authenticated requests carry X-Graspium-Token, never Authorization", function()
    local h = client("abc"):meRequest().headers
    T.eq(h["X-Graspium-Token"], "abc")
    T.eq(h.Authorization, nil)
    T.eq(client("abc"):unpairRequest().method, "DELETE")
end)

T.test("explain sends the selection and a null question", function()
    local req = client("t"):askRequest{ fingerprint = "fp", mode = "explain", selection = "ledger of salt",
        question = "ignored", position = { percent = 0.42, xpointer = "/body/p[3]/text().5", page = 12, pages = 300 }, language = "de" }
    local b = json.decode(req.body)
    T.eq(b.mode, "explain")
    T.eq(b.selection, "ledger of salt")
    T.ok(json.isnull(b.question))
    T.eq(b.position.percent, 0.42)
    T.eq(b.position.xpointer, "/body/p[3]/text().5")
    T.eq(b.position.page, 12)
    T.eq(b.language, "de")
    T.contains(req.body, '"question":null')
end)

T.test("percent is always sent: from page/pages when missing, clamped to 0..1", function()
    local b = json.decode(client("t"):askRequest{ fingerprint = "fp", mode = "recap", position = { page = 30, pages = 120 } }.body)
    T.eq(b.position.percent, 0.25)
    b = json.decode(client("t"):askRequest{ fingerprint = "fp", mode = "recap", position = { percent = 1.02 } }.body)
    T.eq(b.position.percent, 1)
    b = json.decode(client("t"):resolveRequest({ fingerprint = "fp" }, nil).body)
    T.eq(b.position.percent, 0)
end)

T.test("recap drops selection and question; missing position fields become null", function()
    local req = client("t"):askRequest{ fingerprint = "fp", mode = "recap", selection = "x", question = "y",
        position = { percent = 0.5 } }
    T.contains(req.body, '"selection":null')
    T.contains(req.body, '"question":null')
    T.contains(req.body, '"xpointer":null')
    T.contains(req.body, '"language":null')
end)

T.test("unknown mode is a programming error", function()
    T.ok(not pcall(function() client("t"):askRequest{ mode = "summarize", fingerprint = "fp" } end))
end)

T.test("sync request keeps every contract key, nulls included, and [] for no highlights", function()
    local req = client("t"):syncRequest("fp", {}, nil)
    T.contains(req.body, '"highlights":[]')
    T.contains(req.body, '"last_sync":null')
    req = client("t"):syncRequest("fp", { { client_id = "2026-11-23 10:00:00", text = "a", pos0 = "/a", pos1 = "/b",
        created_at = "2026-11-23T09:00:00Z", updated_at = "2026-11-23T09:00:00Z", deleted = false } }, "2026-11-22T00:00:00Z")
    local b = json.decode(req.body)
    local h = b.highlights[1]
    for _, k in ipairs({ "note", "chapter", "page", "color" }) do
        T.ok(json.isnull(h[k]), k .. " should be null")
        T.contains(req.body, '"' .. k .. '":null')
    end
    T.eq(h.deleted, false)
    T.eq(h.server_id, nil, "no server_id key for the reader's own highlight")
    T.ok(not req.body:find("server_id", 1, true))
    T.eq(b.last_sync, "2026-11-22T00:00:00Z")
    req = client("t"):syncRequest("fp", { { client_id = "2026-11-23 10:00:00", server_id = 42, text = "a", pos0 = "/a", pos1 = "/b",
        created_at = "x", updated_at = "x", deleted = false } }, nil)
    T.eq(json.decode(req.body).highlights[1].server_id, "42")
end)

print("API responses")

T.test("200 JSON is returned as data", function()
    local d = Api.parseResponse(200, { ["Content-Type"] = "application/json" }, '{"answer":"hi"}')
    T.eq(d.answer, "hi")
end)

T.test("204 with empty body is success", function()
    local d, err = Api.parseResponse(204, {}, "")
    T.ok(d and not err)
end)

T.test("error body: code from `error`, sentence from `message`", function()
    local d, err = Api.parseResponse(404, {}, '{"error":"book_unknown","message":"We do not know it."}')
    T.eq(d, nil)
    T.eq(err.code, "book_unknown")
    T.eq(err.message, "We do not know it.")
    T.eq(Api.errorText(err), "We do not know it.")
end)

T.test("limit_reached and rate_limited are told apart by `error`, both 429", function()
    local _, e1 = Api.parseResponse(429, {}, '{"error":"limit_reached","message":"10 questions a day on Free.","limit":10,"used":10}')
    T.eq(e1.code, "limit_reached")
    T.eq(e1.message, "10 questions a day on Free.")
    local _, e2 = Api.parseResponse(429, { ["Retry-After"] = "7" }, '{"error":"rate_limited","message":"Slow down."}')
    T.eq(e2.code, "rate_limited")
    T.eq(e2.retry_after, 7)
end)

T.test("503 answer_failed / server_error", function()
    local _, e1 = Api.parseResponse(503, {}, '{"error":"answer_failed","message":"Try again, not counted."}')
    T.eq(e1.code, "answer_failed")
    T.eq(Api.errorText(e1), "Try again, not counted.")
    local _, e2 = Api.parseResponse(503, {}, "")
    T.eq(e2.code, "server_error")
    T.contains(Api.errorText(e2), "try again later")
end)

T.test("a 403 without the API's body is not `unauthorized` (a proxy must not disconnect the reader)", function()
    local _, err = Api.parseResponse(403, { ["content-type"] = "text/html" }, "<html>Forbidden</html>")
    T.eq(err.code, "server")
    local _, e2 = Api.parseResponse(401, {}, '{"error":"unauthorized","message":"Pair again."}')
    T.eq(e2.code, "unauthorized")
end)

T.test("HTML error page falls back to a plain sentence", function()
    local _, err = Api.parseResponse(502, { ["content-type"] = "text/html" }, "<html>Bad gateway</html>")
    T.eq(err.code, "server")
    T.eq(err.message, nil)
    T.contains(Api.errorText(err), "Graspium had a problem")
end)

T.test("no status: timeout vs network", function()
    local _, e1 = Api.parseResponse(nil, nil, nil, "timeout")
    T.eq(e1.code, "timeout")
    local _, e2 = Api.parseResponse(nil, nil, nil, "host or service not provided, or not known")
    T.eq(e2.code, "network")
end)

T.test("2xx with unreadable body is bad_response", function()
    local _, err = Api.parseResponse(200, {}, "not json")
    T.eq(err.code, "bad_response")
end)

T.test("SSE body is joined into the answer", function()
    local body = 'data: {"delta":"Hello "}\n\ndata: {"delta":"world"}\r\n\r\ndata: [DONE]\n\n'
    local d = Api.parseResponse(200, { ["Content-Type"] = "text/event-stream" }, body)
    T.eq(d.answer, "Hello world")
end)

T.test("SSE reset discards the text so far", function()
    local body = 'data: {"delta":"Let me look"}\n\ndata: {"reset":true}\n\ndata: {"delta":"The answer."}\n\ndata: [DONE]\n\n'
    local d = Api.parseResponse(200, { ["Content-Type"] = "text/event-stream" }, body)
    T.eq(d.answer, "The answer.")
end)

T.test("SSE error event becomes an error", function()
    local body = 'data: {"error":"limit_reached","message":"No questions left."}\n\n'
    local d, err = Api.parseResponse(200, { ["content-type"] = "text/event-stream; charset=utf-8" }, body)
    T.eq(d, nil)
    T.eq(err.code, "limit_reached")
    T.eq(err.message, "No questions left.")
end)

print("Multipart upload")

local tmpdir = os.getenv("GRASPIUM_TEST_TMP") or "/tmp"

T.test("multipart body is byte-exact, length matches, chunks never exceed 64 KiB", function()
    local path = tmpdir .. "/graspium-unit-mp.bin"
    local f = assert(io.open(path, "wb"))
    local pieces = {}
    for i = 1, 12000 do pieces[#pieces + 1] = string.format("%07d-binary\0\255\r\n", i) end
    local content = table.concat(pieces)
    f:write(content)
    f:close()
    local mp = Api.multipart({ { "fingerprint", "fp" }, { "title", 'A "quoted"\ntitle' } },
        { field = "file", path = path, filename = "b.epub", content_type = "application/epub+zip", size = #content }, "BOUNDARY")
    local src = mp.open_source()
    local out, max, n = {}, 0, 0
    while true do
        local c = src()
        if not c then break end
        n = n + 1
        if #c > max then max = #c end
        out[#out + 1] = c
    end
    local body = table.concat(out)
    T.eq(#body, mp.length, "declared length")
    T.ok(max <= 64 * 1024, "chunk larger than 64 KiB: " .. max)
    T.ok(n >= 4, "expected several chunks, got " .. n)
    local expected = "--BOUNDARY\r\nContent-Disposition: form-data; name=\"fingerprint\"\r\n\r\nfp\r\n"
        .. "--BOUNDARY\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nA \"quoted\"\ntitle\r\n"
        .. "--BOUNDARY\r\nContent-Disposition: form-data; name=\"file\"; filename=\"b.epub\"\r\n"
        .. "Content-Type: application/epub+zip\r\n\r\n" .. content .. "\r\n--BOUNDARY--\r\n"
    T.eq(body == expected, true, "body bytes")
    -- A second source starts from the beginning again (retry after a failed attempt).
    local again = mp.open_source()
    T.eq(again():sub(1, 10), "--BOUNDARY")
    os.remove(path)
end)

T.test("missing file surfaces an error from the source", function()
    local mp = Api.multipart({}, { field = "file", path = tmpdir .. "/does-not-exist.epub", filename = "x", size = 0 })
    local src = mp.open_source()
    src()
    local chunk, err = src()
    T.eq(chunk, nil)
    T.contains(err, "cannot open file")
end)

T.test("upload request carries Content-Type with boundary and Content-Length", function()
    local path = tmpdir .. "/graspium-unit-up.epub"
    local f = assert(io.open(path, "wb")); f:write("PK1234"); f:close()
    local req = client("t"):uploadRequest{ fingerprint = "fp", title = "T", authors = "A", path = path, size = 6, filename = "x.epub" }
    T.contains(req.headers["Content-Type"], "multipart/form-data; boundary=")
    T.eq(req.headers["Content-Length"], tostring(req.length))
    T.eq(req.headers["X-Graspium-Token"], "t")
    T.eq(req.body, nil)
    os.remove(path)
end)

print("Background job frames")

T.test("frames survive arbitrary chunk boundaries", function()
    local stream = Bgjob.encodeFrame("progress", '{"v":{"sent":1}}') .. Bgjob.encodeFrame("progress", "")
        .. Bgjob.encodeFrame("result", '{"v":"line1\\nline2 é"}')
    local r = Bgjob.newFrameReader()
    local got = {}
    for i = 1, #stream, 3 do
        r.feed(stream:sub(i, i + 2))
        while true do
            local k, p = r.next()
            if not k then break end
            got[#got + 1] = k .. "=" .. p
        end
    end
    T.eq(#got, 3)
    T.eq(got[1], 'progress={"v":{"sent":1}}')
    T.eq(got[2], "progress=")
    T.eq(got[3], 'result={"v":"line1\\nline2 é"}')
    T.eq(r.pending(), 0)
end)

T.test("corrupt frame header is reported, not looped on", function()
    local r = Bgjob.newFrameReader()
    r.feed("garbage\n")
    local k = r.next()
    T.eq(k, "error")
    T.eq(r.next(), nil)
end)

print("Annotations")

T.test("local datetime -> ISO with the device offset -> local round trip", function()
    for _, dt in ipairs({ "2026-07-14 21:05:09", "2026-01-02 03:04:05", "2026-11-23 10:00:01" }) do
        local iso = Ann.toIso(dt)
        T.ok(iso:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d[%+%-]%d%d:%d%d$"), iso)
        T.eq(iso:sub(1, 19), dt:gsub(" ", "T"), "wall time kept")
        T.eq(Ann.isoToLocal(iso), dt)
    end
    T.eq(Ann.isoToLocal("2026-01-02T03:04:05.123Z"), Ann.isoToLocal("2026-01-02T03:04:05Z"))
    T.eq(Ann.isoToLocal("2026-01-02T05:04:05+02:00"), Ann.isoToLocal("2026-01-02T03:04:05Z"))
    T.eq(Ann.toIso("garbage"), nil)
end)

T.test("toIso uses the offset of that date, not of today (DST)", function()
    local summer, winter = Ann.toIso("2026-07-01 12:00:00"), Ann.toIso("2026-01-01 12:00:00")
    local tz = os.getenv("TZ") or ""
    if tz == "America/Los_Angeles" then
        T.eq(summer:sub(-6), "-07:00")
        T.eq(winter:sub(-6), "-08:00")
    elseif tz == "UTC" then
        T.eq(summer:sub(-6), "+00:00")
    elseif tz == "Australia/Adelaide" then
        T.eq(summer:sub(-6), "+09:30")
        T.eq(winter:sub(-6), "+10:30")
    end
end)

local function hl(dt, extra)
    local h = { datetime = dt, drawer = "lighten", color = "yellow", text = "text " .. dt,
        pos0 = "/body/DocFragment[2]/p[" .. dt:sub(-2) .. "]/text().0", pos1 = "/body/DocFragment[2]/p[" .. dt:sub(-2) .. "]/text().20",
        chapter = "Chapter One", pageno = 7 }
    for k, v in pairs(extra or {}) do h[k] = v end
    return h
end

T.test("buildPush maps every highlight and skips page bookmarks and PDF highlights", function()
    local anns = {
        hl("2026-11-01 10:00:01", { note = "my note", datetime_updated = "2026-11-02 10:00:00" }),
        { datetime = "2026-11-01 10:00:02", page = "/body/x", text = "in Chapter One" }, -- page bookmark
        { datetime = "2026-11-01 10:00:03", drawer = "lighten", pos0 = { page = 1, x = 1, y = 1 }, pos1 = { page = 1, x = 2, y = 2 } }, -- PDF
    }
    local list, stats = Ann.buildPush(anns, Ann.newState())
    T.eq(#list, 1)
    T.eq(stats.live, 1)
    T.eq(stats.skipped, 1)
    local h = list[1]
    T.eq(h.client_id, "2026-11-01 10:00:01")
    T.eq(h.server_id, nil)
    T.eq(h.note, "my note")
    T.eq(h.chapter, "Chapter One")
    T.eq(h.page, 7)
    T.eq(h.deleted, false)
    T.eq(h.created_at, Ann.toIso("2026-11-01 10:00:01"))
    T.eq(h.updated_at, Ann.toIso("2026-11-02 10:00:00"))
end)

T.test("a pushed highlight that is gone is sent as deleted until a sync succeeds", function()
    local state = Ann.newState()
    local a, b = hl("2026-11-01 10:00:01"), hl("2026-11-01 10:00:02")
    local list = Ann.buildPush({ a, b }, state)
    Ann.commitPush(state, list, "2026-11-23T00:00:00Z")
    T.eq(state.last_sync, "2026-11-23T00:00:00Z")
    local list2, stats2 = Ann.buildPush({ a }, state)
    T.eq(stats2.deleted, 1)
    T.eq(list2[2].client_id, "2026-11-01 10:00:02")
    T.eq(list2[2].deleted, true)
    T.eq(list2[2].pos0, b.pos0)
    -- failed sync: nothing committed, the tombstone is built again
    local _, again = Ann.buildPush({ a }, state)
    T.eq(again.deleted, 1)
    Ann.commitPush(state, list2, nil)
    T.eq(state.known["2026-11-01 10:00:02"], nil)
    local _, stats3 = Ann.buildPush({ a }, state)
    T.eq(stats3.deleted, 0)
end)

T.test("all highlights gone: automatic sync holds deletions, manual sync sends them", function()
    local state = Ann.newState()
    Ann.commitPush(state, (Ann.buildPush({ hl("2026-11-01 10:00:01") }, state)), nil)
    local list, stats = Ann.buildPush({}, state)
    T.eq(#list, 0)
    T.eq(stats.deletions_held, true)
    local list2, stats2 = Ann.buildPush({}, state, { force = true })
    T.eq(#list2, 1)
    T.eq(stats2.deleted, 1)
end)

T.test("planApply: updates, deletions, additions, text to locate", function()
    local state = Ann.newState()
    local mine = hl("2026-11-01 10:00:01", { note = "old" })
    local other = hl("2026-11-01 10:00:05")
    local placed = hl("2026-11-01 10:00:07") -- came from Graspium earlier, server_id g7
    Ann.rememberApplied(state, placed, "g7")
    local anns = { mine, other, placed }
    local actions = Ann.planApply({
        { server_id = "s1", client_id = "2026-11-01 10:00:01", text = "x", note = "new", color = "blue", pos0 = json.null, pos1 = json.null },
        { server_id = "opaque-9", client_id = "2026-11-01 10:00:05", deleted = true },
        { server_id = "g7", client_id = json.null, deleted = true },
        { server_id = "g8", client_id = json.null, text = "made on the web", pos0 = json.null, pos1 = json.null, near_xpointer = "/body/p[20]" },
        { server_id = "g9", client_id = json.null, text = "", pos0 = json.null },
        { server_id = "g10", client_id = json.null, text = "has xpointers", pos0 = "/a", pos1 = "/b" },
        { server_id = "s2", client_id = "2026-01-01 00:00:00", text = "gone locally", pos0 = json.null },
        { client_id = json.null, text = "no id at all" },
    }, anns, state)
    local kinds = {}
    for _, a in ipairs(actions) do kinds[#kinds + 1] = a.kind end
    T.eq(table.concat(kinds, ","), "update,delete,delete,locate,skip,add,skip,skip")
    T.eq(actions[1].index, 1)
    T.eq(actions[1].note, "new")
    T.eq(actions[1].color, "blue")
    T.eq(actions[2].index, 3, "deletes from the end")
    T.eq(actions[2].client_id, "2026-11-01 10:00:07")
    T.eq(actions[3].index, 2)
    T.eq(actions[4].server_id, "g8")
    T.eq(actions[4].near, "/body/p[20]")
end)

T.test("two deletions naming one annotation delete it once, never its neighbour", function()
    local state = Ann.newState()
    local a = hl("2026-11-01 10:00:01")
    local placed = hl("2026-11-01 10:00:07")
    Ann.rememberApplied(state, placed, "g7")
    local actions = Ann.planApply({
        { server_id = "g7", client_id = json.null, deleted = true },
        { server_id = "opaque", client_id = "2026-11-01 10:00:07", deleted = true },
    }, { a, placed }, state)
    T.eq(#actions, 1)
    T.eq(actions[1].index, 2)
end)

T.test("a placed Graspium highlight is pushed with its server_id and not placed twice", function()
    local state = Ann.newState()
    local taken = { ["2026-11-20 10:00:00"] = true }
    local srv = { server_id = "g3", text = "  made on the web ", created_at = "2026-11-20T10:00:00Z", color = "blue" }
    local item = Ann.serverToItem(srv, "/a", "/b", { drawer = "underscore" }, taken)
    T.eq(item.text, "made on the web")
    T.eq(item.drawer, "underscore")
    T.eq(item.color, "blue")
    Ann.rememberApplied(state, item, "g3")
    -- deleted on the reader before any push: still a tombstone with the server_id
    local early = Ann.buildPush({}, state, { force = true })
    T.eq(early[1].deleted, true)
    T.eq(early[1].server_id, "g3")
    local list = Ann.buildPush({ item }, state)
    T.eq(#list, 1)
    T.eq(list[1].client_id, item.datetime)
    T.eq(list[1].server_id, "g3")
    Ann.commitPush(state, list, nil)
    T.eq(state.known[item.datetime].server_id, "g3")
    local actions = Ann.planApply({ { server_id = "g3", client_id = json.null, text = "made on the web", pos0 = json.null, color = "blue" } }, { item }, state)
    T.eq(#actions, 0)
    -- deleting it locally sends the tombstone with the server_id
    local tomb = Ann.buildPush({}, state, { force = true })
    T.eq(tomb[1].deleted, true)
    T.eq(tomb[1].server_id, "g3")
end)

T.test("forBook: the same book keeps its state, a re-added book (new book_id) starts over", function()
    local state = Ann.newState()
    local item = Ann.serverToItem({ server_id = "g1", text = "t", created_at = "2026-11-20T10:00:00Z" }, "/a", "/b", {}, {})
    Ann.rememberApplied(state, item, "g1")
    state.last_sync = "2026-11-23T00:00:00Z"
    state.unplaced["g9"] = true
    state.account_id = "acct-a"
    local s1, reset1 = Ann.forBook(state, "book-1")
    T.eq(reset1, false, "first book_id seen: stored, nothing reset")
    T.eq(s1.book_id, "book-1")
    local s2, reset2 = Ann.forBook(s1, "book-1")
    T.eq(reset2, false)
    T.eq(s2.server[item.datetime], "g1")
    local s3, reset3 = Ann.forBook(s2, nil)
    T.eq(reset3, false, "an answer without book_id changes nothing")
    T.eq(s3.server[item.datetime], "g1")
    local fresh, reset4 = Ann.forBook(s3, "book-2")
    T.eq(reset4, true)
    T.eq(fresh.book_id, "book-2")
    T.eq(fresh.account_id, "acct-a", "the account stays")
    T.eq(fresh.last_sync, nil)
    T.eq(next(fresh.server), nil)
    T.eq(next(fresh.known), nil)
    T.eq(next(fresh.unplaced), nil)
    -- after the reset the highlight goes up without a server_id and nothing is sent as deleted
    local list = Ann.buildPush({ item }, fresh, { force = true })
    T.eq(#list, 1)
    T.eq(list[1].server_id, nil)
    T.eq(list[1].deleted, false)
end)

T.test("an unknown server_id answered deleted (same account, same book) deletes the annotation", function()
    local state = Ann.newState()
    local item = Ann.serverToItem({ server_id = "g1", text = "t", created_at = "2026-11-20T10:00:00Z" }, "/a", "/b", {}, {})
    Ann.rememberApplied(state, item, "g1")
    local actions = Ann.planApply({ { server_id = "g1", client_id = item.datetime, deleted = true } }, { item }, state)
    T.eq(#actions, 1)
    T.eq(actions[1].kind, "delete")
end)

T.test("a note Graspium had to cut never overwrites the longer note on the reader", function()
    local long = string.rep("a", 30) .. " the end"
    local item = hl("2026-11-01 10:00:01", { note = long, color = "yellow" })
    local cut = long:sub(1, 30)
    local keep = Ann.planApply({ { server_id = "s1", client_id = item.datetime, note = cut, note_truncated = true, color = "yellow" } }, { item }, Ann.newState())
    T.eq(#keep, 0, "same note, cut: no update")
    local recolour = Ann.planApply({ { server_id = "s1", client_id = item.datetime, note = cut, note_truncated = true, color = "green" } }, { item }, Ann.newState())
    T.eq(recolour[1].kind, "update")
    T.eq(recolour[1].note, long, "a colour change keeps the full note")
    T.eq(recolour[1].color, "green")
    local edited = Ann.planApply({ { server_id = "s1", client_id = item.datetime, note = "rewritten in Graspium", color = "yellow" } }, { item }, Ann.newState())
    T.eq(edited[1].note, "rewritten in Graspium", "a real edit in Graspium still arrives")
end)

T.test("forAccount: another account starts the book's sync state over", function()
    local state = Ann.newState()
    state.known["2026-11-01 10:00:01"] = { text = "x" }
    state.server["2026-11-01 10:00:01"] = "g1"
    state.last_sync = "2026-11-23T00:00:00Z"
    state = Ann.forAccount(state, "acct-a")
    T.eq(state.account_id, "acct-a")
    T.eq(state.server["2026-11-01 10:00:01"], "g1", "same account (first seen): kept")
    T.eq(Ann.forAccount(state, "acct-a").last_sync, "2026-11-23T00:00:00Z")
    T.eq(Ann.forAccount(state, nil).last_sync, "2026-11-23T00:00:00Z", "no account id from an older server: kept")
    local other = Ann.forAccount(state, "acct-b")
    T.eq(other.account_id, "acct-b")
    T.eq(other.last_sync, nil)
    T.eq(next(other.known), nil)
    T.eq(next(other.server), nil)
    -- nothing of the old account is pushed as a deletion to the new one
    T.eq(#Ann.buildPush({}, other, { force = true }), 0)
end)

T.test("serverToItem picks a free datetime", function()
    local dt = Ann.isoToLocal("2026-11-20T10:00:00Z")
    local taken = { [dt] = true }
    local item = Ann.serverToItem({ text = "t", created_at = "2026-11-20T10:00:00Z" }, "/a", "/b", {}, taken)
    T.ok(item.datetime ~= dt)
    T.ok(taken[item.datetime])
end)

T.test("searchPatterns: short text as is, long text as prefix and suffix", function()
    local p, s = Ann.searchPatterns("  a   short\n text ")
    T.eq(p, "a short text")
    T.eq(s, nil)
    local long = string.rep("word ", 100)
    local p2, s2 = Ann.searchPatterns(long, 50)
    T.ok(#p2 <= 50 and #s2 <= 50)
    T.ok(not p2:match("%s$") and not s2:match("^%s"))
end)

print("Library, position, Wi-Fi (v0.2)")
local Library = require("graspium_library")
local Position = require("graspium_position")
local Wifi = require("graspium_wifi")

T.test("position and library requests: method, path, fingerprint encoded, download goes to disk", function()
    local c = Api.new{ base_url = "https://graspium.com", token = "grk_x" }
    local g = c:positionGetRequest("59d481d168cca6267322f150c5f6a2a3")
    T.eq(g.method, "GET")
    T.eq(g.url, "https://graspium.com/api/koreader/plugin/v1/position?fingerprint=59d481d168cca6267322f150c5f6a2a3")
    T.eq(g.headers["X-Graspium-Token"], "grk_x")
    local put = c:positionPutRequest("59d481d168cca6267322f150c5f6a2a3", { page = 5, pages = 10, xpointer = "/body/x" })
    T.eq(put.method, "PUT")
    local body = json.decode(put.body)
    T.eq(body.position.percent, 0.5)
    T.eq(body.position.xpointer, "/body/x")
    T.eq(c:libraryRequest().url, "https://graspium.com/api/koreader/plugin/v1/library")
    local f = c:fileRequest("11111111-2222-4333-8444-555555555555", "/mnt/onboard/Graspium/A - B.epub")
    T.eq(f.url, "https://graspium.com/api/koreader/plugin/v1/library/11111111-2222-4333-8444-555555555555/file")
    T.eq(f.sink_path, "/mnt/onboard/Graspium/A - B.epub")
    T.eq(f.body, nil)
end)

T.test("safeName: FAT-safe, .epub once, cut at a character boundary", function()
    T.eq(Library.safeName("Der Process - Franz Kafka.epub"), "Der Process - Franz Kafka.epub")
    T.eq(Library.safeName('A/B: "C"? 100%'), "A B C 100.epub")
    T.eq(Library.safeName(""), "book.epub")
    local long = Library.safeName(string.rep("ä", 100))
    T.ok(#long <= 125)
    T.ok(long:match("%.epub$"))
    T.ok(not long:sub(1, -6):match("[\192-\255]$"), "no cut UTF-8 lead byte at the end")
end)

local function lib_ctx(over)
    local files = over.files or {}
    local ctx = {
        dir = "/books/Graspium",
        have_fp = over.have_fp or {},
        downloaded = over.downloaded or {},
        exists = function(p) return files[p] and files[p].size or nil end,
        fingerprint_of = function(p) return files[p] and files[p].fp end,
        free_bytes = over.free_bytes,
        max_count = over.max_count,
        max_bytes = over.max_bytes,
    }
    return ctx
end

T.test("plan: skips books on the reader (registry, fingerprint, same file in place), names the rest", function()
    local books = {
        { id = "a", title = "A", author = "X", fingerprint = "fa", size = 1000, filename = "A - X.epub" },
        { id = "b", title = "B", fingerprint = "fb", size = 1000, filename = "B.epub" },
        { id = "c", title = "C", fingerprint = "fc", size = 1000, filename = "C.epub" },
        { id = "d", title = "D", fingerprint = "fd", size = 1000, filename = "D.epub" },
        { id = "e", title = "E", fingerprint = nil, size = nil, filename = "E.epub" },
    }
    local plan, adopt, counts = Library.plan(books, lib_ctx{
        downloaded = { a = { path = "/books/Graspium/A - X.epub", fp = "fa" } },
        have_fp = { fb = true },
        files = {
            ["/books/Graspium/A - X.epub"] = { size = 1000, fp = "fa" },
            ["/books/Graspium/C.epub"] = { size = 1000, fp = "fc" },
            ["/books/Graspium/D.epub"] = { size = 999, fp = "other" },
        },
    })
    T.eq(counts.have, 3)
    T.eq(#adopt, 1)
    T.eq(adopt[1].book.id, "c")
    T.eq(#plan, 2)
    T.eq(plan[1].book.id, "d")
    T.eq(plan[1].path, "/books/Graspium/D (2).epub", "another file there is never overwritten")
    T.eq(plan[2].book.id, "e")
    T.eq(plan[2].path, "/books/Graspium/E.epub")
end)

T.test("plan: the per-run cap and the free space (with a reserve) leave the rest for later", function()
    local books = {}
    for i = 1, 15 do books[i] = { id = "b" .. i, title = "T" .. i, fingerprint = "f" .. i, size = 2 * 1024 * 1024, filename = "T" .. i .. ".epub" } end
    local plan, _, counts = Library.plan(books, lib_ctx{})
    T.eq(#plan, Library.MAX_PER_RUN)
    T.eq(counts.capped, 5)
    plan, _, counts = Library.plan(books, lib_ctx{ free_bytes = Library.RESERVE_BYTES + 5 * 1024 * 1024 })
    T.eq(#plan, 2)
    T.eq(counts.no_space, 13)
    -- One book larger than the byte cap still goes, alone.
    plan = Library.plan({ { id = "big", title = "Big", fingerprint = "fx", size = Library.MAX_BYTES_PER_RUN + 1, filename = "Big.epub" },
        { id = "next", title = "N", fingerprint = "fy", size = 10, filename = "N.epub" } }, lib_ctx{})
    T.eq(#plan, 1)
    T.eq(plan[1].book.id, "big")
end)

T.test("decidePull: jump only when newer than what was seen, further, and not read here since", function()
    local remote = { xpointer = "/x", updated_at_ms = 2000000 }
    T.eq(Position.decidePull{ remote = nil }, "stay")
    T.eq(select(2, Position.decidePull{ remote = remote, state = { at_ms = 2000000 }, remote_page = 50, local_page = 10 }), "seen")
    T.eq(select(2, Position.decidePull{ remote = remote, state = {}, remote_page = nil, local_page = 10 }), "unresolved")
    T.eq(select(2, Position.decidePull{ remote = remote, state = {}, remote_page = 10, local_page = 10 }), "not_further")
    T.eq(select(2, Position.decidePull{ remote = remote, state = {}, remote_page = 50, local_page = 10, last_turn = 2001 }), "read_here_since")
    T.eq(Position.decidePull{ remote = remote, state = { at_ms = 1 }, remote_page = 50, local_page = 10, last_turn = 1999 }, "jump")
end)

T.test("shouldPush / periodicDue / remember", function()
    T.ok(Position.shouldPush({}, "/a"))
    T.ok(not Position.shouldPush({ pushed_xp = "/a" }, "/a"))
    T.ok(Position.shouldPush({ pushed_xp = "/a" }, "/a", true))
    T.ok(Position.periodicDue(20, 0))
    T.ok(not Position.periodicDue(3, 100))
    T.ok(Position.periodicDue(3, 300))
    T.ok(not Position.periodicDue(0, 900), "no push without a page turn")
    local st = Position.remember(nil, { updated_at_ms = 5, word = 7 }, "/a")
    T.eq(st.at_ms, 5); T.eq(st.word, 7); T.eq(st.pushed_xp, "/a")
    -- superseded: the newer Graspium save in the answer is not marked seen, so a pull can move there
    st = Position.remember(st, { status = "superseded", updated_at_ms = 9, word = 30 }, "/b")
    T.eq(st.at_ms, 5); T.eq(st.word, 7); T.eq(st.pushed_xp, "/b")
end)

local function wifi_env(over)
    local calls = { on = 0, off = 0, scheduled = {}, closed = 0 }
    local state = { online = over.online or false, wifi = over.wifi or false }
    local env = {
        calls = calls,
        NetworkMgr = {
            isOnline = function() return state.online end,
            isWifiOn = function() return state.wifi end,
            turnOnWifiAndWaitForConnection = function(_, cb)
                calls.on = calls.on + 1
                if over.connects then state.wifi, state.online = true, true; cb(); return nil end
                if over.fails then return false end
                state.wifi = true
                return { widget = true }
            end,
            disableWifi = function() calls.off = calls.off + 1; state.wifi, state.online = false, false end,
        },
        UIManager = {
            scheduleIn = function(_, sec, fn) table.insert(calls.scheduled, { sec = sec, fn = fn }) end,
            unschedule = function(_, fn) for i = #calls.scheduled, 1, -1 do if calls.scheduled[i].fn == fn then table.remove(calls.scheduled, i) end end end,
            close = function() calls.closed = calls.closed + 1 end,
        },
        Device = { hasSeamlessWifiToggle = function() return over.seamless ~= false end },
        backoff_until = over.backoff_until,
        set_backoff = function(t) calls.backoff = t end,
    }
    return env
end

T.test("Wi-Fi: online runs at once; connects, sends, turns off only what it turned on", function()
    Wifi._reset()
    local ran = 0
    local env = wifi_env{ online = true }
    T.eq(Wifi.run(env, function() ran = ran + 1 end), "online")
    env = wifi_env{ connects = true }
    T.eq(Wifi.run(env, function(deadline) ran = ran + 1; T.ok(deadline >= os.time()) end), "started")
    T.eq(ran, 2)
    T.eq(env.calls.on, 1)
    T.eq(env.calls.off, 1)
    T.eq(#env.calls.scheduled, 0, "deadline timer cleared")
end)

T.test("Wi-Fi: not on Android-like devices, not while backing off, one attempt at a time", function()
    Wifi._reset()
    T.eq(Wifi.run(wifi_env{ seamless = false }, function() error("must not run") end), "unsupported")
    T.eq(Wifi.run(wifi_env{ backoff_until = os.time() + 60 }, function() error("must not run") end), "backoff")
    local env = wifi_env{}
    T.eq(Wifi.run(env, function() error("must not run") end), "started")
    T.eq(Wifi.run(wifi_env{}, function() error("must not run") end), "busy")
    -- The deadline fires: the "Connecting…" message closes, Wi-Fi goes back off, back off set.
    env.calls.scheduled[1].fn()
    T.eq(env.calls.closed, 1)
    T.eq(env.calls.off, 1)
    T.ok(env.calls.backoff > os.time())
    T.eq(Wifi.run(wifi_env{ fails = true }, function() error("must not run") end), "failed")
end)

-- The wake loop -----------------------------------------------------------------------------------

local Retry = require("graspium_retry")

-- A fake UI loop: run() fires the earliest timer and moves the clock to it.
local function fake_loop()
    local f = { t = 1000, timers = {} }
    f.env = {
        now = function() return f.t end,
        UIManager = {
            scheduleIn = function(_, sec, fn) table.insert(f.timers, { at = f.t + sec, fn = fn }) end,
            unschedule = function(_, fn) for i = #f.timers, 1, -1 do if f.timers[i].fn == fn then table.remove(f.timers, i) end end end,
        },
    }
    function f.run()
        table.sort(f.timers, function(a, b) return a.at < b.at end)
        local t = table.remove(f.timers, 1)
        if not t then return false end
        f.t = t.at
        t.fn()
        return true
    end
    function f.runAll(max)
        local n = 0
        while n < (max or 1000) and f.run() do n = n + 1 end
        return n
    end
    return f
end

T.test("wake loop: looks every 2 s, attempts once the network works, stops at the first success", function()
    local f = fake_loop()
    local loop = Retry.new(f.env)
    local looks, attempts = 0, 0
    loop:start(function() looks = looks + 1; return looks >= 4 end, function(finish)
        attempts = attempts + 1
        finish(attempts >= 2) -- the first request fails (no route yet), the second gets through
    end)
    T.eq(#f.timers, 1, "one timer")
    T.eq(f.timers[1].at - f.t, 2)
    f.runAll()
    T.eq(loop:status(), "done")
    T.eq(attempts, 2)
    T.eq(looks, 5, "four looks until ready, one more for the second attempt")
    T.eq(f.t - 1000, 10, "success on the 5th look, 10 s after wake")
    T.eq(#f.timers, 0, "nothing left scheduled")
end)

T.test("wake loop: gives up after 60 s without a network, 30 looks, nothing attempted", function()
    local f = fake_loop()
    local loop = Retry.new(f.env)
    local looks = 0
    loop:start(function() looks = looks + 1; return false end, function() error("must not run") end)
    f.runAll()
    T.eq(loop:status(), "gave_up")
    T.eq(looks, 30)
    T.eq(f.t - 1000, 60)
    T.eq(#f.timers, 0)
end)

T.test("wake loop: a slow failing attempt counts by the clock, no attempt after 60 s", function()
    local f = fake_loop()
    local loop = Retry.new(f.env)
    local attempts = 0
    loop:start(function() return true end, function(finish)
        attempts = attempts + 1
        -- each request times out after 25 s
        f.env.UIManager:scheduleIn(25, function() finish(false) end)
    end)
    f.runAll()
    T.eq(loop:status(), "gave_up")
    T.eq(attempts, 3, "at 2 s, 29 s and 56 s; none after 60 s")
    T.ok(f.t - 1000 <= 81)
end)

T.test("wake loop: cancel (book closed, asleep again) stops it; a late finish is ignored", function()
    local f = fake_loop()
    local loop = Retry.new(f.env)
    loop:start(function() return false end, function() error("must not run") end)
    f.run(); f.run()
    loop:cancel()
    T.eq(loop:status(), "cancelled")
    T.eq(#f.timers, 0, "timer removed")
    -- cancelled while a request runs: its answer arrives later and changes nothing
    local late
    loop:start(function() return true end, function(finish) late = finish end)
    f.run()
    T.eq(loop:status(), "attempting")
    loop:cancel()
    late(false)
    T.eq(loop:status(), "cancelled")
    T.eq(#f.timers, 0, "no new timer from the late answer")
end)

T.test("wake loop: never two loops; a second start replaces the first; poke looks sooner", function()
    local f = fake_loop()
    local loop = Retry.new(f.env)
    local first, second = 0, 0
    loop:start(function() first = first + 1; return false end, function() end)
    loop:start(function() second = second + 1; return false end, function() end)
    T.eq(#f.timers, 1, "one timer after two starts")
    f.run()
    T.eq(first, 0); T.eq(second, 1)
    -- Network event: look in 1 s instead of 2, still one timer.
    T.eq(loop:poke(1), true)
    T.eq(#f.timers, 1)
    T.eq(f.timers[1].at - f.t, 1)
    -- While an attempt runs, poke starts nothing.
    local pending
    loop:start(function() return true end, function(finish) pending = finish end)
    f.run()
    T.eq(loop:poke(1), true)
    T.eq(#f.timers, 0, "no look while attempting")
    pending(true)
    T.eq(loop:status(), "done")
    T.eq(loop:poke(1), false, "done: the caller handles the event itself")
    T.eq(#f.timers, 0)
end)

T.test("wake loop: an error in the attempt counts as a failed try, the loop goes on", function()
    local f = fake_loop()
    local loop = Retry.new(f.env)
    local n = 0
    loop:start(function() return true end, function(finish)
        n = n + 1
        if n == 1 then error("boom") end
        finish(true)
    end)
    f.runAll()
    T.eq(n, 2)
    T.eq(loop:status(), "done")
end)

T.test("highlight signature: changes on add, delete and an in-place note edit; ignores bookmarks", function()
    local list = {
        { drawer = "lighten", pos0 = "/a", pos1 = "/b", datetime = "2026-11-01 10:00:00" },
        { pos0 = 3, datetime = "2026-11-02 10:00:00" }, -- a page bookmark
    }
    local s1 = Ann.signature(list)
    T.eq(s1:match("^(%d+)|"), "1", "the bookmark is not counted")
    T.eq(Ann.signature(list), s1, "stable")
    list[1].datetime_updated = "2026-10-03 09:00:00" -- KOReader's note edit without an event (an older clock, too)
    T.ok(Ann.signature(list) ~= s1)
    local s2 = Ann.signature(list)
    table.insert(list, { drawer = "lighten", pos0 = "/c", pos1 = "/d", datetime = "2026-11-03 08:00:00" })
    T.ok(Ann.signature(list) ~= s2, "added")
    local s3 = Ann.signature(list)
    table.remove(list, 1)
    T.ok(Ann.signature(list) ~= s3, "deleted")
    T.eq(Ann.signature({}), "0|0")
end)

-- Security guards ---------------------------------------------------------------------------------

T.test("normalizeBaseUrl: user info never makes a host local (http -> https)", function()
    T.eq(Api.normalizeBaseUrl("http://10.0.0.1:80@evil.example/"), "https://10.0.0.1:80@evil.example")
    T.eq(Api.normalizeBaseUrl("http://localhost@evil.example"), "https://localhost@evil.example")
    T.eq(Api.normalizeBaseUrl("http://192.168.1.20:3000/x"), "http://192.168.1.20:3000/x")
end)

T.test("a reply nested deeper than MAX_JSON_DEPTH is refused before decoding", function()
    T.eq(Api.jsonDepth('{"a":[1,{"b":"[[[[{{{"}],"c":"\\"[["}'), 3)
    T.eq(Api.jsonDepth('"just a string with [ and {"'), 0)
    local deep = string.rep("[", 200) .. string.rep("]", 200)
    T.ok(Api.jsonDepth(deep, 64) > 64, "stops early past the limit")
    local data, err = Api.parseResponse(200, { ["content-type"] = "application/json" }, deep)
    T.eq(data, nil)
    T.eq(err.code, "bad_response")
    local ok = Api.parseResponse(200, { ["content-type"] = "application/json" }, '{"books":[{"id":"x"}]}')
    T.eq(ok.books[1].id, "x")
    local sse = Api.parseResponse(200, { ["content-type"] = "text/event-stream" },
        "data: " .. string.rep("[", 100) .. "\n" .. 'data: {"delta":"hi"}\n')
    T.eq(sse.answer, "hi", "a too-deep event is skipped like any unreadable one")
end)

T.test("uniquePath never returns a taken path; plan treats names case-insensitively (FAT)", function()
    T.eq(Library.uniquePath("/d", "A.epub", function() return true end), nil)
    T.eq(Library.uniquePath("/d", "A.epub", function(p) return p == "/d/A.epub" end), "/d/A (2).epub")
    local plan, _, counts = Library.plan({
        { id = "1", title = "Same", size = 10 },
        { id = "2", title = "SAME", size = 10 },
    }, lib_ctx{})
    T.eq(#plan, 2)
    T.ok(plan[1].path:lower() ~= plan[2].path:lower(), "two names that FAT sees as one get different paths")
    local all_taken = lib_ctx{}
    all_taken.exists = function() return 1 end
    plan, _, counts = Library.plan({ { id = "3", title = "Taken", size = 10 } }, all_taken)
    T.eq(#plan, 0)
    T.eq(counts.no_name, 1)
end)

T.test("downloadCap: bounded by the listed size, MAX_FILE_BYTES and the free-space reserve", function()
    local MB = 1024 * 1024
    T.eq(Library.downloadCap({ size = 2 * MB }), 10 * MB)
    T.eq(Library.downloadCap({ size = 40 * MB }), 80 * MB)
    T.eq(Library.downloadCap({}), Library.MAX_FILE_BYTES)
    T.eq(Library.downloadCap({ size = 150 * MB }), Library.MAX_FILE_BYTES)
    T.eq(Library.downloadCap({ size = 2 * MB }, 55 * MB), 5 * MB)
    T.eq(Library.downloadCap({ size = 2 * MB }, 10 * MB), 0)
end)

-- graspium_http needs LuaSocket; a fake socket.http records the request and feeds the sink.
do
    local fake = { chunks = {}, last = nil }
    package.loaded["socket.http"] = {
        request = function(reqt)
            fake.last = reqt
            for _, c in ipairs(fake.chunks) do
                local ok, err = reqt.sink(c)
                if not ok then return nil, err end
            end
            reqt.sink(nil)
            return 1, 200, { ["content-type"] = "application/json" }, "HTTP/1.1 200 OK"
        end,
    }
    package.loaded["ltn12"] = { source = { string = function() return function() return nil end end } }
    package.loaded["socket"] = { skip = function(n, ...) return select(n + 1, ...) end }
    package.loaded["socketutil"] = {
        set_timeout = function() end, reset_timeout = function() end,
        table_sink = function(t) return function(c) if c then t[#t + 1] = c end return 1 end end,
        file_sink = function(fh) return function(c) if c then fh:write(c) end return 1 end end,
    }
    package.loaded["graspium_http"] = nil
    local Http = require("graspium_http")

    T.test("TLS: certificate names match the host exactly or by one wildcard label", function()
        T.ok(Http.hostMatches("graspium.com", "graspium.com"))
        T.ok(Http.hostMatches("GRASPIUM.com", "graspium.COM"))
        T.ok(Http.hostMatches("*.example.org", "api.example.org"))
        T.ok(not Http.hostMatches("*.example.org", "example.org"), "wildcard needs a label")
        T.ok(not Http.hostMatches("*.example.org", "a.b.example.org"), "one label only")
        T.ok(not Http.hostMatches("*.com", "evil.com"), "no wildcard over a top-level domain")
        T.ok(not Http.hostMatches("graspium.com.evil.com", "graspium.com"))
        T.ok(Http.sanMatchesHost({ dNSName = { "x.example", "graspium.com" } }, "graspium.com"))
        T.ok(not Http.sanMatchesHost({ dNSName = { "evil.example" } }, "graspium.com"))
        T.ok(Http.sanMatchesHost({ iPAddress = { "192.168.1.20" } }, "192.168.1.20"))
        T.ok(not Http.sanMatchesHost(nil, "graspium.com"), "no SAN: refused (no CN fallback)")
    end)

    T.test("TLS: https gets the verifying connection, and no CA bundle means no request", function()
        local bundle = os.tmpname()
        local f = io.open(bundle, "w"); f:write("x"); f:close()
        Http.CA_FILE = bundle
        fake.chunks = { "{}" }
        local code = Http.transport{ method = "GET", url = "https://graspium.com/api/x", headers = {} }
        T.eq(code, 200)
        T.eq(type(fake.last.create), "function", "https uses the plugin's verifying create")
        T.eq(fake.last.redirect, false)
        Http.transport{ method = "GET", url = "http://127.0.0.1:8787/api/x", headers = {} }
        T.eq(fake.last.create, nil, "plain http (local dev server) keeps LuaSocket's own")
        os.remove(bundle)
        fake.last = nil
        local c2, _, _, err = Http.transport{ method = "GET", url = "https://graspium.com/api/x", headers = {} }
        T.eq(c2, nil)
        T.contains(err, "certificate bundle missing")
        T.eq(fake.last, nil, "nothing was sent")
        local c3, _, _, err3 = Http.transport{ method = "GET", url = "http://10.0.0.1:80@evil.example/x", headers = {} }
        T.eq(c3, nil)
        T.contains(err3, "unsupported URL")
        local c4 = Http.transport{ method = "GET", url = "file:///etc/passwd", headers = {} }
        T.eq(c4, nil)
    end)

    T.test("replies and downloads are capped: a server cannot fill memory or the disk", function()
        fake.chunks = { string.rep("a", 1000), string.rep("b", 1000) }
        local saved = Http.MAX_BODY_BYTES
        Http.MAX_BODY_BYTES = 1500
        local code, _, _, err = Http.transport{ method = "GET", url = "http://127.0.0.1:1/x", headers = {} }
        Http.MAX_BODY_BYTES = saved
        T.eq(code, nil)
        T.contains(err, "reply too large")
        local dest = os.tmpname()
        os.remove(dest)
        code, _, _, err = Http.transport{ method = "GET", url = "http://127.0.0.1:1/f", headers = {},
            sink_path = dest, max_bytes = 1500 }
        T.eq(code, nil)
        T.contains(err, "reply too large")
        T.eq(io.open(dest, "rb"), nil, "no file left behind")
        T.eq(io.open(dest .. ".part", "rb"), nil, "no .part left behind")
        fake.chunks = { string.rep("a", 1000) }
        code = Http.transport{ method = "GET", url = "http://127.0.0.1:1/f", headers = {}, sink_path = dest, max_bytes = 1500 }
        T.eq(code, 200)
        local fh = io.open(dest, "rb"); T.eq(#fh:read("*a"), 1000); fh:close()
        os.remove(dest)
    end)
end

-- graspium_pairing: QR pairing and the claim file (0.4.0) -----------------------------------------
local Pairing = require("graspium_pairing")

T.test("pairing: checkStart accepts the server's answer and refuses a broken one", function()
    local ok = Pairing.checkStart{ device_code = "grd_" .. string.rep("a", 43), user_code = "ABCD-EFGH",
        verification_uri = "https://graspium.com/koreader/connect",
        verification_uri_complete = "https://graspium.com/koreader/connect?user_code=ABCD-EFGH", interval = 99, expires_in = 600 }
    T.eq(ok.interval, 30, "interval clamped")
    T.eq(ok.expires_in, 600)
    T.eq(Pairing.displayUri(ok.verification_uri), "graspium.com/koreader/connect")
    T.eq(Pairing.checkStart{ device_code = "x", user_code = "ABCD-EFGH", verification_uri_complete = "https://a" }, nil)
    T.eq(Pairing.checkStart{ device_code = "grd_" .. string.rep("a", 43), user_code = "ABCD-EFGH", verification_uri_complete = "javascript:x" }, nil)
end)

T.test("pairing: pollStep waits, slows down, stops on refusal, expiry and the deadline", function()
    local flow = { interval = 5, deadline = 1000 }
    T.eq(select(1, Pairing.pollStep(flow, { token = "t" }, nil, 0)), "token")
    local a, w = Pairing.pollStep(flow, nil, { code = "authorization_pending" }, 0)
    T.eq(a, "wait"); T.eq(w, 5)
    a, w = Pairing.pollStep(flow, nil, { code = "slow_down", interval = 7 }, 0)
    T.eq(a, "wait"); T.eq(w, 10, "at least +5 s"); T.eq(flow.interval, 10)
    a, w = Pairing.pollStep(flow, nil, { code = "network" }, 0)
    T.eq(a, "wait"); T.eq(w, 10, "network trouble keeps polling")
    T.eq(select(2, Pairing.pollStep(flow, nil, { code = "access_denied" }, 0)).code, "access_denied")
    T.eq(select(2, Pairing.pollStep(flow, nil, { code = "expired_token" }, 0)).code, "expired_token")
    T.eq(select(2, Pairing.pollStep(flow, nil, { code = "authorization_pending" }, 1000)).code, "expired_token")
    for _ = 1, 10 do Pairing.pollStep(flow, nil, { code = "slow_down" }, 0) end
    T.eq(flow.interval, 30, "never slower than 30 s")
end)

T.test("pairing: readClaim reads the file as data and refuses anything else", function()
    local path = tmpdir .. "/claim-unit.json"
    local function put(text) local f = io.open(path, "w"); f:write(text); f:close() end
    local claim = "grc_" .. string.rep("B", 43)
    put(json.encode{ version = 1, server = "https://graspium.com", claim = claim, expires_at = "x" })
    local c = Pairing.readClaim(path, json.decode)
    T.eq(c.claim, claim); T.eq(c.server, "https://graspium.com")
    put(json.encode{ version = 2, server = "https://graspium.com", claim = claim })
    T.eq(select(2, Pairing.readClaim(path, json.decode)), "malformed")
    put(json.encode{ version = 1, server = "https://graspium.com/x?y", claim = claim })
    T.eq(select(2, Pairing.readClaim(path, json.decode)), "malformed", "server is an origin, nothing else")
    put("return {}")
    T.eq(select(2, Pairing.readClaim(path, json.decode)), "malformed")
    os.remove(path)
    T.eq(select(2, Pairing.readClaim(path, json.decode)), "missing")
    T.eq(Pairing.claimOutcome({ token = "t" }), "paired")
    T.eq(Pairing.claimOutcome(nil, { code = "invalid_claim" }), "drop")
    T.eq(Pairing.claimOutcome(nil, { code = "network" }), "retry")
    T.eq(Pairing.claimOutcome(nil, { code = "server_error" }), "retry")
end)

T.test("api: the QR and claim requests carry no token, and errors keep the server's interval", function()
    local c = Api.new{ base_url = "https://graspium.com", token = "grk_x", transport = function() end, plugin_version = "0.4.0" }
    for _, req in ipairs{ c:deviceCodeRequest("Kobo", "Kobo_spaBW", "de"), c:deviceTokenRequest("grd_x"), c:claimRequest("grc_x", "Kobo", "m") } do
        T.eq(req.headers["X-Graspium-Token"], nil)
        T.eq(req.method, "POST")
    end
    T.eq(c:deviceCodeRequest("K", "M", "de").url, "https://graspium.com/api/koreader/plugin/v1/device/code")
    local _, err = Api.parseResponse(400, { ["content-type"] = "application/json" }, '{"error":"slow_down","message":"m","interval":10}')
    T.eq(err.code, "slow_down"); T.eq(err.interval, 10)
end)

print("The answer panel's HTML (graspium_rich, 0.5.0)")

local Rich = require("graspium_rich")

T.test("rich: the ask request carries format only when set; a 0.4.0-shaped body has no format key", function()
    local c = client("tok")
    local q = { fingerprint = "f", position = { percent = 0.5 }, mode = "recap", language = "de" }
    T.eq(json.decode(c:askRequest(q).body).format, nil)
    q.format = "rich"
    T.eq(json.decode(c:askRequest(q).body).format, "rich")
end)

T.test("rich: only <p>, <b>, <i>, <br> pass; tags with attributes, other tags and stray < > do not", function()
    T.ok(Rich.isSafeHtml("<p><b>a</b> <i>b</i><br>c<br/>d<br /></p>"))
    T.ok(Rich.isSafeHtml("<p>x &lt;script&gt; &amp; &quot;</p>"))
    T.ok(not Rich.isSafeHtml('<p class="x">a</p>'))
    T.ok(not Rich.isSafeHtml("<p><a>a</a></p>"))
    T.ok(not Rich.isSafeHtml("<p><img src=x></p>"))
    T.ok(not Rich.isSafeHtml("<p>1 < 2</p>"))
    T.ok(not Rich.isSafeHtml(""))
    T.ok(not Rich.isSafeHtml(nil))
end)

T.test("rich: the server's HTML is used when safe, else the plain answer, escaped, in paragraphs", function()
    local html, used = Rich.answerHtml({ answer = "A b", answer_html = "<p><b>A</b> b</p>" })
    T.eq(html, "<p><b>A</b> b</p>"); T.eq(used, true)
    html, used = Rich.answerHtml({ answer = "One <x> & \"two\"\nline\n\nThree", answer_html = "<p><script>x</script></p>" })
    T.eq(html, "<p>One &lt;x&gt; &amp; &quot;two&quot;<br>line</p><p>Three</p>"); T.eq(used, false)
    html = Rich.answerHtml({ answer = "Old server, plain" })
    T.eq(html, "<p>Old server, plain</p>")
end)

T.test("rich: the body is the answer; what was asked is the title", function()
    T.eq(Rich.body({ mode = "ask", question = "Why <salt>?" }, { answer = "x", answer_html = "<p>x</p>", position_page_label = "Seite 3 von 9" }), "<p>x</p>")
    T.eq(Rich.body({ mode = "recap" }, { answer = "y" }), "<p>y</p>")
    T.eq(Rich.panelTitle({ mode = "ask", question = "Why salt?" }, "F"), "Why salt?")
    T.eq(Rich.panelTitle({ mode = "explain", selection = { text = "a ledger\n of salt" } }, "F"), "“a ledger of salt”")
    T.eq(Rich.panelTitle({ mode = "recap" }, "The story so far"), "The story so far")
    local long = Rich.panelTitle({ mode = "explain", selection = { text = string.rep("ä", 100) } }, "F")
    T.ok(#long <= 80 + 9 and long:sub(-6) == "…”", "cut at a character boundary with an ellipsis")
    T.eq(Rich.truncate("short", 10), "short")
    T.contains(Rich.css(true), "text-align: justify")
    T.ok(not Rich.css(false):find("justify", 1, true))
end)

T.test("rich: the waiting line steps a dot across three places, without seconds", function()
    T.eq(Rich.waitLine(0), "•  ·  ·")
    T.eq(Rich.waitLine(1), "·  •  ·")
    T.eq(Rich.waitLine(5), "·  ·  •")
    T.eq(Rich.waitLine(nil), "•  ·  ·")
end)

T.test("rich: the panel goes where it does not cover the selection", function()
    T.eq(Rich.placement(nil, 1448), "bottom")
    T.eq(Rich.placement({ top = 100, bottom = 160 }, 1448), "bottom")
    T.eq(Rich.placement({ top = 900, bottom = 960 }, 1448), "top")
    T.eq(Rich.placement({ top = 900, bottom = 960 }, nil), "bottom")
    -- Across the middle, no side avoids it: the side covering less of it (36 px against 74).
    T.eq(Rich.placement({ top = 650, bottom = 760 }, 1448), "bottom")
    T.eq(Rich.placement({ top = 730, bottom = 790 }, 1448), "top")
    -- Straddles both: the side covering less of it.
    T.eq(Rich.placement({ top = 600, bottom = 1000 }, 1448), "top")
    T.eq(Rich.placement({ top = 500, bottom = 800 }, 1448), "bottom")
    -- A taller panel (the recap's 70 %) with a selection it cannot avoid at the bottom.
    T.eq(Rich.placement({ top = 1100, bottom = 1200 }, 1448, 1013), "top")
    T.eq(Rich.boxSpan({ { x = 0, y = 900, w = 10, h = 30 }, { x = 0, y = 930, w = 10, h = 30 } }).bottom, 960)
    T.eq(Rich.boxSpan({}), nil)
end)

print("The wait animation (graspium_waitanim, 0.6.0)")

local Wait = require("graspium_waitanim")
-- A PNG's first 24 bytes: signature, IHDR length, "IHDR", width, height (big-endian).
local function png_head(w, h)
    local function be32(n) return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256) end
    return Wait.PNG_SIGNATURE .. be32(13) .. "IHDR" .. be32(w) .. be32(h)
end
local PNG = png_head(144, 144)

-- Standard base64 for the tests (the module only decodes).
local function b64(s)
    local A = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    return ((s:gsub(".", function(c)
        local r, byte = "", c:byte()
        for i = 8, 1, -1 do r = r .. (byte % 2 ^ i - byte % 2 ^ (i - 1) > 0 and "1" or "0") end
        return r
    end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
        if #x < 6 then return "" end
        local c = 0
        for i = 1, 6 do c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0) end
        return A:sub(c + 1, c + 1)
    end) .. ({ "", "==", "=" })[#s % 3 + 1])
end

T.test("waitanim: ping-pong frame order and the frame per tick", function()
    T.eq(table.concat(Wait.frameOrder(4), ","), "1,2,3,4,3,2")
    T.eq(table.concat(Wait.frameOrder(3), ","), "1,2,3,2")
    T.eq(table.concat(Wait.frameOrder(2), ","), "1,2")
    T.eq(#Wait.frameOrder(0), 0)
    local seen = {}
    for step = 0, 11 do seen[#seen + 1] = Wait.frameAt(step, 4) end
    T.eq(table.concat(seen, ","), "1,2,3,4,3,2,1,2,3,4,3,2")
    T.eq(Wait.frameAt(-3, 4), 1)
    T.eq(Wait.frameAt(nil, 2), 1)
    T.eq(Wait.frameAt(5, 0), nil)
    T.ok(Wait.FRAME_SECONDS > 0 and Wait.FRAME_SECONDS < 2, "one tunable frame time")
end)

T.test("waitanim: the cache key keeps only [A-Za-z0-9_-]", function()
    T.eq(Wait.sanitizeKey("0123456789abcdef0123456789ABCDEF"), "0123456789abcdef0123456789ABCDEF")
    T.eq(Wait.sanitizeKey("../../etc/passwd"), "etcpasswd")
    T.eq(Wait.sanitizeKey("a/b c_d-e"), "abc_d-e")
    T.eq(Wait.sanitizeKey("../"), nil)
    T.eq(Wait.sanitizeKey(nil), nil)
    T.eq(#Wait.sanitizeKey(string.rep("x", 200)), Wait.MAX_KEY)
end)

T.test("waitanim: base64 decodes what a standard encoder wrote, and refuses junk", function()
    for _, s in ipairs({ "", "a", "ab", "abc", "abcd", PNG .. "\0\255\128 tail" }) do
        T.eq(Wait.base64decode(b64(s)), s, "round trip of " .. #s .. " bytes")
    end
    T.eq(Wait.base64decode("TWFu"), "Man")
    T.eq(Wait.base64decode("TWE="), "Ma")
    T.eq(Wait.base64decode("TW E=\n"), "Ma", "whitespace ignored")
    T.eq(Wait.base64decode("TW$="), nil)
    T.eq(Wait.base64decode("T==="), nil)
    T.eq(Wait.base64decode("T"), nil)
    T.eq(Wait.base64decode(nil), nil)
end)

T.test("waitanim: a reply passes with a version and 2..8 PNG frames under 64 KB", function()
    local png = b64(PNG .. "frame")
    local frames, why = Wait.validate({ ready = true, version = "v1", frames = { png, png, png, png } })
    T.ok(frames, why)
    T.eq(#frames, 4)
    T.eq(frames[1], PNG .. "frame")
    T.eq(select(2, Wait.validate({ ready = false, status = "queued" })), "not ready")
    T.eq(select(2, Wait.validate({ ready = true, frames = { png, png } })), "no version")
    T.eq(select(2, Wait.validate({ ready = true, version = "v", frames = { png } })), "frame count")
    T.eq(select(2, Wait.validate({ ready = true, version = "v", frames = { png, png, png, png, png, png, png, png, png } })), "frame count")
    T.eq(select(2, Wait.validate({ ready = true, version = "v", frames = { png, b64("GIF89a") } })), "frame 2 not a PNG")
    T.eq(select(2, Wait.validate({ ready = true, version = "v", frames = { png, "%%%" } })), "frame 2 not base64")
    local big = b64(PNG .. string.rep("x", Wait.MAX_FRAME_BYTES))
    T.eq(select(2, Wait.validate({ ready = true, version = "v", frames = { png, big } })), "frame 2 too large")
    T.eq(select(2, Wait.validate({ ready = true, version = "v", frames = { png, 7 } })), "frame 2 too large")
    -- A small file that declares a huge canvas is refused before anything decodes it.
    T.eq(select(2, Wait.validate({ ready = true, version = "v", frames = { png, b64(png_head(20000, 20000)) } })), "frame 2 dimensions")
    T.eq(select(2, Wait.validate({ ready = true, version = "v", frames = { png, b64(png_head(0, 144)) } })), "frame 2 dimensions")
    T.eq(select(2, Wait.validate({ ready = true, version = "v", frames = { png, b64(Wait.PNG_SIGNATURE .. "short") } })), "frame 2 dimensions")
    T.ok(Wait.validate({ ready = true, version = "v", frames = { png, b64(png_head(Wait.MAX_FRAME_EDGE, 1)) } }))
end)

T.test("waitanim: when to ask the server again", function()
    local now = 1000000
    T.ok(Wait.needsCheck(nil, now), "never asked")
    T.ok(not Wait.needsCheck({ checked_at = now - 60, status = "ready" }, now), "cached, checked a minute ago")
    T.ok(Wait.needsCheck({ checked_at = now - Wait.RECHECK_SECONDS, status = "ready" }, now), "a day later")
    T.ok(Wait.needsCheck({ checked_at = now - 5, status = "queued" }, now), "queued: on the next question")
    T.ok(Wait.needsCheck({ checked_at = now - 5, status = "generating" }, now))
    T.ok(not Wait.needsCheck({ checked_at = now - 5, status = "capped" }, now))
    T.ok(not Wait.needsCheck({ checked_at = now - 5, status = "none" }, now))
end)

T.test("waitanim: the disk cache stores, reads back, and stays inside its folder", function()
    local tmp = (os.getenv("GRASPIUM_TEST_TMP") or "/tmp") .. "/waitanim-" .. os.time() .. "-" .. math.random(1000, 9999)
    local cache = Wait.new{ root = tmp .. "/wait/", json = json, makePath = function(d) os.execute("mkdir -p '" .. d .. "'") end }
    local key = "0123456789abcdef0123456789abcdef"
    T.eq(cache:frames(key), nil)
    T.eq(cache:readMeta(key), nil)
    T.ok(cache:store(key, "v1", { PNG .. "1", PNG .. "2", PNG .. "3", PNG .. "4" }, 500))
    local paths = cache:frames(key)
    T.eq(#paths, 4)
    T.eq(paths[3], tmp .. "/wait/" .. key .. "/frame-3.png")
    local meta = cache:readMeta(key)
    T.eq(meta.version, "v1")
    T.eq(meta.checked_at, 500)
    T.eq(meta.frames, 4)
    T.ok(not io.open(paths[1] .. ".part", "rb"), "no partial file left")
    -- A shorter loop replaces it; the extra frames go.
    T.ok(cache:store(key, "v2", { PNG .. "a", PNG .. "b" }, 600))
    T.eq(#cache:frames(key), 2)
    T.ok(not io.open(tmp .. "/wait/" .. key .. "/frame-3.png", "rb"), "frame 3 removed")
    -- A look without frames: the time and status are kept, the frames too unless dropped.
    T.ok(cache:touch(key, "capped", 700))
    T.eq(cache:readMeta(key).status, "capped")
    T.eq(#cache:frames(key), 2)
    T.ok(cache:touch(key, "none", 800, true))
    T.eq(cache:frames(key), nil)
    -- A frame file that is not a PNG any more: no animation, not a broken one.
    T.ok(cache:store(key, "v3", { PNG .. "1", PNG .. "2" }, 900))
    local f = io.open(tmp .. "/wait/" .. key .. "/frame-2.png", "wb"); f:write("junk"); f:close()
    T.eq(cache:frames(key), nil)
    -- A hostile key ends up as a plain folder name under the root.
    T.eq(cache:dir("../../x"), tmp .. "/wait/x")
    T.eq(cache:dir("/"), nil)
    T.ok(not cache:store("/", "v", { PNG, PNG }), "nothing written without a usable key")
    T.ok(not cache:store(key, "v", { PNG }), "one frame is not a loop")
end)

T.done("unit tests")
