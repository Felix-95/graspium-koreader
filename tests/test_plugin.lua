--[[
graspium.koplugin: drives main.lua end to end against the mock server, with KOReader stubbed.
Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later

  luajit tests/test_plugin.lua <mock base url> <epub path>

Pairing, the highlight-dialog flow (explain -> book unknown -> send book -> wait -> answer ->
save as note), asking without a selection, the story so far, highlight sync both ways
(including a Graspium highlight found by text search and one that cannot be found), deletion,
the push on close, server error sentences, a revoked token, German strings, disconnect.
Network calls go through the real graspium_api + the curl transport; background jobs run inline
(there is no coroutine/fork outside KOReader).
]]

local here = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."
local T = dofile(here .. "/lib/testlib.lua")
T.setup_paths(here)

local base, epub = arg[1], arg[2]
assert(base and epub, "usage: luajit tests/test_plugin.lua <mock base url> <epub>")
local tmpdir = os.getenv("GRASPIUM_TEST_TMP") or (here .. "/.tmp")

local S = require("ko_stubs")
S.install{ tmpdir = tmpdir }
local json = require("graspium_json")
local curl = require("curl_transport")
local pmd5 = require("partial_md5")

local Graspium = dofile(here .. "/../graspium.koplugin/main.lua")
local fingerprint = pmd5.of(epub, tmpdir)

local function mock(method, path, body)
    local req = { method = method, url = base .. path, headers = { ["Content-Type"] = "application/json" } }
    if body then req.body = json.encode(body) end
    local status, _, resp = curl.transport(req)
    return status, resp and resp ~= "" and json.decode(resp) or nil
end

local found_xp = { start = "/body/DocFragment[2]/body/p[9]/text().0", ["end"] = "/body/DocFragment[2]/body/p[9]/text().25" }
local web_xp = { start = "/body/DocFragment[2]/body/p[20]/text().0", ["end"] = "/body/DocFragment[2]/body/p[20]/text().15" }
local book_text = { ["find me in the book"] = found_xp, ["made on the web"] = web_xp }
local ui = S.reader{ file = epub, fingerprint = fingerprint, book_text = book_text }
local view = { highlight = { saved_drawer = "lighten", saved_color = "yellow" } }
local plugin = Graspium:new{ ui = ui, view = view, dialog = ui, document = ui.document }
ui._plugin = plugin
plugin:set("base_url", base)

print("Plugin flows against " .. base)

T.test("registers the menu and the highlight dialog button", function()
    T.eq(ui._menu_plugin, plugin)
    T.ok(ui.highlight.buttons["12_graspium"], "button 12_graspium")
    local menu = {}
    plugin:addToMainMenu(menu)
    T.eq(menu.graspium.sorting_hint, "tools")
    local items = menu.graspium.sub_item_table_func()
    T.eq(items[1].text_func(), "Connect to Graspium…")
end)

T.test("Ask Graspium before pairing says how to connect", function()
    S.reset()
    local closed = false
    local this = { selected_text = { text = "x", pos0 = "/body/a", pos1 = "/body/b" },
        highlightFromHoldPos = function() end, onClose = function() closed = true end }
    ui.highlight.buttons["12_graspium"](this).callback()
    T.ok(closed)
    T.contains(S.last("InfoMessage").text, "Connect this reader to Graspium first")
end)

T.test("pairing with a wrong code shows the server's sentence", function()
    S.reset()
    plugin:pair("WRONG123")
    T.eq(plugin:get("token"), nil)
    T.contains(S.last("InfoMessage").text, "That code is not valid")
end)

local lib_epub = tmpdir .. "/library-one.epub"
os.execute("bash '" .. here .. "/fixtures/make-epub.sh' '" .. lib_epub .. "' 'Library Book One' >/dev/null")

local home_book
local function file_md5(path)
    local p = io.popen("md5 -q '" .. path .. "' 2>/dev/null || md5sum '" .. path .. "' | cut -d' ' -f1")
    local out = p:read("*a"):gsub("%s+", "")
    p:close()
    return out
end

local function home_book_impl(name)
    local path = S.home .. "/Graspium/" .. name
    local f = io.open(path, "rb")
    if not f then return nil end
    f:close()
    return path
end

home_book = home_book_impl

T.test("before pairing: the Graspium library holds two books, one of them already on the reader", function()
    -- The book on the reader is in KOReader's history; its metadata keeps the partial MD5.
    S.history = { { file = epub } }
    S.sidecars[epub] = { partial_md5_checksum = fingerprint }
    local _, r = mock("POST", "/__mock/library", { books = {
        { id = "lib-1", title = "Library Book One", author = "Lib Author", path = lib_epub },
        { id = "lib-2", title = "Plugin Test Book", author = "Test Author", path = epub },
    } })
    T.eq(#r.books, 2)
end)

T.test("pairing stores the token and shows the account", function()
    S.reset()
    local items = (function() local m = {}; plugin:addToMainMenu(m); return m.graspium.sub_item_table_func() end)()
    items[1].callback(nil) -- the connect screen: QR code and short code, nothing to choose first
    S.button(S.last("ButtonDialog"), "Type a code from Graspium instead").callback()
    local dialog = S.last("InputDialog")
    T.contains(dialog.description, "graspium.com > Settings > KOReader")
    dialog._typed = "k7m2-q9xa"
    S.button(dialog, "Connect").callback()
    T.ok(plugin:get("token"), "token stored")
    T.contains(S.last("InfoMessage").text, "Connected to Graspium as f***@example.com")
    T.eq(items[1].text_func(), "Connected as f***@example.com", "same menu entry now shows the account")
    local _, state = mock("GET", "/__mock/state")
    T.eq(state.tokens[1].device_model, "Kobo_spaBW")
    T.eq(state.tokens[1].plugin_version, "0.7.0")
    -- One code is all: the library downloaded right after pairing, nothing switched on.
    local got = home_book("Library Book One - Lib Author.epub")
    T.ok(got, "the Graspium book was downloaded into <home>/Graspium")
    T.eq(file_md5(got), file_md5(lib_epub), "byte-identical to what Graspium stores")
    T.eq(pmd5.of(got, tmpdir), pmd5.of(lib_epub, tmpdir), "so its KOReader fingerprint matches")
    T.eq(home_book("Plugin Test Book - Test Author.epub"), nil, "the book already on the reader is not downloaded again")
    T.contains(S.notifications[#S.notifications], "1 new book(s) from Graspium")
    T.ok(not io.open(S.home .. "/Graspium/Library Book One - Lib Author.epub.part", "rb"), "no partial file left")
end)

T.test("account entry shows plan and questions left", function()
    S.reset()
    plugin:showAccount()
    T.contains(S.last("InfoMessage").text, "Plan: free")
    T.contains(S.last("InfoMessage").text, "Questions left today: 5")
end)

local selection_this
T.test("select text > Ask Graspium > Explain: unknown book is sent, then answered", function()
    S.reset()
    curl.stats.max_chunk, curl.stats.chunks = 0, 0
    local closed = false
    selection_this = {
        selected_text = { text = "  a ledger   of salt ", pos0 = "/body/DocFragment[2]/body/p[3]/text().80",
            pos1 = "/body/DocFragment[2]/body/p[3]/text().96" },
        highlightFromHoldPos = function() end,
        onClose = function() closed = true end,
    }
    local button = ui.highlight.buttons["12_graspium"](selection_this)
    T.eq(button.text, "Ask Graspium")
    button.callback()
    T.ok(closed, "highlight dialog closed")
    local actions = S.last("ButtonDialog")
    T.contains(actions.title, "a ledger of salt")
    S.button(actions, "Explain this").callback()
    local confirm = S.last("ConfirmBox")
    T.ok(confirm, "offers to send the book")
    T.contains(confirm.text, "Plugin Test Book")
    T.contains(confirm.text, "KB")
    confirm.ok_callback()
    local viewer = S.last("AnswerPanel")
    T.ok(viewer, "answer shown")
    T.eq(viewer.title, "“a ledger of salt”", "the passage is the panel's title")
    T.contains(viewer.text, 'Here "a ledger of salt" means')
    T.contains(viewer.text, "(page 30 of 120)")
    T.ok(curl.stats.chunks >= 3 and curl.stats.max_chunk <= 65536, "streamed in chunks")
    -- Progress messages were shown while sending.
    local saw_progress = false
    for _, w in ipairs(S.shown) do
        if w.kind == "InfoMessage" and w.text:find("Sending the book to Graspium", 1, true) then saw_progress = true end
    end
    T.ok(saw_progress, "upload progress message")
    local _, state = mock("GET", "/__mock/state")
    T.eq(#state.uploads, 1)
    T.eq(state.uploads[1].fingerprint, fingerprint)
    local p = io.popen("md5 -q '" .. epub .. "' 2>/dev/null || md5sum '" .. epub .. "' | cut -d' ' -f1")
    local local_md5 = p:read("*a"):gsub("%s+", "")
    p:close()
    T.eq(state.uploads[1].md5, local_md5, "server got the unchanged file")
    -- Every wait message was closed again and none is left with a live cancel callback.
    for _, w in ipairs(S.shown) do
        if w.kind == "InfoMessage" and w.text:find("Tap to", 1, true) then
            T.eq(w._open, false, "wait message left open: " .. w.text)
        end
    end
end)

T.test("Save as note creates the highlight with the answer as note", function()
    S.reset()
    local viewer_before = #ui.annotation.annotations
    -- Re-run explain (book known now) to get a fresh viewer.
    ui.highlight.buttons["12_graspium"](selection_this).callback()
    S.button(S.last("ButtonDialog"), "Explain this").callback()
    local viewer = S.last("AnswerPanel")
    S.button(viewer, "Save as note").callback()
    T.eq(#ui.annotation.annotations, viewer_before + 1)
    local item = ui.annotation.annotations[#ui.annotation.annotations]
    T.eq(item.text, "a ledger of salt")
    T.eq(item.pos0, "/body/DocFragment[2]/body/p[3]/text().80")
    T.eq(item.drawer, "lighten")
    T.contains(item.note, 'Here "a ledger of salt" means')
    T.eq(item.chapter, "Chapter One")
    local ev = S.events[#S.events]
    T.eq(ev.name, "AnnotationsModified")
    T.eq(ev.args[1].nb_notes_added, 1)
    T.eq(S.button(viewer, "Saved ✓").enabled, false, "the button says it is saved")
    T.ok(not viewer.closed, "the answer stays open after saving")
    T.eq(plugin.annotations_dirty, true)
end)

T.test("Saving again appends to the note of the same highlight", function()
    S.reset()
    local n = #ui.annotation.annotations
    ui.highlight.buttons["12_graspium"](selection_this).callback()
    S.button(S.last("ButtonDialog"), "Ask a question…").callback()
    local input = S.last("InputDialog")
    input._typed = "Why salt?"
    S.button(input, "Ask").callback()
    local viewer = S.last("AnswerPanel")
    T.contains(viewer.text, "Question: Why salt?")
    S.button(viewer, "Save as note").callback()
    T.eq(#ui.annotation.annotations, n)
    T.contains(ui.annotation.annotations[n].note, "Why salt?")
    T.contains(ui.annotation.annotations[n].note, 'Here "a ledger of salt" means')
end)

T.test("Ask about this book (no selection) has no Save as note button", function()
    S.reset()
    plugin:askQuestionDialog(nil)
    local input = S.last("InputDialog")
    T.eq(input.title, "Your question about this book")
    input._typed = "   "
    S.button(input, "Ask").callback()
    T.eq(S.last("InfoMessage").text, "Please type a question")
    input._typed = "Who is the keeper?"
    S.button(input, "Ask").callback()
    local viewer = S.last("AnswerPanel")
    T.eq(viewer.title, "Who is the keeper?", "the question is the panel's title")
    T.ok(not pcall(S.button, viewer, "Save as note"))
end)

T.test("0.5.0 asks for the rich format and shows bold and italics; Save as note stays plain", function()
    S.reset()
    ui.highlight.buttons["12_graspium"](selection_this).callback()
    S.button(S.last("ButtonDialog"), "Ask a question…").callback()
    local input = S.last("InputDialog")
    input._typed = "RICH"
    S.button(input, "Ask").callback()
    local _, state = mock("GET", "/__mock/state")
    T.eq(state.last_ask.format, "rich")
    local panel = S.last("AnswerPanel")
    T.eq(panel.states[1], "waiting", "the panel waits first")
    T.eq(panel.state, "answer")
    T.contains(panel.html, "<b>Santiago</b> has gone <i>eighty-four days</i>")
    T.eq(panel.title, "RICH", "the question is the title")
    T.eq(panel.subtitle, "page 30 of 120", "the page is the subtitle")
    T.ok(not panel.html:find("Question", 1, true), "the body is the answer only")
    T.ok(not panel.text:find("<b>", 1, true) and not panel.text:find("**", 1, true), "plain text has no markup")
    local n = #ui.annotation.annotations
    S.button(panel, "Save as note").callback()
    T.ok(not panel.closed, "Save as note keeps the answer open")
    local note = ui.annotation.annotations[n].note
    T.contains(note, "Santiago has gone eighty-four days without a fish.")
    T.ok(not note:find("<", 1, true) and not note:find("*", 1, true), "the note is plain text")
end)

T.test("Cancel while waiting stops the question and closes the panel", function()
    S.reset()
    local panel_ref
    -- Background jobs run inline in the tests: cancel through the trap as a tap would.
    local Bgjob = require("graspium_bgjob")
    local run = Bgjob.run
    Bgjob.run = function(_task, opts)
        panel_ref = opts.trap
        T.eq(panel_ref.state, "waiting")
        local cancelled = false
        panel_ref:setDismissCallback(function() cancelled = true end)
        panel_ref:cancel()
        return cancelled and "cancelled" or "done", nil
    end
    plugin:ask{ mode = "recap" }
    Bgjob.run = run
    T.ok(panel_ref.closed, "panel closed")
    T.ok(S.notifications[#S.notifications] ~= "Cancelled", "no toast for the reader's own cancel")
    T.eq(plugin.answer_panel, nil)
end)

-- The book's wait animation (0.6.0) ----------------------------------------------------------------

local Waitanim = require("graspium_waitanim")
local function wait_state()
    local _, state = mock("GET", "/__mock/state")
    return state
end
local function read_all(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

T.test("0.6.0: no animation cached is the dot; after the answer it is fetched, the next question shows it", function()
    S.reset()
    local before = wait_state().wait_requests
    plugin:ask{ mode = "recap" }
    local panel = S.last("AnswerPanel")
    T.eq(panel.states[1], "waiting")
    T.eq(panel.frames, nil, "nothing cached: the dot")
    T.eq(panel.state, "answer")
    T.eq(wait_state().wait_requests, before, "not fetched before the answer")
    S.runScheduled() -- 2 s after the answer
    local st = wait_state()
    T.eq(st.wait_requests, before + 1, "fetched once, after the answer")
    T.eq(st.last_wait.fingerprint, fingerprint)
    T.ok(st.last_wait.version == nil or st.last_wait.version == json.null, "no version cached yet")
    local paths = plugin:waitAnimCache():frames(fingerprint)
    T.eq(#paths, 4)
    T.contains(paths[1], S.datadir .. "/cache/graspium/wait/" .. fingerprint .. "/frame-1.png")
    T.eq(plugin:waitAnimCache():readMeta(fingerprint).version, "2026-12-01T09:00:00.000Z")
    S.reset()
    plugin:ask{ mode = "recap" }
    panel = S.last("AnswerPanel")
    T.eq(#panel.frames, 4, "the next question waits with the book's animation")
    for _, path in ipairs(panel.frames) do
        T.eq(read_all(path):sub(1, 8), Waitanim.PNG_SIGNATURE, "a PNG on disk")
    end
    T.ok(read_all(panel.frames[1]) ~= read_all(panel.frames[2]), "frames differ")
    S.runScheduled()
    T.eq(wait_state().wait_requests, before + 1, "cached and fresh: not asked again")
end)

T.test("0.6.0: a day later it asks with its version; unchanged keeps the frames", function()
    S.reset()
    local cache = plugin:waitAnimCache()
    local meta = cache:readMeta(fingerprint)
    meta.checked_at = os.time() - Waitanim.RECHECK_SECONDS - 1
    cache:writeMeta(fingerprint, meta)
    local before = wait_state().wait_requests
    plugin:prefetchWaitAnimation(plugin:bookInfo())
    local st = wait_state()
    T.eq(st.wait_requests, before + 1)
    T.eq(st.last_wait.version, "2026-12-01T09:00:00.000Z")
    T.eq(cache:readMeta(fingerprint).status, "ready")
    T.ok(os.time() - cache:readMeta(fingerprint).checked_at < 5, "checked now")
    T.eq(#cache:frames(fingerprint), 4)
end)

T.test("0.6.0: offline it never asks and never prompts for Wi-Fi", function()
    S.reset()
    local cache = plugin:waitAnimCache()
    cache:touch(fingerprint, "queued", os.time()) -- due
    local before, prompts, ons = wait_state().wait_requests, S.wifi_prompts, S.wifi_turn_ons
    S.online = false
    plugin:prefetchWaitAnimation(plugin:bookInfo())
    plugin:ask{ mode = "recap" }
    S.runScheduled()
    S.online = true
    T.eq(wait_state().wait_requests, before, "no request")
    T.eq(S.wifi_turn_ons, ons, "Wi-Fi never turned on for it")
    T.eq(S.wifi_prompts, prompts + 1, "only the question itself asked for Wi-Fi")
    S.wifi_prompts = prompts -- a later test counts the prompts from zero
end)

T.test("0.6.0: queued is the dot and looks again after the next answer; a bad frame is refused", function()
    S.reset()
    local cache = plugin:waitAnimCache()
    mock("POST", "/__mock/config", { wait_status = "none" })
    plugin:prefetchWaitAnimation(plugin:bookInfo()) -- due since the offline test
    T.eq(cache:frames(fingerprint), nil, "no animation any more: the dot")
    cache:touch(fingerprint, "queued", os.time())
    mock("POST", "/__mock/config", { wait_status = "queued" })
    plugin:ask{ mode = "recap" }
    T.eq(S.last("AnswerPanel").frames, nil)
    S.runScheduled()
    T.eq(cache:readMeta(fingerprint).status, "queued")
    mock("POST", "/__mock/config", { wait_status = json.null, wait_bad = true })
    S.reset()
    plugin:ask{ mode = "recap" }
    S.runScheduled()
    T.eq(cache:frames(fingerprint), nil, "a reply with a frame that is not a PNG writes nothing")
    T.eq(cache:readMeta(fingerprint).status, "queued", "and is asked about again")
    mock("POST", "/__mock/config", { wait_bad = false })
    S.reset()
    plugin:ask{ mode = "recap" }
    S.runScheduled()
    T.eq(#cache:frames(fingerprint), 4, "generated meanwhile: here after the next answer")
    S.reset()
    plugin:ask{ mode = "recap" }
    T.eq(#S.last("AnswerPanel").frames, 4)
end)

T.test("0.6.0: opening a book looks for its animation 5 s later, in the background", function()
    S.reset()
    local cache = plugin:waitAnimCache()
    cache:touch(fingerprint, "generating", os.time())
    local before = wait_state().wait_requests
    plugin:onReaderReady()
    local at5
    for _, t in ipairs(S.scheduled) do if t.sec == 5 then at5 = t.fn end end
    T.ok(at5, "scheduled 5 s after the book opened")
    T.eq(wait_state().wait_requests, before, "nothing at open itself")
    at5()
    T.eq(wait_state().wait_requests, before + 1)
    T.eq(cache:readMeta(fingerprint).status, "ready")
    S.reset()
end)

T.test("The story so far", function()
    S.reset()
    local m = {}
    plugin:addToMainMenu(m)
    for _, item in ipairs(m.graspium.sub_item_table_func()) do
        if item.text == "The story so far" then
            T.ok(item.enabled_func())
            item.callback()
        end
    end
    local viewer = S.last("AnswerPanel")
    T.eq(viewer.title, "The story so far")
    T.contains(viewer.text, "25 %")
end)

T.test("server error sentence is shown as-is (rate limit)", function()
    S.reset()
    plugin:ask{ mode = "ask", question = "RATE_LIMIT" }
    T.eq(S.last("AnswerPanel").state, "message", "the error shows in the panel")
    T.eq(S.last("AnswerPanel").text, "Slow down: one question every few seconds.")
    T.ok(pcall(S.button, S.last("AnswerPanel"), "Try again"), "a rate limit offers another try")
end)

T.test("limit_reached (429) and answer_failed (503) show the server's sentence", function()
    S.reset()
    plugin:ask{ mode = "ask", question = "LIMIT" }
    local first = S.last("AnswerPanel")
    T.eq(first.text, "You have used your 10 questions for today on the Free plan.")
    T.ok(not pcall(S.button, first, "Try again"), "the daily limit offers no retry")
    plugin:ask{ mode = "ask", question = "FAIL" }
    T.eq(S.last("AnswerPanel").text, "Graspium could not answer just now. The question was not counted.")
    T.ok(first.closed, "a new question closes the panel of the one before")
    local failed = S.last("AnswerPanel")
    S.button(failed, "Try again").callback()
    T.ok(failed.closed, "Try again replaces the panel")
    T.ok(S.last("AnswerPanel") ~= failed, "and asks the same question again")
    local _, st = mock("GET", "/__mock/state")
    T.eq(st.last_ask.question, "FAIL")
    S.button(S.last("AnswerPanel"), "Close").callback()
    T.ok(S.last("AnswerPanel").closed)
    T.eq(plugin.answer_panel, nil)
end)

T.test("an upload the server prepared at once skips the waiting", function()
    S.reset()
    local epub2 = tmpdir .. "/test-second.epub"
    os.execute("bash '" .. here .. "/fixtures/make-epub.sh' '" .. epub2 .. "' 'Second Test Book' >/dev/null")
    mock("POST", "/__mock/config", { upload_ready = true })
    local saved_file, saved_fp = ui.document.file, ui.doc_settings.data.partial_md5_checksum
    ui.document.file = epub2
    ui.doc_settings.data.partial_md5_checksum = pmd5.of(epub2, tmpdir)
    plugin:ask{ mode = "recap" }
    S.last("ConfirmBox").ok_callback()
    ui.document.file, ui.doc_settings.data.partial_md5_checksum = saved_file, saved_fp
    mock("POST", "/__mock/config", { upload_ready = false })
    T.eq(S.last("AnswerPanel").title, "The story so far")
    for _, w in ipairs(S.shown) do
        T.ok(not (w.kind == "InfoMessage" and w.text:find("Graspium is reading", 1, true)), "should not have waited")
    end
end)

T.test("offline: KOReader's Wi-Fi prompt is used, nothing is sent", function()
    S.reset()
    S.online = false
    plugin:ask{ mode = "recap" }
    S.online = true
    T.eq(S.wifi_prompts, 1)
    T.eq(S.last("AnswerPanel"), nil)
end)

T.test("Sync highlights now: pushes ours, applies Graspium's, reports skipped", function()
    S.reset()
    mock("POST", "/__mock/highlights", { fingerprint = fingerprint, highlights = {
        { text = "made on the web", note = "web note", pos0 = "/body/DocFragment[2]/body/p[20]/text().0",
          pos1 = "/body/DocFragment[2]/body/p[20]/text().15", created_at = "2026-11-20T10:00:00Z", updated_at = "2026-11-20T10:00:00Z", deleted = false },
        { text = "find me in the book", pos0 = json.null, pos1 = json.null, created_at = "2026-11-20T10:00:01Z", updated_at = "2026-11-20T10:00:01Z", deleted = false },
        { text = "a sentence that is not in this book", pos0 = json.null, pos1 = json.null, created_at = "2026-11-20T10:00:02Z", updated_at = "2026-11-20T10:00:02Z", deleted = false },
    } })
    local before = #ui.annotation.annotations
    plugin:syncHighlights()
    local msg = S.last("InfoMessage").text
    T.contains(msg, "Sent: 1")
    T.contains(msg, "Received from Graspium: 2")
    T.contains(msg, "Skipped 1 highlight(s)")
    T.eq(#ui.annotation.annotations, before + 2)
    local web = ui.annotation.annotations[before + 1]
    T.eq(web.text, "made on the web")
    T.eq(web.note, "web note")
    T.eq(web.pos0, web_xp.start, "located by text (Graspium sends no xpointers)")
    local found = ui.annotation.annotations[before + 2]
    T.eq(found.pos0, found_xp.start)
    T.eq(found.pos1, found_xp["end"])
    local _, state = mock("GET", "/__mock/state")
    local hl = state.highlights[fingerprint]
    local mine
    for _, h in ipairs(hl) do if type(h.note) == "string" and h.note:find("Why salt", 1, true) then mine = h end end
    T.ok(mine, "our highlight reached the server")
    T.eq(mine.text, "a ledger of salt")
    T.ok(plugin:loadSyncState().last_sync, "last_sync stored")
end)

T.test("second sync sends placed Graspium highlights back with their server_id, no copies", function()
    S.reset()
    plugin:syncHighlights()
    T.contains(S.last("InfoMessage").text, "Received from Graspium: 0")
    local _, state = mock("GET", "/__mock/state")
    local count, with_client = 0, 0
    for _, h in ipairs(state.highlights[fingerprint]) do
        count = count + 1
        if h.origin == "graspium" and type(h.client_id) == "string" then with_client = with_client + 1 end
    end
    T.eq(count, 4, "1 ours + 3 seeded, no copies")
    T.eq(with_client, 2, "the two placed ones now carry the reader's client_id")
end)

T.test("note and colour changed in Graspium arrive on the reader", function()
    S.reset()
    local _, state = mock("GET", "/__mock/state")
    local sid
    for _, h in ipairs(state.highlights[fingerprint]) do if h.text == "find me in the book" then sid = h.server_id end end
    mock("POST", "/__mock/edit", { fingerprint = fingerprint, server_id = sid, note = "added in Graspium", color = "green" })
    plugin:syncHighlights()
    T.contains(S.last("InfoMessage").text, "Received from Graspium: 1")
    local item
    for _, it in ipairs(ui.annotation.annotations) do if it.text == "find me in the book" then item = it end end
    T.eq(item.note, "added in Graspium")
    T.eq(item.color, "green")
end)

T.test("deleting a highlight on the reader deletes it on Graspium", function()
    S.reset()
    local idx
    for i, item in ipairs(ui.annotation.annotations) do if item.text == "made on the web" then idx = i end end
    ui.bookmark:removeItemByIndex(idx)
    plugin:syncHighlights()
    T.contains(S.last("InfoMessage").text, "Deleted on Graspium: 1")
    local _, state = mock("GET", "/__mock/state")
    for _, h in ipairs(state.highlights[fingerprint]) do
        if h.text == "made on the web" then T.eq(h.deleted, true) end
    end
end)

T.test("a highlight deleted in Graspium is removed on the reader", function()
    S.reset()
    local _, state = mock("GET", "/__mock/state")
    local sid
    for _, h in ipairs(state.highlights[fingerprint]) do if h.text == "find me in the book" then sid = h.server_id end end
    mock("POST", "/__mock/edit", { fingerprint = fingerprint, server_id = sid, deleted = true })
    local before = #ui.annotation.annotations
    plugin:syncHighlights()
    T.contains(S.last("InfoMessage").text, "Received from Graspium: 1")
    T.eq(#ui.annotation.annotations, before - 1)
    for _, it in ipairs(ui.annotation.annotations) do T.ok(it.text ~= "find me in the book") end
    -- and the next sync sends no tombstone back for it
    S.reset()
    plugin:syncHighlights()
    T.contains(S.last("InfoMessage").text, "Deleted on Graspium: 0")
end)

T.test("highlights over the per-sync search cap arrive with the next sync, none twice", function()
    S.reset()
    local seeded = {}
    for i = 1, 3 do
        local text = "capped highlight number " .. i
        book_text[text] = { start = "/body/DocFragment[3]/body/p[" .. i .. "]/text().0",
            ["end"] = "/body/DocFragment[3]/body/p[" .. i .. "]/text().20" }
        seeded[i] = { text = text, pos0 = json.null, pos1 = json.null, created_at = "2026-11-21T10:00:0" .. i .. "Z",
            updated_at = "2026-11-21T10:00:0" .. i .. "Z", deleted = false }
    end
    mock("POST", "/__mock/highlights", { fingerprint = fingerprint, highlights = seeded })
    local function count_capped()
        local n = 0
        for _, it in ipairs(ui.annotation.annotations) do
            if it.text:find("capped highlight number", 1, true) then n = n + 1 end
        end
        return n
    end
    local last_before = plugin:loadSyncState().last_sync
    plugin.max_locate_per_sync = 2
    plugin:syncHighlights()
    T.contains(S.last("InfoMessage").text, "1 more highlight(s) from Graspium follow")
    T.eq(count_capped(), 2)
    T.eq(plugin:loadSyncState().last_sync, last_before, "last_sync held back")
    S.reset()
    plugin:syncHighlights()
    T.eq(count_capped(), 3, "the third one arrived")
    T.ok(plugin:loadSyncState().last_sync ~= last_before, "last_sync moves on once all are placed")
    S.reset()
    plugin:syncHighlights()
    T.eq(count_capped(), 3, "no copies")
    plugin.max_locate_per_sync = nil
end)

local function count_text(text)
    local n = 0
    for _, it in ipairs(ui.annotation.annotations) do if it.text == text then n = n + 1 end end
    return n
end

local function graspium_rows(text)
    local _, state = mock("GET", "/__mock/state")
    local n = 0
    for _, h in ipairs(state.highlights[fingerprint] or {}) do if h.text == text and not h.deleted then n = n + 1 end end
    return n
end

T.test("same account, same book: a server_id Graspium no longer has is deleted on the reader", function()
    S.reset()
    local item
    for _, it in ipairs(ui.annotation.annotations) do if it.text == "capped highlight number 3" then item = it end end
    local sid = plugin:loadSyncState().server[item.datetime]
    T.ok(sid, "placed from Graspium")
    mock("POST", "/__mock/drop", { fingerprint = fingerprint, server_id = sid })
    plugin:syncHighlights()
    T.eq(count_text("capped highlight number 3"), 0)
    T.eq(plugin:loadSyncState().server[item.datetime], nil)
end)

T.test("book deleted in Graspium and added again: state starts over, nothing deleted, no copies", function()
    S.reset()
    local before = #ui.annotation.annotations
    local old_book = plugin:loadSyncState().book_id
    T.ok(old_book, "the sync stored the book_id")
    local _, re = mock("POST", "/__mock/readd", { fingerprint = fingerprint })
    plugin:syncHighlights()
    T.eq(#ui.annotation.annotations, before, "nothing deleted on the reader")
    local state = plugin:loadSyncState()
    T.eq(state.book_id, re.book_id)
    T.ok(state.book_id ~= old_book)
    T.eq(next(state.server), nil, "no server_id of the old book is remembered")
    T.eq(graspium_rows("capped highlight number 1"), 1, "re-created in Graspium once")
    S.reset()
    plugin:syncHighlights()
    T.eq(#ui.annotation.annotations, before, "a second sync places nothing twice")
    T.eq(graspium_rows("capped highlight number 1"), 1, "no copies in Graspium")
    T.eq(count_text("capped highlight number 1"), 1)
end)

T.test("pairing with another account starts each book's highlight state over and deletes nothing", function()
    S.reset()
    T.eq(plugin:get("account_id"), "acct-mock-1")
    T.ok(next(plugin:loadSyncState().known), "the book has a sync state")
    local before = #ui.annotation.annotations
    mock("POST", "/__mock/config", { account_id = "acct-mock-2" })
    plugin:showAccount()
    T.eq(plugin:get("account_id"), "acct-mock-2")
    local state = plugin:loadSyncState()
    T.eq(next(state.known), nil)
    T.eq(next(state.server), nil)
    T.eq(state.last_sync, nil)
    S.reset()
    plugin:syncHighlights()
    T.eq(#ui.annotation.annotations, before, "nothing deleted on the reader")
    T.contains(S.last("InfoMessage").text, "Deleted on Graspium: 0")
    mock("POST", "/__mock/config", { account_id = "acct-mock-1" })
    plugin:showAccount()
end)

T.test("a sync while another one runs is refused, nothing is placed twice", function()
    S.reset()
    plugin.sync_running = true
    local before = #ui.annotation.annotations
    plugin:syncHighlights()
    T.contains(S.last("InfoMessage").text, "already running")
    T.eq(#ui.annotation.annotations, before)
    plugin.sync_running = false
end)

T.test("closing the book pushes changed highlights when online, silently", function()
    S.reset()
    ui.annotation:addItem({ text = "closing push", pos0 = "/body/DocFragment[2]/body/p[40]/text().0",
        pos1 = "/body/DocFragment[2]/body/p[40]/text().12", drawer = "lighten", datetime = "2026-11-23 11:11:11" })
    plugin:onAnnotationsModified()
    plugin:onCloseDocument()
    T.eq(S.last("InfoMessage"), nil, "no popup on close")
    T.eq(plugin.annotations_dirty, false)
    local _, state = mock("GET", "/__mock/state")
    local seen = false
    for _, h in ipairs(state.highlights[fingerprint]) do if h.client_id == "2026-11-23 11:11:11" then seen = true end end
    T.ok(seen, "pushed on close")
end)

T.test("closing the book offline with Wi-Fi for sync off: nothing sent, no prompt, it waits", function()
    S.reset()
    plugin:set("wifi_on", false)
    S.online, S.wifi_on = false, false
    plugin.annotations_dirty = true
    local prompts, ons = S.wifi_prompts, S.wifi_turn_ons
    plugin:onCloseDocument()
    T.eq(S.wifi_prompts, prompts)
    T.eq(S.wifi_turn_ons, ons, "Wi-Fi not touched")
    T.eq(plugin.annotations_dirty, true)
    T.ok(plugin:get("pending")[fingerprint].highlights, "queued for later")
    -- Back online: the queue drains.
    S.online, S.wifi_on = true, true
    plugin.last_online_run = nil
    plugin:onNetworkConnected()
    S.runScheduled()
    T.eq(next(plugin:get("pending")), nil, "sent once online")
    T.eq(plugin.annotations_dirty, false)
    plugin:set("wifi_on", nil)
end)

local function positions_on_server()
    local _, state = mock("GET", "/__mock/state")
    return state.positions[fingerprint]
end

local function count_requests(method, path)
    local _, state = mock("GET", "/__mock/state")
    local n = 0
    for _, r in ipairs(state.requests) do if r.method == method and r.path == path then n = n + 1 end end
    return n
end

T.test("reading position: pushed when it changed, not again when it did not", function()
    S.reset()
    S.xpointer, S.percent, S.page = "/body/DocFragment[2]/body/p[310]/text().0", 0.26, 31
    T.eq(plugin:pushPosition{}, "moved")
    T.eq(positions_on_server().xpointer, S.xpointer)
    local before = count_requests("PUT", "/api/koreader/plugin/v1/position")
    T.eq(plugin:pushPosition{}, "same")
    T.eq(count_requests("PUT", "/api/koreader/plugin/v1/position"), before, "no request for an unchanged position")
end)

T.test("reading position: the reader's own position coming back does not move it", function()
    S.reset()
    local known, what = plugin:pullPosition{}
    T.eq(known, true)
    T.eq(what, "seen")
    T.eq(S.event("GotoXPointer"), nil)
end)

T.test("reading position: newer and further in Graspium moves the reader, with a way back", function()
    S.reset()
    mock("POST", "/__mock/position", { fingerprint = fingerprint, xpointer = "/body/DocFragment[4]/body/p[500]", word = 41000 })
    local known, what, page = plugin:pullPosition{}
    T.eq(what, "moved")
    T.eq(page, 500)
    T.eq(S.event("GotoXPointer").args[1], "/body/DocFragment[4]/body/p[500]")
    T.eq(ui.link.stack[#ui.link.stack], "/body/DocFragment[2]/body/p[310]/text().0", "KOReader's location stack has the old place")
    T.contains(S.notifications[#S.notifications], "Moved to page 500")
    -- And it does not jump again for the same Graspium position.
    S.reset()
    local _, again = plugin:pullPosition{}
    T.eq(again, "seen")
end)

T.test("reading position: behind, a seed (null) or a page turned here since: the reader stays", function()
    S.reset()
    mock("POST", "/__mock/position", { fingerprint = fingerprint, xpointer = "/body/DocFragment[3]/body/p[100]", word = 9000 })
    local _, what = plugin:pullPosition{}
    T.eq(what, "not_further")
    mock("POST", "/__mock/position", { fingerprint = fingerprint, position = json.null })
    _, what = plugin:pullPosition{}
    T.eq(what, "no_position")
    -- Saved in Graspium now; a page was turned here a moment later (KOReader's own rule).
    mock("POST", "/__mock/position", { fingerprint = fingerprint, xpointer = "/body/DocFragment[5]/body/p[900]", word = 80000 })
    plugin.last_turn = os.time() + 5
    _, what = plugin:pullPosition{}
    T.eq(what, "read_here_since")
    plugin.last_turn = nil
    T.eq(S.event("GotoXPointer"), nil)
end)

T.test("reading position: Ask before jumping asks once; Stay here is remembered", function()
    S.reset()
    plugin:set("ask_before_jump", true)
    mock("POST", "/__mock/position", { fingerprint = fingerprint, xpointer = "/body/DocFragment[6]/body/p[700]", word = 60000 })
    plugin:pullPosition{}
    local box = S.last("ConfirmBox")
    T.contains(box.text, "page 700 of 120")
    T.eq(box.ok_text, "Go there")
    T.eq(box.cancel_text, "Stay here")
    box.cancel_callback()
    T.eq(S.event("GotoXPointer"), nil)
    S.reset()
    local _, what = plugin:pullPosition{}
    T.eq(what, "seen")
    T.eq(S.last("ConfirmBox"), nil)
    plugin:set("ask_before_jump", nil)
end)

T.test("reading position: periodic push after 20 page turns, 10 s after the last one", function()
    S.reset()
    local before = count_requests("PUT", "/api/koreader/plugin/v1/position")
    for p = 701, 720 do
        S.page, S.xpointer = p, "/body/DocFragment[6]/body/p[" .. p .. "]"
        plugin:onPageUpdate(p)
    end
    T.eq(#S.scheduled, 1, "one push scheduled")
    T.eq(S.scheduled[1].sec, 10)
    S.runScheduled()
    T.eq(count_requests("PUT", "/api/koreader/plugin/v1/position"), before + 1)
    T.eq(positions_on_server().xpointer, "/body/DocFragment[6]/body/p[720]")
end)

T.test("reading position: left alone while KOReader's own progress sync runs automatically", function()
    S.reset()
    S.LuaSettings:open(tmpdir .. "/kosync.lua").data.settings = { auto_sync = true, username = "gr-abcdef", userkey = "x" }
    plugin._kosync_checked = nil
    S.xpointer = "/body/DocFragment[6]/body/p[730]"
    local before = count_requests("PUT", "/api/koreader/plugin/v1/position")
    T.eq(plugin:pushPosition{}, nil)
    local _, what = plugin:pullPosition{}
    T.eq(what, "off")
    T.eq(count_requests("PUT", "/api/koreader/plugin/v1/position"), before)
    S.LuaSettings:open(tmpdir .. "/kosync.lua").data.settings = nil
    plugin._kosync_checked = nil
end)

T.test("going to sleep offline: Wi-Fi on, position and highlights sent, Wi-Fi off again", function()
    S.reset()
    S.online, S.wifi_on, S.wifi_connects = false, false, true
    S.xpointer = "/body/DocFragment[6]/body/p[740]"
    ui.annotation:addItem({ text = "sleep push", pos0 = "/body/DocFragment[2]/body/p[41]/text().0",
        pos1 = "/body/DocFragment[2]/body/p[41]/text().10", drawer = "lighten", datetime = "2026-11-24 09:09:09" })
    plugin:onAnnotationsModified()
    local ons, offs = S.wifi_turn_ons, S.wifi_offs
    plugin:onSuspend()
    T.eq(S.wifi_turn_ons, ons + 1, "Wi-Fi turned on once")
    T.eq(S.wifi_offs, offs + 1, "and off again: it was off before")
    T.eq(positions_on_server().xpointer, "/body/DocFragment[6]/body/p[740]")
    local _, state = mock("GET", "/__mock/state")
    local seen = false
    for _, h in ipairs(state.highlights[fingerprint]) do if h.client_id == "2026-11-24 09:09:09" then seen = true end end
    T.ok(seen, "highlight sent before sleep")
    T.eq(next(plugin:get("pending")), nil)
    plugin:onResume()
    S.online, S.wifi_on = true, true
end)

T.test("going to sleep offline when Wi-Fi does not come up: gives up at the deadline, backs off, no loop", function()
    S.reset()
    S.online, S.wifi_on, S.wifi_connects = false, false, false
    S.xpointer = "/body/DocFragment[6]/body/p[750]"
    local ons, offs = S.wifi_turn_ons, S.wifi_offs
    plugin:onSuspend()
    T.eq(S.wifi_turn_ons, ons + 1)
    local timer
    for _, t in ipairs(S.scheduled) do if t.sec == 10 then timer = t end end
    T.ok(timer, "a 10 s deadline")
    timer.fn()
    T.eq(S.wifi_offs, offs + 1, "Wi-Fi put back off")
    T.ok(plugin:get("wifi_backoff_until") > os.time(), "backs off")
    T.ok(plugin:get("pending")[fingerprint].position, "the position waits")
    plugin:onCloseDocument()
    T.eq(S.wifi_turn_ons, ons + 1, "no second attempt while backing off")
    -- Ten minutes later, online again: the queue drains, and the push says how old it is.
    local pending = plugin:get("pending")
    pending[fingerprint].queued_at = os.time() - 600
    plugin:set("pending", pending)
    plugin:onResume()
    S.online, S.wifi_on, S.wifi_connects = true, true, true
    plugin.last_online_run = nil
    S.runScheduled()
    T.eq(next(plugin:get("pending")), nil)
    T.eq(positions_on_server().xpointer, "/body/DocFragment[6]/body/p[750]")
    T.ok((positions_on_server().age_s or 0) >= 600, "a queued push carries its age")
    plugin:set("wifi_backoff_until", nil)
end)

local function server_highlight(client_id)
    local _, state = mock("GET", "/__mock/state")
    for _, h in ipairs(state.highlights[fingerprint] or {}) do
        if h.client_id == client_id then return h end
    end
end

T.test("wake: the position is pulled as soon as the network works (no route yet: waits), once", function()
    S.reset()
    plugin.last_online_run, plugin.last_turn = nil, nil
    mock("POST", "/__mock/position", { fingerprint = fingerprint, xpointer = "/body/DocFragment[7]/body/p[900]", word = 70000 })
    S.online, S.wifi_on = false, false
    local gets, ons, prompts = count_requests("GET", "/api/koreader/plugin/v1/position"), S.wifi_turn_ons, S.wifi_prompts
    plugin:onResume()
    T.eq(#S.scheduled, 1, "one timer")
    T.eq(S.scheduled[1].sec, 2)
    S.runScheduled() -- 2 s: Wi-Fi still off
    S.runScheduled() -- 4 s
    -- 6 s: associated and names resolve, but no default route yet
    S.wifi_on, S.online, S.route = true, true, false
    S.runScheduled()
    T.eq(count_requests("GET", "/api/koreader/plugin/v1/position"), gets, "no request before the network works")
    T.eq(plugin.wake_loop:status(), "waiting")
    S.route = nil -- 8 s: the route is there
    S.runScheduled()
    T.eq(count_requests("GET", "/api/koreader/plugin/v1/position"), gets + 1, "pulled once")
    T.eq(S.event("GotoXPointer").args[1], "/body/DocFragment[7]/body/p[900]")
    T.eq(plugin.wake_loop:status(), "done")
    T.eq(#S.scheduled, 0, "the loop stopped at the first success")
    T.eq(S.wifi_turn_ons, ons, "Wi-Fi never turned on by the loop")
    T.eq(S.wifi_prompts, prompts, "no Wi-Fi prompt")
end)

T.test("wake: a request that fails for the network is tried again; a NetworkConnected looks at once", function()
    S.reset()
    plugin.last_online_run, plugin.last_turn = nil, nil
    S.online, S.wifi_on = false, false
    plugin:onResume()
    S.runScheduled()
    -- KOReader says the network connected: the waiting loop looks in 1 s, no second run is started.
    S.online, S.wifi_on = true, true
    plugin:onNetworkConnected()
    T.eq(#S.scheduled, 1, "still one timer")
    T.eq(S.scheduled[1].sec, 1)
    -- The first request fails (connection refused: the network is not quite there).
    plugin:set("base_url", "http://127.0.0.1:1")
    plugin:set("paired_base_url", "http://127.0.0.1:1")
    S.runScheduled()
    T.eq(plugin.wake_loop:status(), "waiting", "tries again")
    T.eq(#S.scheduled, 1)
    T.eq(S.scheduled[1].sec, 2)
    plugin:set("base_url", base)
    plugin:set("paired_base_url", base)
    local gets = count_requests("GET", "/api/koreader/plugin/v1/position")
    S.runScheduled()
    T.eq(count_requests("GET", "/api/koreader/plugin/v1/position"), gets + 1)
    T.eq(plugin.wake_loop:status(), "done")
end)

T.test("wake: no network for 60 s: 30 looks, then it gives up; Wi-Fi left off, nothing sent", function()
    S.reset()
    plugin.last_online_run = nil
    S.online, S.wifi_on = false, false
    local function api_requests()
        local _, st = mock("GET", "/__mock/state")
        local n = 0
        for _, r in ipairs(st.requests) do if r.path:sub(1, 5) == "/api/" then n = n + 1 end end
        return n
    end
    local before = api_requests()
    local ons = S.wifi_turn_ons
    plugin:onResume()
    local looks = 0
    while #S.scheduled > 0 and looks < 100 do
        looks = looks + 1
        S.runScheduled()
    end
    T.eq(looks, 30)
    T.eq(plugin.wake_loop:status(), "gave_up")
    T.eq(S.wifi_turn_ons, ons)
    T.eq(api_requests(), before, "nothing sent")
    S.online, S.wifi_on = true, true
end)

T.test("wake: never two loops; closing the book or sleeping again stops it", function()
    S.reset()
    plugin.last_online_run = nil
    plugin:set("wifi_on", false) -- so closing does not try Wi-Fi itself
    S.online, S.wifi_on = false, false
    plugin:onResume()
    plugin:onResume()
    T.eq(#S.scheduled, 1, "a second wake starts the loop over, it does not add one")
    plugin:onCloseDocument()
    T.eq(plugin.wake_loop:status(), "cancelled")
    T.eq(#S.scheduled, 0, "closing the book stops it")
    plugin:onResume()
    S.runScheduled()
    T.eq(plugin.wake_loop:status(), "waiting")
    plugin:onSuspend()
    T.eq(plugin.wake_loop:status(), "cancelled")
    T.eq(#S.scheduled, 0, "sleeping again stops it")
    -- A NetworkConnected while asleep starts nothing.
    S.online, S.wifi_on = true, true
    plugin:onNetworkConnected()
    T.eq(#S.scheduled, 0)
    plugin.suspending = false
    plugin:set("wifi_on", nil)
    plugin:set("pending", {})
end)

local hl_n = 0
local function make_highlight(text)
    hl_n = hl_n + 1
    local item = { text = text, pos0 = "/body/DocFragment[2]/body/p[" .. (60 + hl_n) .. "]/text().0",
        pos1 = "/body/DocFragment[2]/body/p[" .. (60 + hl_n) .. "]/text().9", drawer = "lighten",
        datetime = string.format("2026-11-26 10:%02d:00", hl_n) }
    ui.annotation:addItem(item)
    ui:handleEvent({ name = "AnnotationsModified", handler = "onAnnotationsModified", args = { { item, nb_highlights_added = 1 } } })
    return item
end

T.test("highlights: sent a few seconds after they are made, a burst in one request", function()
    S.reset()
    local syncs = count_requests("POST", "/api/koreader/plugin/v1/highlights/sync")
    local a, b, c = make_highlight("burst one"), make_highlight("burst two"), make_highlight("burst three")
    T.eq(#S.scheduled, 1, "one timer for the burst")
    T.eq(S.scheduled[1].sec, 3)
    T.eq(count_requests("POST", "/api/koreader/plugin/v1/highlights/sync"), syncs, "nothing sent yet")
    S.runScheduled()
    T.eq(count_requests("POST", "/api/koreader/plugin/v1/highlights/sync"), syncs + 1, "one request")
    for _, h in ipairs({ a, b, c }) do T.ok(server_highlight(h.datetime), "on Graspium: " .. h.text) end
    T.eq(plugin.annotations_dirty, false)
    T.eq(next(plugin:get("pending")), nil, "nothing left in the queue")
    T.eq(S.last("InfoMessage"), nil, "silent")
end)

T.test("highlights: a delete is sent too", function()
    S.reset()
    local item = make_highlight("deleted soon")
    S.runScheduled()
    T.ok(server_highlight(item.datetime))
    for i, it in ipairs(ui.annotation.annotations) do
        if it == item then ui.bookmark:removeItemByIndex(i) break end
    end
    S.runScheduled()
    local h = server_highlight(item.datetime)
    T.ok(h == nil or h.deleted, "deleted on Graspium")
end)

T.test("highlights: a note edited in place (no KOReader event) goes with the next page turn", function()
    S.reset()
    local item = make_highlight("note later")
    S.runScheduled()
    item.note = "a note typed later"
    item.datetime_updated = "2026-11-26 11:59:59" -- what KOReader's setBookmarkNote does, with no event
    T.eq(#S.scheduled, 0)
    S.page = S.page + 1
    plugin:onPageUpdate(S.page)
    S.runScheduled()
    T.eq(server_highlight(item.datetime).note, "a note typed later")
end)

T.test("highlights: offline they wait in the queue (no prompt, Wi-Fi untouched) and go with the next sync", function()
    S.reset()
    S.online, S.wifi_on = false, false
    local ons, prompts = S.wifi_turn_ons, S.wifi_prompts
    local item = make_highlight("made offline")
    S.runScheduled()
    T.eq(S.wifi_turn_ons, ons)
    T.eq(S.wifi_prompts, prompts)
    T.eq(S.last("InfoMessage"), nil)
    T.ok(plugin:get("pending")[fingerprint].highlights, "queued on disk")
    T.eq(plugin:get("pending")[fingerprint].position, nil, "the highlight alone, not the position")
    T.eq(server_highlight(item.datetime), nil)
    S.online, S.wifi_on = true, true
    plugin.last_online_run = nil
    plugin:onNetworkConnected()
    S.runScheduled()
    T.ok(server_highlight(item.datetime), "sent once online")
    T.eq(next(plugin:get("pending")), nil)
end)

T.test("highlights: a highlight made while a sync runs is not lost when that sync finishes", function()
    S.reset()
    plugin.sync_running = true
    local item = make_highlight("during a sync")
    S.runScheduled()
    T.eq(#S.scheduled, 1, "waits for the running sync")
    plugin.sync_running = false
    S.runScheduled()
    T.ok(server_highlight(item.datetime))
    T.eq(plugin.annotations_dirty, false)
end)

T.test("a book Graspium does not have: asked once on opening; Not this book is remembered", function()
    S.reset()
    local epub3 = tmpdir .. "/test-third.epub"
    os.execute("bash '" .. here .. "/fixtures/make-epub.sh' '" .. epub3 .. "' 'Third Test Book' >/dev/null")
    local saved_file, saved_fp = ui.document.file, ui.doc_settings.data.partial_md5_checksum
    ui.document.file = epub3
    ui.doc_settings.data.partial_md5_checksum = pmd5.of(epub3, tmpdir)
    plugin:onlineBookOpen()
    local box = S.last("ConfirmBox")
    T.contains(box.text, "Send this book")
    T.eq(box.cancel_text, "Not this book")
    T.eq(box.other_buttons[1][1].text, "Always send books I open")
    box.cancel_callback()
    S.reset()
    plugin:onlineBookOpen()
    T.eq(S.last("ConfirmBox"), nil, "not asked again for this book")
    local _, state = mock("GET", "/__mock/state")
    local uploads = #state.uploads
    -- "Always send books I open" (here: already chosen) sends the next unknown book without asking.
    plugin:set("always_send", true)
    local epub4 = tmpdir .. "/test-fourth.epub"
    os.execute("bash '" .. here .. "/fixtures/make-epub.sh' '" .. epub4 .. "' 'Fourth Test Book' >/dev/null")
    ui.document.file = epub4
    ui.doc_settings.data.partial_md5_checksum = pmd5.of(epub4, tmpdir)
    plugin:onlineBookOpen()
    T.eq(S.last("ConfirmBox"), nil)
    _, state = mock("GET", "/__mock/state")
    T.eq(#state.uploads, uploads + 1)
    T.contains(S.notifications[#S.notifications], "Sent “Plugin Test Book” to Graspium")
    plugin:set("always_send", nil)
    ui.document.file, ui.doc_settings.data.partial_md5_checksum = saved_file, saved_fp
end)

T.test("Sync now: position, highlights and books in one summary; a book deleted in Graspium stays", function()
    S.reset()
    local got = home_book("Library Book One - Lib Author.epub")
    mock("POST", "/__mock/library", { books = { { id = "lib-3", title = "Library Book Three", author = "Lib Author", path = lib_epub } } })
    plugin:syncAll()
    local msg = S.last("InfoMessage").text
    T.contains(msg, "Reading position")
    T.contains(msg, "Highlights synced")
    T.contains(msg, "Books:")
    T.ok(io.open(got, "rb"), "lib-1 is no longer in Graspium but stays on the reader")
    T.eq(home_book("Library Book Three - Lib Author.epub"), nil, "same file as one already here: not downloaded twice")
end)

T.test("downloads stop at the free space and resume with the next run", function()
    S.reset()
    local epub5 = tmpdir .. "/library-five.epub"
    os.execute("bash '" .. here .. "/fixtures/make-epub.sh' '" .. epub5 .. "' 'Library Book Five' >/dev/null")
    mock("POST", "/__mock/library", { books = { { id = "lib-5", title = "Library Book Five", author = "Lib Author", path = epub5 } } })
    S.free_bytes = 50 * 1024 * 1024
    local r = plugin:syncLibrary{ force = true }
    T.eq(r.downloaded, 0)
    T.eq(r.no_space, 1)
    S.free_bytes = 4 * 1024 * 1024 * 1024
    r = plugin:syncLibrary{ force = true }
    T.eq(r.downloaded, 1)
    T.ok(home_book("Library Book Five - Lib Author.epub"))
    r = plugin:syncLibrary{ force = true }
    T.eq(r.downloaded, 0, "a complete file is skipped")
    T.eq(r.have, 1)
end)

T.test("a library bigger than one run arrives batch after batch, without another tap", function()
    S.reset()
    Graspium.asleep = false -- an earlier test left the reader asleep
    local Library = require("graspium_library")
    local function status() local m = {}; plugin:addToMainMenu(m); return m.graspium.sub_item_table_func()[2].text_func() end
    local saved = Library.MAX_PER_RUN
    Library.MAX_PER_RUN = 1
    local list = {}
    for _, n in ipairs({ "Six", "Seven", "Eight" }) do
        local path = tmpdir .. "/library-" .. n:lower() .. ".epub"
        os.execute("bash '" .. here .. "/fixtures/make-epub.sh' '" .. path .. "' 'Library Book " .. n .. "' >/dev/null")
        table.insert(list, { id = "lib-" .. n:lower(), title = "Library Book " .. n, author = "Lib Author", path = path })
    end
    mock("POST", "/__mock/library", { books = list })
    local r = plugin:syncLibrary{ force = true }
    T.eq(r.downloaded, 1)
    T.eq(r.capped, 2)
    T.contains(S.notifications[#S.notifications], "2 more are coming")
    T.contains(status(), "1 of 3 books on this reader")
    T.eq(S.scheduled[#S.scheduled].sec, 3, "the next batch is scheduled")
    S.runScheduled()
    S.runScheduled()
    S.runScheduled()
    for _, n in ipairs({ "Six", "Seven", "Eight" }) do
        T.ok(home_book("Library Book " .. n .. " - Lib Author.epub"), "Library Book " .. n .. " arrived")
    end
    T.contains(status(), "3 of 3 books on this reader")
    T.eq(#S.scheduled, 0, "nothing more is scheduled once all are here")
    Library.MAX_PER_RUN = saved
end)

T.test("at the server's download limit the batches pause a minute and go on; sleep ends the chain", function()
    S.reset()
    local Library = require("graspium_library")
    local list = {}
    for _, n in ipairs({ "Nine", "Ten" }) do
        local path = tmpdir .. "/library-" .. n:lower() .. ".epub"
        os.execute("bash '" .. here .. "/fixtures/make-epub.sh' '" .. path .. "' 'Library Book " .. n .. "' >/dev/null")
        table.insert(list, { id = "lib-" .. n:lower(), title = "Library Book " .. n, author = "Lib Author", path = path })
    end
    mock("POST", "/__mock/library", { books = list })
    mock("POST", "/__mock/config", { file_limit = 1 })
    local r = plugin:syncLibrary{ force = true }
    T.eq(r.downloaded, 1)
    T.eq(r.failed, 1)
    T.eq(r.error and r.error.code, "rate_limited")
    T.eq(r.more_coming, true)
    T.eq(S.scheduled[#S.scheduled].sec, 60, "waits for the limit, at least a minute")
    mock("POST", "/__mock/config", { file_limit = 5 })
    S.runScheduled()
    T.ok(home_book("Library Book Nine - Lib Author.epub") and home_book("Library Book Ten - Lib Author.epub"), "both arrived")
    T.eq(#S.scheduled, 0)
    -- Going to sleep ends a chain that is waiting.
    plugin:continueLibrary()
    plugin:onSuspend()
    local function library_requests()
        local _, st = mock("GET", "/__mock/state")
        local n = 0
        for _, q in ipairs(st.requests) do if q.path:find("/library", 1, true) then n = n + 1 end end
        return n
    end
    local before = library_requests()
    S.runScheduled()
    T.eq(library_requests(), before, "no request while asleep")
    plugin:onResume()
    S.reset()
    mock("POST", "/__mock/config", { file_limit = false })
end)

T.test("the connect screen turned sideways keeps a tap beside it as the way out", function()
    S.reset()
    S.screen_w, S.screen_h = 1448, 1072
    plugin:startQrPairing(nil)
    local screen = S.last("ButtonDialog")
    T.eq(screen.dismissable, true)
    T.eq(screen.added[1].dimen.h, 260, "the QR code is no taller than a third of the screen")
    S.screen_w, S.screen_h = nil, nil
    S.button(screen, "Cancel").callback()
end)

T.test("the menu: status line, Sync now, settings with the defaults on", function()
    local m = {}
    plugin:addToMainMenu(m)
    local items = m.graspium.sub_item_table_func()
    T.contains(items[1].text_func(), "Connected as")
    T.contains(items[2].text_func(), "Last sync")
    T.contains(items[2].text_func(), "highlights")
    T.eq(items[5].text, "Sync now")
    T.eq(items[7].text, "Disconnect")
    local settings = items[6].sub_item_table_func()
    local by = {}
    for _, it in ipairs(settings) do if it.text then by[it.text] = it end end
    T.eq(by["Download my Graspium books automatically"].checked_func(), true)
    T.eq(by["Sync reading position"].checked_func(), true)
    T.eq(by["Sync highlights automatically"].checked_func(), true)
    T.eq(by["Turn Wi-Fi on to sync"].checked_func(), true)
    T.eq(by["Ask before jumping"].checked_func(), false)
    T.eq(by["Always send books I open"].checked_func(), false)
end)

T.test("German UI strings", function()
    S.gettext.current_lang = "de"
    local m = {}
    plugin:addToMainMenu(m)
    local items = m.graspium.sub_item_table_func()
    T.eq(items[3].text, "Frage zu diesem Buch…")
    T.eq(items[4].text, "Die Geschichte bis hier")
    T.eq(items[5].text, "Jetzt synchronisieren")
    S.gettext.current_lang = "C"
end)

T.test("the token goes only to the server it was paired with", function()
    T.ok(plugin:client().token ~= nil, "paired: the client carries the token")
    local saved = plugin:get("paired_base_url")
    plugin:set("paired_base_url", "https://elsewhere.example")
    T.eq(plugin:client().token, nil, "settings point at another server: no token")
    plugin:set("paired_base_url", saved)
    T.ok(plugin:client().token ~= nil)
end)

T.test("disconnect revokes the token on the server and forgets it", function()
    S.reset()
    local token = plugin:get("token")
    plugin:confirmDisconnect(nil)
    S.last("ConfirmBox").ok_callback()
    T.eq(plugin:get("token"), nil)
    local api = require("graspium_api").new{ base_url = base, token = token, transport = curl.transport }
    local d, e = api:call(api:meRequest())
    T.eq(d, nil)
    T.eq(e.code, "unauthorized")
end)

T.test("a revoked token disconnects the reader with the server's sentence", function()
    S.reset()
    plugin:set("token", "revoked-token")
    plugin:ask{ mode = "recap" }
    T.contains(S.last("AnswerPanel").text, "not connected to Graspium any more")
    T.eq(plugin:get("token"), nil)
end)


-- Pairing with a QR code (0.4.0) -----------------------------------------------------------------

local function menu_items()
    local m = {}
    plugin:addToMainMenu(m)
    return m.graspium.sub_item_table_func()
end

local function count_requests(route)
    local _, st = mock("GET", "/__mock/state")
    local n = 0
    for _, r in ipairs(st.requests) do if r.path:find(route, 1, true) then n = n + 1 end end
    return n, st
end

local function start_qr()
    S.reset()
    S.qr_texts = {}
    menu_items()[1].callback(nil) -- one tap: the connect screen, with no choice before it
    return S.last("ButtonDialog")
end

T.test("QR code: the reader shows the link as a QR code and the short code, and connects once approved", function()
    T.eq(plugin:get("token"), nil, "starts unpaired")
    local msg = start_qr()
    local _, st = count_requests("/device/code")
    local r = st.deviceRequests[#st.deviceRequests]
    T.eq(S.qr_texts[#S.qr_texts], base .. "/koreader/connect?user_code=" .. r.user_code, "the QR code is the approval link")
    T.eq(msg.added[1][1].image.qr, S.qr_texts[#S.qr_texts], "the QR code is on the screen")
    T.contains(msg.title, r.user_code)
    T.contains(msg.title, base:gsub("^https?://", "") .. "/koreader/connect")
    T.eq(msg.dismissable, false, "a tap beside the screen does not close it")
    T.eq(msg.added[1].not_focusable, true)
    T.ok(S.button(msg, "Cancel") and S.button(msg, "Type a code from Graspium instead"))
    T.eq(r.device_model, "Kobo_spaBW")
    T.ok(not msg.title:find("grd_", 1, true), "the device code is never shown")

    S.runScheduled() -- first poll: not approved yet
    T.eq(plugin:get("token"), nil)
    T.ok(msg._open, "still waiting")
    T.eq(S.scheduled[#S.scheduled].sec, 5, "polls again after the interval")
    mock("POST", "/__mock/device", { action = "approve" })
    S.runScheduled()
    T.ok(plugin:get("token"), "token stored")
    T.ok(not msg._open, "the connect screen is closed")
    T.contains(S.last("InfoMessage").text, "Connected to Graspium as f***@example.com")
    local _, after = count_requests("/device/token")
    T.eq(after.deviceRequests[#after.deviceRequests].status, "consumed")
    plugin:forgetToken()
end)

T.test("QR code: slow_down makes the reader poll less often; a refusal ends with a clear message", function()
    local msg = start_qr()
    mock("POST", "/__mock/device", { action = "slow_down" })
    S.runScheduled()
    T.eq(S.scheduled[#S.scheduled].sec, 10, "slowed to the interval the server asked for")
    mock("POST", "/__mock/device", { action = "deny" })
    S.runScheduled()
    T.eq(plugin:get("token"), nil)
    T.ok(not msg._open)
    T.contains(S.last("InfoMessage").text, "refused on your phone")
    local before = count_requests("/device/token")
    S.runScheduled()
    T.eq(count_requests("/device/token"), before, "no poll after the refusal")
end)

T.test("QR code: an expired request ends with a clear message", function()
    start_qr()
    mock("POST", "/__mock/device", { action = "expire" })
    S.runScheduled()
    T.contains(S.last("InfoMessage").text, "has expired")
    T.eq(plugin:get("token"), nil)
    local before = count_requests("/device/token")
    S.runScheduled()
    T.eq(count_requests("/device/token"), before, "no poll after the expiry")
end)

T.test("QR code: Cancel closes the screen and stops polling", function()
    local msg = start_qr()
    S.button(msg, "Cancel").callback()
    T.ok(not msg._open)
    local before = count_requests("/device/token")
    S.runScheduled()
    T.eq(count_requests("/device/token"), before)
    T.eq(plugin:get("token"), nil)
end)

-- The plugin download that arrives paired (0.4.0) -------------------------------------------------

local plugin_dir = tmpdir .. "/plugin-" .. tostring(os.time())
os.execute("mkdir -p '" .. plugin_dir .. "'")
local claim_path = plugin_dir .. "/graspium_claim.json"
local function claim_secret(n) return "grc_" .. string.rep(string.char(64 + n), 43) end
local function write_claim(claim, server)
    local f = assert(io.open(claim_path, "w"))
    f:write(json.encode({ version = 1, server = server or base, claim = claim, expires_at = "2099-01-01T00:00:00Z" }))
    f:close()
end
local function claim_file_exists()
    local f = io.open(claim_path, "rb")
    if f then f:close() return true end
    return false
end

T.test("paired download: the claim connects the reader at start with a network, then the file is gone", function()
    S.reset()
    mock("POST", "/__mock/claim", { claim = claim_secret(1) })
    write_claim(claim_secret(1))
    plugin.path = plugin_dir
    -- A fresh instance, as KOReader makes one at start: init finds the file and schedules the check.
    local fresh = Graspium:new{ ui = ui, view = view, dialog = ui, document = ui.document, path = plugin_dir }
    T.eq(S.scheduled[#S.scheduled].sec, 3)
    S.runScheduled()
    T.ok(fresh:get("token"), "token stored")
    T.ok(not claim_file_exists(), "the claim file is deleted after use")
    T.contains(S.last("InfoMessage").text, "Connected to Graspium as f***@example.com")
    local _, st = mock("GET", "/__mock/state")
    T.eq(st.claims[claim_secret(1)], "used")
    T.eq(plugin:get("paired_base_url"), base)
    plugin:forgetToken()
end)

T.test("paired download: an already used claim is deleted with a clear message, nothing connected", function()
    S.reset()
    write_claim(claim_secret(1))
    T.ok(plugin:checkClaim{ interactive = true })
    T.eq(plugin:get("token"), nil)
    T.ok(not claim_file_exists())
    T.contains(S.last("InfoMessage").text, "already used")
end)

T.test("paired download: an expired claim is deleted with a clear message", function()
    S.reset()
    mock("POST", "/__mock/claim", { claim = claim_secret(2), state = "expired" })
    write_claim(claim_secret(2))
    menu_items()[1].callback(nil) -- "Connect to Graspium…" uses the file first
    T.eq(plugin:get("token"), nil)
    T.ok(not claim_file_exists())
    T.contains(S.last("InfoMessage").text, "older than 7 days")
end)

T.test("paired download: offline or a server failure keeps the file for the next try", function()
    S.reset()
    mock("POST", "/__mock/claim", { claim = claim_secret(3) })
    write_claim(claim_secret(3))
    mock("POST", "/__mock/config", { claim_down = true })
    plugin:checkClaim{}
    T.eq(plugin:get("token"), nil)
    T.ok(claim_file_exists(), "kept after a 503")
    T.eq(S.last("InfoMessage"), nil, "silent when not started from the menu")
    mock("POST", "/__mock/config", { claim_down = false })
    S.online = false
    plugin:scheduleClaimCheck(0)
    S.runScheduled()
    T.ok(claim_file_exists(), "kept while offline")
    T.eq(S.scheduled[#S.scheduled].sec, 20, "looks again when Wi-Fi may be up")
    S.online = true
    S.runScheduled()
    T.ok(plugin:get("token"), "connected once online")
    T.ok(not claim_file_exists())
end)

T.test("paired download: a claim file while paired is removed unused; a malformed one is removed", function()
    mock("POST", "/__mock/claim", { claim = claim_secret(4) })
    write_claim(claim_secret(4))
    T.eq(plugin:checkClaim{}, false)
    T.ok(not claim_file_exists())
    local _, st = mock("GET", "/__mock/state")
    T.eq(st.claims[claim_secret(4)], "valid", "not used: it stays revocable in Settings")
    plugin:forgetToken()
    local f = io.open(claim_path, "w"); f:write("return os.execute('x')"); f:close()
    T.eq(plugin:checkClaim{}, false)
    T.ok(not claim_file_exists(), "never run as code, just removed")
end)

T.test("QR code: closed by KOReader itself, the screen stops polling", function()
    local msg = start_qr()
    msg:onCloseWidget()
    local before = count_requests("/device/token")
    S.runScheduled()
    T.eq(count_requests("/device/token"), before)
end)

T.test("paired download: a claim that keeps failing still leads to the QR code and the typed code", function()
    S.reset()
    mock("POST", "/__mock/claim", { claim = claim_secret(5) })
    write_claim(claim_secret(5))
    mock("POST", "/__mock/config", { claim_down = true })
    for round = 1, 2 do
        S.reset()
        menu_items()[1].callback(nil) -- "Connect to Graspium…" tries the file first
        T.eq(plugin:get("token"), nil)
        T.ok(claim_file_exists(), "kept for the next automatic try (round " .. round .. ")")
        local err = S.last("InfoMessage")
        T.contains(err.text, "Graspium had a problem answering")
        T.eq(S.last("ButtonDialog"), nil, "the error first, the connect screen after it")
        require("ui/uimanager"):close(err) -- tapping the error away
        local screen = S.last("ButtonDialog")
        T.ok(screen, "the connect screen follows the error")
        T.ok(screen.added and screen.added[1], "QR code shown")
        if round == 2 then
            S.button(screen, "Type a code from Graspium instead").callback()
            T.ok(S.last("InputDialog"), "the code dialog opens")
        else
            S.button(screen, "Cancel").callback()
        end
    end
    mock("POST", "/__mock/config", { claim_down = false })
    os.remove(claim_path)
end)

T.test("paired download: pairing another way removes a waiting claim file", function()
    S.reset()
    write_claim(claim_secret(6))
    plugin:finishPairing({ token = "grk_" .. string.rep("a", 40), account_label = "t", account_id = "acc" }, plugin:client())
    T.ok(not claim_file_exists(), "no claim left to reconnect the reader after a disconnect")
    plugin:forgetToken()
end)

T.done("plugin flow tests")
