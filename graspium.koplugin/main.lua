--[[
graspium.koplugin: Graspium on KOReader.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. This program is distributed in the hope
that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the LICENSE file in this folder.

What it does: pair the reader with a Graspium account (a QR code approved on the phone, a plugin
download that arrives paired, or a one-time code), and from then on, with no
further setup: download the user's Graspium books, keep the reading position in step both ways,
sync highlights both ways, and ask Graspium about the selected text or the book ("explain", "ask",
"the story so far") with the reading position as the spoiler boundary. A book Graspium does not
know is sent only after the user agrees (once per book, or "always").

Patterns taken from KOReader itself (AGPL-3.0, https://github.com/koreader/koreader; see NOTICE):
  - plugins/kosync.koplugin/main.lua: settings file, partial-MD5 fingerprint from doc_settings,
    position via ui.rolling/ui.paging getLastProgress/getLastPercent, NetworkMgr usage, pushing
    on close/suspend, the periodic push after page turns, moving with the GotoXPointer event.
  - plugins/qrclipboard.koplugin/main.lua: adding a button to the highlight dialog ("12_*").
  - frontend/ui/widget/qrwidget.lua: the QR code image (QRWidget, in KOReader since 2020.11), shown
    as the image of an InfoMessage.
  - frontend/apps/reader/modules/readerhighlight.lua saveHighlight: how a highlight item is built.
  - frontend/apps/reader/modules/readerbookmark.lua: AnnotationsModified event counts.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local T = require("ffi/util").template

local Api = require("graspium_api")
local Annotations = require("graspium_annotations")
local Bgjob = require("graspium_bgjob")
local Http = require("graspium_http")
local json = require("graspium_json")
local Library = require("graspium_library")
local Pairing = require("graspium_pairing")
local Panel = require("graspium_panel")
local Position = require("graspium_position")
local Retry = require("graspium_retry")
local Rich = require("graspium_rich")
local Waitanim = require("graspium_waitanim")
local Wifi = require("graspium_wifi")
local _ = require("graspium_l10n")

local VERSION = "0.7.0"
local SYNC_STATE_KEY = "graspium_sync"
local READY_POLL_SECONDS = 5
local READY_POLL_MAX = 72 -- 6 minutes
-- Downloads run again on wake / when online at most this often (a forced "Sync now" always runs).
local LIBRARY_INTERVAL_SECONDS = 10 * 60
-- A run downloads at most Library.MAX_PER_RUN books; while more wait, the next run follows this soon.
local LIBRARY_MORE_SECONDS = 3
local LIBRARY_LIMIT_WAIT_SECONDS = 60
-- Sidecars of the reading history read to learn which books are on the reader already.
local HISTORY_SCAN_MAX = 300
-- A new, changed or deleted highlight is sent this long after the last change (a burst is one request).
local HIGHLIGHT_PUSH_SECONDS = 3
-- The catch-up when the reader comes online (send what waits, pull the position, books) runs at
-- most this often.
local ONLINE_MIN_GAP_SECONDS = 20
-- Errors after which the catch-up on wake tries again (the network is not quite there yet).
local RETRY_ERRORS = { network = true, timeout = true, server = true, server_error = true, bad_response = true }

local Graspium = WidgetContainer:extend{
    name = "graspium",
    is_doc_only = false,
    settings_file = DataStorage:getSettingsDir() .. "/graspium.lua",
    -- Text searches per sync; the rest arrive with the next sync (last_sync is held back).
    max_locate_per_sync = 25,
}

-- A "please wait" message that can be replaced (for progress) and cancels the job when tapped.
local Wait = {}
Wait.__index = Wait

function Wait.new(text)
    local w = setmetatable({}, Wait)
    w:show(text)
    return w
end

function Wait:show(text)
    local old = self.widget
    self.text = text
    local widget = InfoMessage:new{ text = text, dismissable = true }
    widget.dismiss_callback = function()
        if self.widget == widget then self.widget = nil end
        if self.on_dismiss then self.on_dismiss() end
    end
    self.widget = widget
    UIManager:show(widget)
    if old then
        old.dismiss_callback = nil
        UIManager:close(old)
    end
    UIManager:forceRePaint()
end

function Wait:update(text)
    if text ~= self.text then self:show(text) end
end

function Wait:setDismissCallback(fn)
    self.on_dismiss = fn
end

function Wait:close()
    self.on_dismiss = nil
    if self.widget then
        local w = self.widget
        self.widget = nil
        w.dismiss_callback = nil
        UIManager:close(w)
    end
end

-- Lifecycle ---------------------------------------------------------------------------------------

function Graspium:init()
    if not Graspium.settings_obj then
        Graspium.settings_obj = LuaSettings:open(self.settings_file)
    end
    self.store = Graspium.settings_obj
    self.annotations_dirty = false
    self.pages_since_push = 0
    self.last_push_time = os.time()
    -- Like kosync's periodic push, an instance-specific task (main.lua:92-99): pushes the position
    -- 10 s after the last page turn once enough pages or minutes have passed, only when online.
    self.periodic_task = function()
        if self.ui.document and NetworkMgr:isOnline() then
            Trapper:wrap(function() self:pushPosition{} end)
        end
    end
    self.highlight_task = function() self:pushHighlightsNow() end
    self.wake_loop = Retry.new{ UIManager = UIManager, logger = logger }
    self.ui.menu:registerToMainMenu(self)
    if self.document and self.ui.highlight then
        self:addToHighlightDialog()
    end
    -- A plugin from a paired download connects itself on its first start with a network.
    if not self:isPaired() then self:scheduleClaimCheck(0) end
end

function Graspium:get(key, default)
    local v = self.store:readSetting(key)
    if v == nil then return default end
    return v
end

function Graspium:set(key, value)
    if value == nil then
        self.store:delSetting(key)
    else
        self.store:saveSetting(key, value)
    end
    self.store:flush()
end

function Graspium:isPaired()
    return self:get("token") ~= nil
end

function Graspium:forgetToken()
    self:set("token", nil)
    self:set("account_label", nil)
end

-- The defaults: books, position and highlights sync without being switched on; only sending a
-- book needs a yes.
function Graspium:autoSync()
    return self:get("auto_sync", true)
end

function Graspium:autoDownload()
    return self:get("auto_download", true)
end

function Graspium:wifiForSync()
    return self:get("wifi_on", true)
end

--- Whether KOReader's own progress sync keeps the position automatically. Then it carries the
-- position (to Graspium in server mode, or to the user's own sync server that Graspium reads in
-- client mode) and the plugin leaves positions alone, so the two never move the reader against
-- each other. Read from kosync's settings file
-- (plugins/kosync.koplugin/main.lua:26, :70-75), cached for a minute.
function Graspium:kosyncHandlesPosition()
    local now = os.time()
    if self._kosync_checked and now - self._kosync_checked < 60 then return self._kosync_auto end
    local ok, s = pcall(function()
        return LuaSettings:open(DataStorage:getSettingsDir() .. "/kosync.lua"):readSetting("settings")
    end)
    self._kosync_checked = now
    self._kosync_auto = ok and type(s) == "table" and s.auto_sync == true and s.userkey ~= nil and s.username ~= nil or false
    return self._kosync_auto
end

function Graspium:positionEnabled()
    return self:get("sync_position", true) and not self:kosyncHandlesPosition()
end

function Graspium:client()
    local base_url = Api.normalizeBaseUrl(self:get("base_url", Api.DEFAULT_BASE_URL))
    local token = self:get("token")
    -- A token belongs to the server it was paired with: never send it anywhere else, even when
    -- the settings file was changed by hand.
    local paired = self:get("paired_base_url")
    if token and paired and Api.normalizeBaseUrl(paired) ~= base_url then token = nil end
    return Api.new{
        base_url = base_url,
        token = token,
        transport = Http.transport,
        plugin_version = VERSION,
    }
end

function Graspium:touchSync()
    self:set("last_sync_at", os.time())
end

-- Messages ----------------------------------------------------------------------------------------

function Graspium:info(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

function Graspium:errorText(err)
    return Api.errorText(err, _)
end

--- Shows an error. A revoked token disconnects the reader so the menu offers pairing again.
function Graspium:showError(err)
    if type(err) == "table" and err.code == "cancelled" then
        Notification:notify(_("Cancelled"), Notification.SOURCE_ALWAYS_SHOW)
        return
    end
    if type(err) == "table" and err.code == "unauthorized" then
        self:forgetToken()
    end
    self:info(self:errorText(err))
end

-- Running requests ------------------------------------------------------------------------------

local function slim_headers(h)
    if type(h) ~= "table" then return {} end
    return {
        ["content-type"] = Api.header(h, "content-type"),
        ["retry-after"] = Api.header(h, "retry-after"),
    }
end

--- Sends `req` in a background subprocess and returns data or nil, err.
-- opts.wait: a Wait (tap to cancel), opts.timeouts: one of Http.TIMEOUTS, opts.timeout: hard
-- limit in seconds, opts.on_progress(sent, total) for uploads.
function Graspium:request(req, opts)
    opts = opts or {}
    req.timeouts = opts.timeouts or req.timeouts or Http.TIMEOUTS.default
    local hard_limit = opts.timeout or (req.timeouts.total + 15)
    local status, result = Bgjob.run(function(emit)
        if req.open_source then
            local last = -1
            req.on_sent = function(sent, total)
                local pct = total and total > 0 and math.floor(sent * 100 / total) or 0
                if pct >= last + 5 or sent == total then
                    last = pct
                    emit({ sent = sent, total = total })
                end
            end
        end
        local code, headers, body, err = Http.transport(req)
        return { code = code, headers = slim_headers(headers), body = body, err = err }
    end, {
        trap = opts.wait,
        timeout = hard_limit,
        on_progress = function(v)
            if opts.on_progress and type(v) == "table" then opts.on_progress(v.sent, v.total) end
        end,
    })
    if status == "cancelled" then return nil, { code = "cancelled" } end
    if status == "timeout" then return nil, Api.makeError("timeout") end
    if status ~= "done" or type(result) ~= "table" then
        logger.warn("graspium: background request failed:", result)
        return nil, Api.makeError("network")
    end
    -- Transport errors are LuaSocket/LuaSec sentences ("timeout", "certificate verify failed"),
    -- never a header or a body.
    if type(result.code) ~= "number" then logger.info("graspium: request failed:", result.err) end
    return Api.parseResponse(result.code, result.headers, result.body, result.err)
end

--- `inline`: right here with short timeouts (close, sleep: the UI must not go on meanwhile);
-- otherwise in a background job. A revoked token disconnects the reader either way.
function Graspium:send(req, inline)
    local data, err
    if inline then
        req.timeouts = Http.TIMEOUTS.quick
        data, err = Api.parseResponse(Http.transport(req))
    else
        data, err = self:request(req)
    end
    if not data and err and err.code == "unauthorized" then self:forgetToken() end
    return data, err
end

--- Runs fn inside a Trapper coroutine once the reader is online. When offline, KOReader asks to
-- turn Wi-Fi on (or does so) according to the user's own Wi-Fi setting, then runs fn.
function Graspium:online(fn)
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(fn)
    end)
end

-- The book and the position ---------------------------------------------------------------------

function Graspium:bookInfo()
    local doc = self.ui.document
    if not doc then return nil end
    local file = doc.file
    local fingerprint = self.ui.doc_settings and self.ui.doc_settings:readSetting("partial_md5_checksum")
    if not fingerprint and file then fingerprint = util.partialMD5(file) end
    local props = self.ui.doc_props or {}
    local _dir, filename = util.splitFilePathName(file or "")
    local suffix = util.getFileNameSuffix(file or "") or ""
    return {
        fingerprint = fingerprint,
        title = props.display_title or props.title,
        authors = props.authors,
        path = file,
        filename = filename,
        size = file and lfs.attributes(file, "size") or nil,
        is_epub = suffix:lower() == "epub",
    }
end

--- The reading position, sent as the spoiler boundary and as the reading position: the xpointer
-- of the top of the screen plus page/pages. The server ends the spoiler boundary at the end of the
-- screen (top word + one page of words), so a selection on the current screen is always inside it.
function Graspium:position()
    local ui = self.ui
    local pos = { page = ui:getCurrentPage(), pages = ui.document:getPageCount() }
    if ui.rolling then
        pos.xpointer = ui.rolling:getLastProgress()
        pos.percent = ui.rolling:getLastPercent()
    elseif ui.paging then
        pos.percent = ui.paging:getLastPercent()
    end
    if type(pos.percent) ~= "number" and pos.page and pos.pages and pos.pages > 0 then
        pos.percent = pos.page / pos.pages
    end
    if type(pos.percent) == "number" then
        pos.percent = math.max(0, math.min(1, pos.percent))
    end
    return pos
end

local function language_code()
    local lang = _.lang()
    if not lang or lang == "C" then return nil end
    return (lang:match("^(%a%a)") or lang):lower()
end

local function human_size(bytes)
    bytes = tonumber(bytes) or 0
    if bytes >= 1024 * 1024 then return string.format("%.1f MB", bytes / 1024 / 1024) end
    return string.format("%d KB", math.max(1, math.floor(bytes / 1024)))
end

-- Menu --------------------------------------------------------------------------------------------

function Graspium:addToMainMenu(menu_items)
    menu_items.graspium = {
        text = _("Graspium"),
        sorting_hint = "tools",
        sub_item_table_func = function() return self:menuItems() end,
    }
end

function Graspium:totalHighlights()
    local n = 0
    for _, c in pairs(self:get("hl_counts", {})) do n = n + (tonumber(c) or 0) end
    return n
end

--- "Last sync 14:05 · 12 books · 40 highlights" (today's syncs by time, older ones by date).
function Graspium:statusText()
    local last = self:get("last_sync_at")
    local when = _("never")
    if last then
        when = os.date("%Y-%m-%d", last) == os.date("%Y-%m-%d") and os.date("%H:%M", last) or os.date("%Y-%m-%d", last)
    end
    local total = self:get("library_count", 0)
    return T(_("Last sync %1 · %2 of %3 books on this reader · %4 highlights"), when,
        math.min(self:get("library_have", 0), total), total, self:totalHighlights())
end

function Graspium:menuItems()
    local items = {}
    local has_doc = self.ui.document ~= nil
    -- One entry that follows the pairing state, so the open menu stays right after pairing.
    table.insert(items, {
        text_func = function()
            if self:isPaired() then return T(_("Connected as %1"), self:get("account_label", "?")) end
            return _("Connect to Graspium…")
        end,
        keep_menu_open = true,
        callback = function(touchmenu)
            if self:isPaired() then
                self:showAccount()
            elseif not self:checkClaim{ interactive = true, touchmenu = touchmenu } then
                self:startQrPairing(touchmenu)
            end
        end,
    })
    table.insert(items, {
        text_func = function() return self:statusText() end,
        enabled_func = function() return self:isPaired() end,
        keep_menu_open = true,
        callback = function() self:showStatus() end,
        separator = true,
    })
    table.insert(items, {
        text = _("Ask about this book…"),
        enabled_func = function() return has_doc and self:isPaired() end,
        callback = function() self:askQuestionDialog(nil) end,
    })
    table.insert(items, {
        text = _("The story so far"),
        enabled_func = function() return has_doc and self:isPaired() end,
        callback = function() self:ask{ mode = "recap" } end,
    })
    table.insert(items, {
        text = _("Sync now"),
        help_text = _("Sends your reading position and highlights, moves to where you read in Graspium, and downloads your new Graspium books."),
        enabled_func = function() return self:isPaired() end,
        callback = function() self:syncAll() end,
        separator = true,
    })
    table.insert(items, {
        text = _("Settings"),
        sub_item_table_func = function() return self:settingsItems() end,
    })
    table.insert(items, {
        text = _("Disconnect"),
        enabled_func = function() return self:isPaired() end,
        keep_menu_open = true,
        callback = function(touchmenu) self:confirmDisconnect(touchmenu) end,
    })
    return items
end

local function toggle(self, key, default)
    return {
        checked_func = function() return self:get(key, default) end,
        callback = function() self:set(key, not self:get(key, default)) end,
    }
end

local function with(t, extra)
    for k, v in pairs(extra) do t[k] = v end
    return t
end

function Graspium:settingsItems()
    return {
        with(toggle(self, "auto_download", true), {
            text = _("Download my Graspium books automatically"),
            help_text = _("New books in your Graspium library are downloaded into the download folder when the reader is online. Books you delete in Graspium stay on the reader."),
        }),
        {
            text_func = function() return T(_("Download folder: %1"), self:downloadDir()) end,
            keep_menu_open = true,
            callback = function(touchmenu) self:showFolderDialog(touchmenu) end,
        },
        with(toggle(self, "sync_position", true), {
            text = _("Sync reading position"),
            help_text = _("Sends your position when you close the book, before sleep and while you read, and moves to where you read in Graspium when you open the book or wake the reader. When KOReader's own progress sync runs automatically, it carries the position instead."),
        }),
        with(toggle(self, "ask_before_jump", false), {
            text = _("Ask before jumping"),
            help_text = _("Ask before moving to a later page you read in Graspium. Off: move there and show a short message; KOReader's “Go back to previous location” returns."),
        }),
        with(toggle(self, "auto_sync", true), {
            text = _("Sync highlights automatically"),
            help_text = _("On opening a book, a few seconds after you make, change or delete a highlight or note, on closing the book and before sleep."),
        }),
        with(toggle(self, "wifi_on", true), {
            text = _("Turn Wi-Fi on to sync"),
            help_text = _("When you close a book or the reader goes to sleep while Wi-Fi is off and there is something to send, turn Wi-Fi on for a few seconds, send it, and turn Wi-Fi off again."),
        }),
        with(toggle(self, "always_send", false), {
            text = _("Always send books I open"),
            help_text = _("Off: the first time you open a book Graspium does not have, the plugin asks before sending it. On: such books are sent without asking."),
            separator = true,
        }),
        {
            text = _("Server address…"),
            keep_menu_open = true,
            callback = function() self:showServerDialog() end,
        },
        {
            text = _("What is sent to Graspium"),
            keep_menu_open = true,
            callback = function() self:showPrivacy() end,
        },
    }
end

function Graspium:showStatus()
    local lines = { self:statusText() }
    if self:kosyncHandlesPosition() then
        table.insert(lines, _("Reading position: KOReader's progress sync"))
    elseif self:get("sync_position", true) then
        table.insert(lines, _("Reading position: Graspium plugin"))
    else
        table.insert(lines, _("Reading position: off"))
    end
    table.insert(lines, T(_("Download folder: %1"), self:downloadDir()))
    local pending = 0
    for _k in pairs(self:get("pending", {})) do pending = pending + 1 end
    if pending > 0 then table.insert(lines, T(_("Waiting to be sent: %1 book(s)"), pending)) end
    self:info(table.concat(lines, "\n"))
end

-- Pairing ----------------------------------------------------------------------------------------

--- Model and name the reader reports when it pairs ("Kobo_spaBW" -> "Kobo spaBW").
local function reader_identity()
    local model = Device.model or "KOReader"
    return (model:gsub("_", " ")), model
end

--- The code typed on the reader (from graspium.com > Settings > KOReader): reached from the connect
-- screen, for a reader whose owner has no phone at hand.
function Graspium:showPairDialog(touchmenu)
    local dialog
    dialog = InputDialog:new{
        title = _("Connect to Graspium"),
        description = _("Open graspium.com > Settings > KOReader on your phone or computer.\nType the 8-character code shown there:"),
        input_hint = "K7M2Q9XA",
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Connect"),
                is_enter_default = true,
                callback = function()
                    local code = Api.normalizeCode(dialog:getInputText())
                    if not code then
                        self:info(_("That does not look like a Graspium code. It has 8 letters and digits, for example K7M2Q9XA."))
                        return
                    end
                    UIManager:close(dialog)
                    self:pair(code, touchmenu)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Graspium:pair(code, touchmenu)
    self:online(function()
        local wait = Wait.new(_("Connecting…"))
        local client = self:client()
        client.token = nil
        local name, model = reader_identity()
        local data, err = self:request(client:pairRequest(code, name, model), { wait = wait })
        wait:close()
        if not data then return self:showError(err) end
        self:finishPairing(data, client, touchmenu)
    end)
end

--- Every pairing path ends here with the server's answer { token, account_label, account_id }:
-- keep the token for the server that issued it, and start syncing right away.
function Graspium:finishPairing(data, client, touchmenu)
    if type(data) ~= "table" or type(data.token) ~= "string" or data.token == "" then
        return self:showError(Api.makeError("bad_response"))
    end
    self:set("token", data.token)
    self:set("account_label", type(data.account_label) == "string" and data.account_label or "?")
    -- Kept after a disconnect on purpose: pairing with another account later is what resets
    -- each book's highlight sync state (Annotations.forAccount).
    if type(data.account_id) == "string" and data.account_id ~= "" then self:set("account_id", data.account_id) end
    self:set("paired_base_url", client.base_url)
    -- A claim file from a paired download has no use once the reader is connected, by whichever
    -- way: left behind, it would reconnect the reader on its own after a later disconnect.
    os.remove(self:claimPath())
    if touchmenu then touchmenu:updateItems() end
    self:info(T(_("Connected to Graspium as %1"), self:get("account_label")))
    self:touchSync()
    -- Nothing else to set up: the open book and the library sync now.
    if self.ui.document then self:onlineBookOpen() end
    self:syncLibrary{}
end

--- The QR code of the approval link, centred over `width`, or nil where it cannot be drawn (an
-- old KOReader without QRWidget, or a failed encode): the link and the code are in the text either way.
local function qr_widget(text, width)
    local ok, widget = pcall(function()
        local CenterContainer = require("ui/widget/container/centercontainer")
        local Geom = require("ui/geometry")
        local QRWidget = require("ui/widget/qrwidget")
        -- A third of the screen's height at most, so the text and the buttons fit below it.
        local size = math.min(Device.screen:scaleBySize(260), width, math.floor(Device.screen:getHeight() * 0.3))
        local qr = QRWidget:new{ text = text, width = size, height = size }
        if not qr.image then return nil end
        -- not_focusable: on a reader with keys the focus belongs on the buttons.
        return CenterContainer:new{ dimen = Geom:new{ w = width, h = size }, not_focusable = true, qr }
    end)
    if ok then return widget end
end

--- "Connect to Graspium…" opens this directly, with nothing to choose first: ask Graspium for a
-- request, show its QR code and short code on one screen, and poll until the owner approves or
-- refuses on the phone, the request expires, or the user presses Cancel. The device code (the
-- secret polled with) is never shown or logged.
function Graspium:startQrPairing(touchmenu)
    self:online(function()
        local wait = Wait.new(_("Connecting…"))
        local client = self:client()
        client.token = nil
        local name, model = reader_identity()
        local data, err = self:request(client:deviceCodeRequest(name, model, language_code()), { wait = wait })
        wait:close()
        if not data then return self:showError(err) end
        local start = Pairing.checkStart(data)
        if not start then return self:showError(Api.makeError("bad_response")) end
        self:showQrPrompt(start, client, touchmenu)
    end)
end

--- The connect screen: QR code, link and short code, and it stays until the reader is connected,
-- the request ends, or a button is pressed (a tap beside it does not close it).
function Graspium:showQrPrompt(start, client, touchmenu)
    if self._qr_flow then self._qr_flow.active = false end
    local flow = { active = true, interval = start.interval, deadline = os.time() + start.expires_in }
    self._qr_flow = flow
    local dialog
    local function finish()
        flow.active = false
        UIManager:close(dialog)
    end
    dialog = ButtonDialog:new{
        title = T(_("Connect to Graspium\n\nScan this QR code with your phone and approve the reader there.\n\nNo camera? Open %1 and enter this code:\n%2\n\nThe code works for 10 minutes."),
            Pairing.displayUri(start.verification_uri), start.user_code),
        title_align = "center",
        -- Upright, a tap beside the screen does not close it. Turned sideways the buttons may
        -- not fit under the text and the QR code, so a tap beside it stays the way out.
        dismissable = Device.screen:getWidth() > Device.screen:getHeight(),
        buttons = {
            {{ text = _("Type a code from Graspium instead"), callback = function()
                finish()
                self:showPairDialog(touchmenu)
            end }},
            {{ text = _("Cancel"), callback = finish }},
        },
    }
    -- ButtonDialog:addWidget is in KOReader since 2023; without it the link and the code still show.
    if dialog.addWidget and dialog.getAddedWidgetAvailableWidth then
        local qr = qr_widget(start.verification_uri_complete, dialog:getAddedWidgetAvailableWidth())
        if qr then dialog:addWidget(qr) end
    end
    -- Closed by KOReader itself (leaving the reader, a restart): stop asking.
    local on_close = dialog.onCloseWidget
    dialog.onCloseWidget = function(this, ...)
        flow.active = false
        if on_close then return on_close(this, ...) end
    end
    UIManager:show(dialog)

    local poll
    poll = function()
        if not flow.active then return end
        Trapper:wrap(function()
            local data, err = self:request(client:deviceTokenRequest(start.device_code), { timeouts = Http.TIMEOUTS.quick })
            if not flow.active then return end
            local action, arg = Pairing.pollStep(flow, data, err, os.time())
            if action == "token" then
                finish()
                self:finishPairing(data, client, touchmenu)
            elseif action == "wait" then
                UIManager:scheduleIn(arg, poll)
            else
                finish()
                self:showError(arg)
            end
        end)
    end
    UIManager:scheduleIn(flow.interval, poll)
end

--- Where a paired download keeps its claim: next to main.lua (KOReader sets `self.path` to the
-- plugin's folder).
function Graspium:claimPath()
    return (self.path or ".") .. "/" .. Pairing.CLAIM_FILE
end

local CLAIM_CHECKS = 6 -- at 3 s, then every 20 s: Wi-Fi on a Kobo takes a while after start

--- Looks for a claim file while the reader is not paired: right away when online, else again a
-- few times while Wi-Fi comes up. Only the newest plugin instance does it (a reader and the file
-- browser each make one).
function Graspium:scheduleClaimCheck(tries)
    if tries >= CLAIM_CHECKS or self:isPaired() or not Pairing.hasClaim(self:claimPath()) then return end
    Graspium._claim_owner = self
    UIManager:scheduleIn(tries == 0 and 3 or 20, function()
        if Graspium._claim_owner ~= self or self:isPaired() then return end
        if NetworkMgr:isOnline() then
            self:checkClaim{}
        else
            self:scheduleClaimCheck(tries + 1)
        end
    end)
end

--- Uses the claim file if there is one. Returns true when a claim is being used (or waits for
-- Wi-Fi), false when there is none. opts.interactive: started from the menu (asks for Wi-Fi, shows
-- a wait message and every error); otherwise silent on a network failure.
function Graspium:checkClaim(opts)
    opts = opts or {}
    if Graspium._claim_busy then return true end
    local path = self:claimPath()
    local claim, why = Pairing.readClaim(path, json.decode)
    if not claim then
        if why == "malformed" then
            os.remove(path)
            logger.warn("graspium: the claim file could not be read and was removed")
        end
        return false
    end
    if self:isPaired() then
        -- Connected already (by a code, or by this file earlier): the claim is not needed.
        os.remove(path)
        return false
    end
    if opts.interactive then
        self:online(function() self:redeemClaim(claim, path, opts) end)
    else
        Trapper:wrap(function() self:redeemClaim(claim, path, opts) end)
    end
    return true
end

function Graspium:redeemClaim(claim, path, opts)
    if Graspium._claim_busy or self:isPaired() then return end
    Graspium._claim_busy = true
    local base = Api.normalizeBaseUrl(claim.server)
    local client = Api.new{ base_url = base, transport = Http.transport, plugin_version = VERSION }
    local name, model = reader_identity()
    local wait = opts.interactive and Wait.new(_("Connecting…")) or nil
    local ok, data, err = pcall(function()
        return self:request(client:claimRequest(claim.claim, name, model), { wait = wait })
    end)
    if wait then wait:close() end
    Graspium._claim_busy = false
    if not ok then
        logger.warn("graspium: using the claim failed")
        if opts.interactive then self:startQrPairing(opts.touchmenu) end
        return
    end
    local outcome = Pairing.claimOutcome(data, err)
    if outcome == "paired" then
        -- Used once, gone: a copy of the zip left on the reader cannot connect anything again.
        os.remove(path)
        self:set("base_url", base ~= Api.DEFAULT_BASE_URL and base or nil)
        self:finishPairing(data, client, opts.touchmenu)
    elseif outcome == "drop" then
        os.remove(path)
        self:showError(err)
    elseif opts.interactive then
        -- The claim stays for the next automatic try, but a claim that keeps failing (no
        -- network, a server error, a limit) must not hide the QR code and the typed code.
        self:showClaimRetryError(err, opts.touchmenu)
    end
end

--- The error of a claim that will be tried again, then the connect screen once it is closed.
function Graspium:showClaimRetryError(err, touchmenu)
    if type(err) == "table" and err.code == "cancelled" then
        return self:showError(err)
    end
    local message = InfoMessage:new{ text = self:errorText(err) }
    message.dismiss_callback = function() self:startQrPairing(touchmenu) end
    UIManager:show(message)
end

function Graspium:showAccount()
    self:online(function()
        local wait = Wait.new(_("Connecting…"))
        local data, err = self:request(self:client():meRequest(), { wait = wait })
        wait:close()
        if not data then return self:showError(err) end
        if type(data.account_label) == "string" then self:set("account_label", data.account_label) end
        if type(data.account_id) == "string" and data.account_id ~= "" then self:set("account_id", data.account_id) end
        local left = data.asks_left_today
        if type(left) ~= "number" then left = _("unlimited") end
        self:info(T(_("Account: %1\nPlan: %2\nQuestions left today: %3"),
            self:get("account_label", "?"), type(data.plan) == "string" and data.plan or "?", left))
    end)
end

function Graspium:confirmDisconnect(touchmenu)
    UIManager:show(ConfirmBox:new{
        text = _("Disconnect this reader from Graspium?"),
        ok_text = _("Disconnect"),
        ok_callback = function()
            local client = self:client()
            -- Forget the token locally in any case; tell the server when we can (best effort).
            self:forgetToken()
            os.remove(self:claimPath()) -- a disconnect must stick: no waiting claim reconnects it
            if touchmenu then touchmenu:updateItems() end
            if NetworkMgr:isOnline() and client.token then
                Trapper:wrap(function()
                    self:request(client:unpairRequest())
                end)
            end
            self:info(_("Disconnected from Graspium"), 3)
        end,
    })
end

function Graspium:showServerDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Server address"),
        description = _("Leave this at https://graspium.com unless you test a development server."),
        input = self:get("base_url", Api.DEFAULT_BASE_URL),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    local url = Api.normalizeBaseUrl(dialog:getInputText())
                    UIManager:close(dialog)
                    if url == self:get("base_url", Api.DEFAULT_BASE_URL) then return end
                    self:set("base_url", url ~= Api.DEFAULT_BASE_URL and url or nil)
                    if self:isPaired() then
                        -- A token belongs to one server.
                        self:forgetToken()
                        self:info(_("Server address changed. Connect again with a new code."))
                    end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Graspium:showFolderDialog(touchmenu)
    local dialog
    dialog = InputDialog:new{
        title = _("Download folder"),
        description = _("Your Graspium books are downloaded into this folder. Books already there stay where they are."),
        input = self:downloadDir(),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    local dir = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", ""):gsub("/+$", "")
                    UIManager:close(dialog)
                    if dir == "" then
                        self:set("download_dir", nil)
                    elseif dir:sub(1, 1) ~= "/" then
                        return self:info(_("Please type a full path that starts with /"))
                    else
                        self:set("download_dir", dir)
                    end
                    if touchmenu then touchmenu:updateItems() end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Graspium:showPrivacy()
    UIManager:show(TextViewer:new{
        title = _("What is sent to Graspium"),
        text = _([[While the reader is connected, this plugin talks only to the server address in its settings (https://graspium.com unless you changed it), over https with a checked certificate, and sends:

- Pairing: the code you typed, the reader model (for example "Kobo_spaBW") and the plugin version.
- Every request: the pairing token, and KOReader's standard User-Agent (KOReader version, reader model, OS).
- For the book you open: its fingerprint (KOReader's partial MD5, the same value KOReader's progress sync uses), and your position (percent, page, page count, position marker; for a position sent later, how many seconds ago you were there).
- Asking: the selected text and/or your typed question, the mode, and the UI language.
- Highlight sync: for each highlight in the book its text, note, chapter, position markers, page, colour and dates, plus which ones you deleted.
- Sending a book: the unchanged EPUB file with its title, authors and file size, only after you agreed (for this book, or "Always send books I open").

Downloading your Graspium books sends nothing but the request. Nothing else: no reading statistics, no other files. Opening a book while connected always sends its fingerprint, so the plugin knows whether Graspium has it; every other automatic part can be turned off in Graspium > Settings.]]),
    })
end

-- The highlight dialog ---------------------------------------------------------------------------

function Graspium:addToHighlightDialog()
    -- "12_search" is the last item of the dialog; "12_graspium" sorts just before it.
    self.ui.highlight:addToHighlightDialog("12_graspium", function(this)
        return {
            text = _("Ask Graspium"),
            callback = function()
                if not self:isPaired() then
                    this:onClose()
                    self:requireReady() -- says how to connect
                    return
                end
                this:highlightFromHoldPos()
                local st = this.selected_text
                if not (st and st.text and st.pos0 and st.pos1) then return end
                local selection = {
                    text = util.cleanupSelectedText(st.text),
                    pos0 = util.tableDeepCopy(st.pos0),
                    pos1 = util.tableDeepCopy(st.pos1),
                    pboxes = st.pboxes and util.tableDeepCopy(st.pboxes),
                    ext = st.ext and util.tableDeepCopy(st.ext),
                    screen_box = self:selectionScreenBox(this, st),
                }
                this:onClose()
                self:showSelectionActions(selection)
            end,
        }
    end)
end

--- Where the selection is on the screen ({top, bottom} in pixels), so the answer panel can avoid
-- covering it. The boxes as ReaderHighlight:lookupDict hands them to the dictionary popup.
function Graspium:selectionScreenBox(this, st)
    local ok, span = pcall(function()
        local boxes = st.sboxes or st.pboxes
        if not boxes then return nil end
        local screen = {}
        for i, box in ipairs(boxes) do
            screen[i] = this.view and this.view.pageToScreenTransform
                and this.view:pageToScreenTransform(type(st.pos0) == "table" and st.pos0.page or nil, box) or box
        end
        return Rich.boxSpan(screen)
    end)
    if ok then return span end
    return nil
end

function Graspium:showSelectionActions(selection)
    local dialog
    local preview = selection.text
    if #preview > 120 then
        -- Cut by bytes, then drop a possibly cut UTF-8 character at the end.
        preview = preview:sub(1, 117):gsub("[\192-\255][\128-\191]*$", "") .. "…"
    end
    dialog = ButtonDialog:new{
        title = "“" .. preview .. "”",
        buttons = {
            {{
                text = _("Explain this"),
                callback = function()
                    UIManager:close(dialog)
                    self:ask{ mode = "explain", selection = selection }
                end,
            }},
            {{
                text = _("Ask a question…"),
                callback = function()
                    UIManager:close(dialog)
                    self:askQuestionDialog(selection)
                end,
            }},
            {{
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            }},
        },
    }
    UIManager:show(dialog)
end

function Graspium:askQuestionDialog(selection)
    if not self:requireReady() then return end
    local dialog
    dialog = InputDialog:new{
        title = selection and _("Your question about the selected text") or _("Your question about this book"),
        allow_newline = false,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Ask"),
                is_enter_default = true,
                callback = function()
                    local q = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                    if q == "" then
                        self:info(_("Please type a question"), 2)
                        return
                    end
                    UIManager:close(dialog)
                    self:ask{ mode = "ask", selection = selection, question = q }
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Asking -------------------------------------------------------------------------------------------

function Graspium:requireReady()
    if not self:isPaired() then
        self:info(_("Connect this reader to Graspium first: Graspium > Connect to Graspium…"))
        return false
    end
    if not self.ui.document then
        self:info(_("Open a book first"))
        return false
    end
    return true
end

--- q = { mode, selection = {text,pos0,pos1,...} or nil, question = string or nil }
function Graspium:ask(q)
    if not self:requireReady() then return end
    local book = self:bookInfo()
    q.position = self:position()
    self:online(function() self:runAsk(q, book) end)
end

-- Errors after which asking the same question again can work.
local ASK_RETRY = { network = true, timeout = true, server = true, server_error = true, bad_response = true, answer_failed = true, rate_limited = true }

local function answer_title(q)
    if q.mode == "recap" then return _("The story so far") end
    if q.mode == "explain" then return _("Graspium explains") end
    return _("Graspium answers")
end

--- The answer panel of this question: closes (and cancels) the one of an earlier question first.
function Graspium:openAnswerPanel(q)
    self:closeAnswerPanel()
    local box = q.selection and q.selection.screen_box
    local screen_h = Device.screen and Device.screen.getHeight and Device.screen:getHeight() or nil
    -- The recap is read in one go, not beside the book: it may take more of the screen.
    local ratio = q.mode == "recap" and 0.7 or 0.5
    local panel
    panel = Panel:new{
        title = Rich.panelTitle(q, answer_title(q)),
        height_ratio = ratio,
        position = Rich.placement(box, screen_h, screen_h and screen_h * ratio or nil),
        ui = self.ui,
        on_close = function(p) if self.answer_panel == p then self.answer_panel = nil end end,
    }
    self.answer_panel = panel
    return panel
end

function Graspium:closeAnswerPanel()
    local panel = self.answer_panel
    self.answer_panel = nil
    if panel then panel:cancel() end
end

-- Runs inside the Trapper coroutine. The question runs in a background job while the panel shows
-- the waiting state: the book underneath stays usable, Cancel stops the job.
function Graspium:runAsk(q, book)
    local panel = self:openAnswerPanel(q)
    panel:setWaiting(_("Graspium is thinking…"), _("Still working…"), self:waitFrames(book))
    panel:show()
    local client = self:client()
    local data, err = self:request(client:askRequest{
        fingerprint = book.fingerprint,
        position = q.position,
        mode = q.mode,
        selection = q.selection and q.selection.text or nil,
        question = q.question,
        language = language_code(),
        format = "rich",
    }, { wait = panel, timeouts = Http.TIMEOUTS.ask })
    if data then
        -- After the answer is on the screen, never before it: nothing cached yet, or an animation
        -- being made (Waitanim.needsCheck), so the next question can show it.
        UIManager:scheduleIn(2, function() self:prefetchWaitAnimation(book) end)
        if type(data.answer) ~= "string" or data.answer:match("^%s*$") then
            return self:showPanelMessage(panel, _("Graspium sent an empty answer."), q, book, true)
        end
        return self:showAnswer(q, data, panel)
    end
    if err.code == "cancelled" then
        -- The reader tapped Cancel, asked something else, or closed the book: nothing to say.
        panel:close()
        return
    end
    if err.code == "book_unknown" then
        panel:close()
        return self:offerUpload(book, q)
    end
    if err.code == "book_not_ready" then
        panel:close()
        if self:waitUntilReady(book, q.position) then return self:runAsk(q, book) end
        return
    end
    if err.code == "unauthorized" then self:forgetToken() end
    self:showPanelMessage(panel, self:errorText(err), q, book, ASK_RETRY[err.code])
end

--- A message in the panel. With `can_retry` (an error worth another try) it offers "Try again",
-- which asks the same question again: a question typed on the reader's keyboard is not lost.
function Graspium:showPanelMessage(panel, text, q, book, can_retry)
    if panel.closed then return self:info(text) end
    local buttons = {}
    if can_retry and q and book then
        table.insert(buttons, {
            text = _("Try again"),
            callback = function()
                panel:close()
                self:online(function() self:runAsk(q, book) end)
            end,
        })
    end
    table.insert(buttons, { text = _("Close"), callback = function() panel:close() end })
    panel:showMessage(answer_title(q), text, buttons)
end

function Graspium:showAnswer(q, data, panel)
    if not panel or panel.closed then
        panel = self:openAnswerPanel(q)
        panel:show()
    end
    local close = { text = _("Close"), callback = function() panel:close() end }
    local buttons = { close }
    if q.selection and q.mode ~= "recap" then
        buttons = {
            {
                text = _("Save as note"),
                callback = function()
                    -- The answer stays open; the button says it is done.
                    if self:saveAsNote(q, data.answer) then
                        panel:setButtons({ { text = _("Saved ✓"), enabled = false }, close })
                    end
                end,
            },
            close,
        }
    end
    local plain = data.answer
    if q.mode == "ask" and q.question then
        plain = _("Question") .. ": " .. q.question .. "\n\n" .. plain
    end
    local label = type(data.position_page_label) == "string" and data.position_page_label ~= "" and data.position_page_label or nil
    if label then plain = plain .. "\n\n(" .. label .. ")" end
    panel:showAnswer(Rich.panelTitle(q, answer_title(q)), label, Rich.body(q, data), plain, buttons)
end

-- Save as note -----------------------------------------------------------------------------------

local function same_position(item, sel, rolling)
    if rolling then
        return item.pos0 == sel.pos0 and item.pos1 == sel.pos1
    end
    return type(item.pos0) == "table" and type(sel.pos0) == "table"
        and item.pos0.page == sel.pos0.page
        and item.pos0.x == sel.pos0.x and item.pos0.y == sel.pos0.y
        and item.pos1.x == sel.pos1.x and item.pos1.y == sel.pos1.y
end

--- Creates the highlight on the selection (or reuses the one already there) and puts the answer
-- in its note. Mirrors ReaderHighlight:saveHighlight + ReaderBookmark:setBookmarkNote.
function Graspium:saveAsNote(q, answer)
    local sel = q.selection
    local ui = self.ui
    if not (sel and ui.annotation and ui.document) then
        return self:info(_("The selection is gone, so the note could not be saved."))
    end
    local note = answer
    if q.mode == "ask" and q.question then
        note = q.question .. "\n\n" .. answer
    end
    local annotations = ui.annotation.annotations
    local rolling = ui.rolling ~= nil
    local index
    for i, item in ipairs(annotations) do
        if item.drawer and same_position(item, sel, rolling) then
            index = i
            break
        end
    end
    if index then
        local item = annotations[index]
        local had_note = item.note ~= nil
        item.note = had_note and (item.note .. "\n\n" .. note) or note
        if ui.paging then ui.highlight:writePdfAnnotation("content", item, item.note) end
        if had_note then
            ui:handleEvent(Event:new("AnnotationsModified", { item }))
        else
            ui:handleEvent(Event:new("AnnotationsModified", { item, nb_highlights_added = -1, nb_notes_added = 1 }))
        end
    else
        local pg_or_xp = rolling and sel.pos0 or sel.pos0.page
        local item = {
            page = rolling and sel.pos0 or sel.pos0.page,
            pos0 = sel.pos0,
            pos1 = sel.pos1,
            text = sel.text,
            drawer = self.view.highlight.saved_drawer,
            color = self.view.highlight.saved_color,
            note = note,
            chapter = ui.toc:getTocTitleByPage(pg_or_xp),
        }
        if ui.paging then
            item.pboxes = sel.pboxes
            item.ext = sel.ext
            ui.highlight:writePdfAnnotation("save", item)
            ui.highlight:writePdfAnnotation("content", item, note)
        end
        local new_index = ui.annotation:addItem(item)
        ui:handleEvent(Event:new("AnnotationsModified", { item, nb_notes_added = 1, index_modified = new_index }))
    end
    UIManager:setDirty(self.dialog, "ui")
    return true
end

-- Sending a book Graspium does not know -------------------------------------------------------

function Graspium:offerUpload(book, q)
    if not book.is_epub or not book.size then
        return self:info(_("Graspium does not have this book yet, and the reader can only send EPUB files. Add the book on graspium.com, then ask again."))
    end
    if book.size > Api.MAX_UPLOAD_BYTES then
        return self:info(T(_("Graspium does not have this book yet, and the file (%1) is larger than the reader can send (30 MB at most). Add the book on graspium.com, then ask again."),
            human_size(book.size)))
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("Graspium does not have “%1” yet.\n\nSend this book to Graspium? The unchanged file (%2) is uploaded to your Graspium library, then your question is answered."),
            book.title or book.filename or "?", human_size(book.size)),
        ok_text = _("Send book"),
        ok_callback = function()
            self:online(function()
                local uploaded = self:runUpload(book)
                if not uploaded then return end
                -- The server may have prepared the book already.
                if uploaded.ready == true or self:waitUntilReady(book, q.position) then
                    self:runAsk(q, book)
                end
            end)
        end,
    })
end

--- On opening a book Graspium does not know: ask once per book whether to send it (a sideloaded
-- library is never uploaded without a yes), or send it at once when the user chose "Always send
-- books I open".
function Graspium:offerUploadOnOpen(book)
    if not (book and book.fingerprint and book.is_epub and book.size and book.size <= Api.MAX_UPLOAD_BYTES) then return end
    if self:get("always_send", false) then
        return self:runUpload(book, { quiet = true })
    end
    local declined = self:get("declined", {})
    if declined[book.fingerprint] then return end
    local send = function()
        self:online(function()
            if self:runUpload(book) and self.ui.document and self:bookInfo().fingerprint == book.fingerprint then
                self:pushPosition{ force = true }
                if self:autoSync() then self:runSync{} end
            end
        end)
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("Graspium does not have “%1” yet.\n\nSend this book (%2) to your Graspium library? Then you can ask about it, and your reading position and highlights sync with Graspium."),
            book.title or book.filename or "?", human_size(book.size)),
        ok_text = _("Send book"),
        cancel_text = _("Not this book"),
        ok_callback = send,
        cancel_callback = function()
            declined[book.fingerprint] = true
            self:set("declined", declined)
        end,
        other_buttons_first = true,
        other_buttons = {{
            {
                text = _("Always send books I open"),
                callback = function()
                    self:set("always_send", true)
                    send()
                end,
            },
        }},
    })
end

-- Runs inside the Trapper coroutine. Returns the server's reply ({ book_id, ready }) or nil.
-- opts.quiet: no progress message and no error popup (an automatic upload).
function Graspium:runUpload(book, opts)
    opts = opts or {}
    local wait = not opts.quiet and Wait.new(T(_("Sending the book to Graspium… %1 %\n\nTap to cancel."), 0)) or nil
    local shown = 0
    local data, err = self:request(self:client():uploadRequest(book), {
        wait = wait,
        timeouts = Http.TIMEOUTS.upload,
        on_progress = function(sent, total)
            if not wait then return end
            local pct = total and total > 0 and math.floor(sent * 100 / total) or 0
            -- Repaint at most every 10 % (e-ink refreshes are slow and visible).
            if pct >= shown + 10 or (pct == 100 and shown ~= 100) then
                shown = pct - pct % 10
                wait:update(T(_("Sending the book to Graspium… %1 %\n\nTap to cancel."), shown))
            end
        end,
    })
    if wait then wait:close() end
    if not data then
        if opts.quiet then
            logger.info("graspium: automatic upload failed:", err and err.code)
            if err and err.code == "unauthorized" then self:forgetToken() end
        else
            self:showError(err)
        end
        return nil
    end
    if opts.quiet then
        Notification:notify(T(_("Sent “%1” to Graspium"), book.title or book.filename or "?"), Notification.SOURCE_ALWAYS_SHOW)
    end
    self:touchSync()
    return data
end

-- Runs inside the Trapper coroutine. Polls /book/resolve until Graspium has prepared the book.
function Graspium:waitUntilReady(book, position)
    local wait = Wait.new(T(_("Graspium is reading “%1”…\n\nThis can take a few minutes. Tap to stop waiting."),
        book.title or book.filename or "?"))
    local client = self:client()
    for _attempt = 1, READY_POLL_MAX do
        local data, err = self:request(client:resolveRequest(book, position), { wait = wait })
        if not data then
            wait:close()
            self:showError(err)
            return false
        end
        if data.known and data.ready then
            wait:close()
            return true
        end
        if not Bgjob.sleep(READY_POLL_SECONDS, wait) then
            wait:close()
            self:showError({ code = "cancelled" })
            return false
        end
    end
    wait:close()
    self:info(_("Graspium is still preparing this book. Ask again in a few minutes."))
    return false
end

-- Reading position ------------------------------------------------------------------------------

function Graspium:positionState(fingerprint)
    return (self:get("positions", {}))[fingerprint] or {}
end

function Graspium:rememberPosition(fingerprint, data, pushed_xp)
    local all = self:get("positions", {})
    all[fingerprint] = Position.remember(all[fingerprint], data, pushed_xp)
    self:set("positions", all)
end

--- Sends the open book's position (PUT /position) when it changed since the last push.
-- Returns the server's status ("moved", "unchanged", …), "same" when nothing changed here,
-- "unknown" for a book Graspium does not hold, or nil, err.
function Graspium:pushPosition(opts)
    opts = opts or {}
    if not (self.ui.document and self:isPaired() and self:positionEnabled()) then return nil end
    local book = self:bookInfo()
    if not (book and book.fingerprint) then return nil end
    local pos = self:position()
    if not Position.shouldPush(self:positionState(book.fingerprint), pos.xpointer, opts.force) then return "same" end
    self.last_push_time = os.time()
    self.pages_since_push = 0
    local data, err = self:send(self:client():positionPutRequest(book.fingerprint, pos), opts.inline)
    if not data then
        logger.info("graspium: position push failed:", err and err.code)
        return nil, err
    end
    self:touchSync()
    if data.known == false then return "unknown" end
    self:rememberPosition(book.fingerprint, data, pos.xpointer)
    return data.status
end

function Graspium:jumpTo(fingerprint, remote, remote_page)
    local ui = self.ui
    -- KOReader's "Go back to previous location" (readerlink.lua:471-476) returns to this page.
    if ui.link and ui.link.addCurrentLocationToStack then ui.link:addCurrentLocationToStack() end
    -- How kosync moves the reader (kosync.koplugin/main.lua syncToProgress):
    ui:handleEvent(Event:new("GotoXPointer", remote.xpointer))
    self.last_turn = nil
    self.pages_since_push = 0
    self:rememberPosition(fingerprint, remote, nil)
    Notification:notify(T(_("Moved to page %1, where you read in Graspium"), remote_page), Notification.SOURCE_ALWAYS_SHOW)
end

--- Fetches Graspium's position of the open book and moves there when it is newer and further
-- (Position.decidePull). Returns true/false (Graspium knows the book or not) and what happened,
-- or nil, err. With "Ask before jumping" on it asks instead of moving.
function Graspium:pullPosition(opts)
    opts = opts or {}
    local book = self:bookInfo()
    if not (book and book.fingerprint) then return nil end
    local data, err = self:send(self:client():positionGetRequest(book.fingerprint), opts.inline)
    if not data then return nil, err end
    self:touchSync()
    if data.known == false then return false, "unknown" end
    local doc = self.ui.document
    if not (doc and self:positionEnabled()) then return true, "off" end
    -- Graspium's positions are EPUB xpointers; a PDF keeps KOReader's own page.
    if not self.ui.rolling then return true, "not_reflowable" end
    if self:bookInfo().fingerprint ~= book.fingerprint then return true, "closed" end
    local remote = type(data.position) == "table" and data.position or nil
    local remote_page
    if remote and type(remote.xpointer) == "string" and doc:isXPointerInDocument(remote.xpointer) then
        remote_page = doc:getPageFromXPointer(remote.xpointer)
    end
    local action, reason = Position.decidePull{
        remote = remote,
        state = self:positionState(book.fingerprint),
        remote_page = remote_page,
        local_page = self.ui:getCurrentPage(),
        last_turn = self.last_turn,
    }
    if action ~= "jump" then return true, reason end
    if self:get("ask_before_jump", false) then
        UIManager:show(ConfirmBox:new{
            text = T(_("You read further in Graspium: page %1 of %2.\n\nGo there?"), remote_page, doc:getPageCount()),
            ok_text = _("Go there"),
            cancel_text = _("Stay here"),
            ok_callback = function()
                if self.ui.document == doc then self:jumpTo(book.fingerprint, remote, remote_page) end
            end,
            cancel_callback = function() self:rememberPosition(book.fingerprint, remote, nil) end,
        })
        return true, "asked", remote_page
    end
    self:jumpTo(book.fingerprint, remote, remote_page)
    return true, "moved", remote_page
end

-- Things to send that wait for the network ------------------------------------------------------

--- Notes what the open book still has to send (position changed since the last push, highlights
-- changed), keyed by fingerprint in the plugin's settings, so it survives closing the book, the
-- reader going to sleep and a restart. Returns true when something waits.
-- opts.highlights_only: leave the position out (a highlight was just made).
function Graspium:queuePending(opts)
    opts = opts or {}
    if not (self:isPaired() and self.ui.document) then return false end
    local book = self:bookInfo()
    if not (book and book.fingerprint) then return false end
    local pending = self:get("pending", {})
    local entry = pending[book.fingerprint] or {}
    entry.path, entry.title = book.path, book.title
    if self:positionEnabled() and not opts.highlights_only then
        local pos = self:position()
        if Position.shouldPush(self:positionState(book.fingerprint), pos.xpointer) then
            entry.position = pos
            -- When the reader was there: a push sent later says how long ago (PUT /position age_s),
            -- so a later read in Graspium wins over it.
            entry.queued_at = tonumber(self.last_turn) or os.time()
        end
    end
    if self:autoSync() and self.annotations_dirty then entry.highlights = true end
    if entry.position or entry.highlights then
        pending[book.fingerprint] = entry
        self:set("pending", pending)
        return true
    end
    return false
end

function Graspium:hasPending()
    return next(self:get("pending", {})) ~= nil
end

--- Pushes the highlights of a book that is not open, from its metadata file (KOReader keeps the
-- annotations there, readerannotation.lua:251), and stores the sync state back. Push only: what
-- Graspium has for the book is applied the next time it is opened.
function Graspium:pushClosedHighlights(path, fingerprint, inline)
    local ok, DocSettings = pcall(require, "docsettings")
    if not ok then return true end
    local ds = DocSettings:open(path)
    local annotations = ds:readSetting("annotations")
    if type(annotations) ~= "table" then return true end
    local state = Annotations.forAccount(ds:readSetting(SYNC_STATE_KEY), self:get("account_id"))
    local list = Annotations.buildPush(annotations, state, {})
    local data, err = self:send(self:client():syncRequest(fingerprint, list, state.last_sync), inline)
    if not data then
        logger.info("graspium: highlight push of a closed book failed:", err and err.code)
        return err and err.code == "book_unknown"
    end
    local reset
    state, reset = Annotations.forBook(state, data.book_id)
    if not reset then Annotations.commitPush(state, list, nil) end
    ds:saveSetting(SYNC_STATE_KEY, state)
    ds:flush()
    self:touchSync()
    return true
end

--- Sends everything that waits. `deadline` (os.time) stops before a request that would start
-- after it (sleep is ~15 s away). Returns how many books were sent completely.
function Graspium:drainPending(inline, deadline)
    if not self:isPaired() then return 0 end
    local pending = self:get("pending", {})
    local done = 0
    for fp, entry in pairs(pending) do
        if deadline and os.time() >= deadline then break end
        if entry.position then
            local age = tonumber(entry.queued_at) and math.max(0, os.time() - tonumber(entry.queued_at)) or nil
            local data, err = self:send(self:client():positionPutRequest(fp, entry.position, age), inline)
            if data then
                if data.known ~= false then self:rememberPosition(fp, data, entry.position.xpointer) end
                entry.position = nil
                self:touchSync()
            elseif err and err.code == "unauthorized" then
                return done
            elseif err and (err.code == "bad_request" or err.code == "book_unknown") then
                entry.position = nil
            end
        end
        if entry.highlights and not (deadline and os.time() >= deadline) then
            local open = self.ui.document and self:bookInfo()
            if open and open.fingerprint == fp then
                self:runSync{ inline = inline, push_only = true }
                if not self.annotations_dirty then entry.highlights = nil end
            elseif entry.path and self:pushClosedHighlights(entry.path, fp, inline) then
                entry.highlights = nil
            end
        end
        if not entry.position and not entry.highlights then
            pending[fp] = nil
            done = done + 1
        end
    end
    self:set("pending", pending)
    return done
end

function Graspium:wifiEnv()
    return {
        NetworkMgr = NetworkMgr,
        UIManager = UIManager,
        Device = Device,
        logger = logger,
        backoff_until = self:get("wifi_backoff_until"),
        set_backoff = function(t) self:set("wifi_backoff_until", t) end,
    }
end

--- Closing a book or going to sleep: send what changed. Online: now, inline (like kosync's push
-- on close). Offline with "Turn Wi-Fi on to sync": Wi-Fi up for at most a few seconds, send, Wi-Fi
-- back off (graspium_wifi.lua). Otherwise it waits in the queue until the reader is online.
function Graspium:leaveBook()
    if not self:isPaired() then return end
    local ok, err = pcall(function()
        self:noticeSilentEdits()
        self:queuePending()
        if not self:hasPending() then return end
        if NetworkMgr:isOnline() then
            self:drainPending(true, os.time() + Wifi.DEADLINE_SECONDS)
        elseif self:wifiForSync() then
            Wifi.run(self:wifiEnv(), function(deadline) self:drainPending(true, deadline) end)
        end
    end)
    if not ok then logger.warn("graspium: sending on close/sleep failed:", err) end
end

-- The book's wait animation (0.6.0) ------------------------------------------------------------

function Graspium:waitAnimCache()
    if not self.wait_cache then
        self.wait_cache = Waitanim.new{
            root = DataStorage:getDataDir() .. "/cache/graspium/wait",
            json = json,
            makePath = util.makePath,
            logger = logger,
        }
    end
    return self.wait_cache
end

--- The open book's cached animation as PNG paths in loop order, or nil (the dot).
function Graspium:waitFrames(book)
    if not (book and book.fingerprint) then return nil end
    local ok, frames = pcall(function() return self:waitAnimCache():frames(book.fingerprint) end)
    if not ok then
        logger.warn("graspium: wait animation cache not readable:", frames)
        return nil
    end
    return frames
end

--- Asks the server for the book's animation in the background when it is due
-- (Waitanim.needsCheck): when a book opens and after an answer. Only when paired and already
-- online: it never asks for Wi-Fi, never delays a question (its own coroutine and subprocess),
-- and every failure is only logged.
function Graspium:prefetchWaitAnimation(book)
    if not (book and book.fingerprint and self:isPaired()) then return end
    local key = book.fingerprint
    self.wait_fetching = self.wait_fetching or {}
    if self.wait_fetching[key] then return end
    local cache = self:waitAnimCache()
    local ok_meta, meta = pcall(cache.readMeta, cache, key)
    if not ok_meta then meta = nil end
    local now = os.time()
    if not Waitanim.needsCheck(meta, now) then return end
    -- Last, because it can be a blocking name lookup: only when a fetch is actually due.
    if not NetworkMgr:isOnline() then return end
    self.wait_fetching[key] = true
    Trapper:wrap(function()
        local ok, err = pcall(function()
            local have = cache:frames(key) and meta and meta.version or nil
            local data, req_err = self:request(self:client():waitAnimationRequest(key, have), { timeouts = Http.TIMEOUTS.default })
            if not data then
                logger.info("graspium: wait animation not fetched:", req_err and req_err.code)
                return
            end
            if data.ready == true and data.unchanged == true then
                cache:touch(key, "ready", os.time())
            elseif data.ready == true then
                local frames, why = Waitanim.validate(data)
                if not frames then
                    logger.warn("graspium: wait animation refused:", why)
                    return
                end
                if not cache:store(key, data.version, frames, os.time()) then
                    logger.warn("graspium: wait animation not written")
                end
            else
                local status = type(data.status) == "string" and data.status or "none"
                -- No animation for this book (any more): the dot. Pending or capped: keep what is cached.
                cache:touch(key, status, os.time(), status == "none" or status == "skipped")
            end
        end)
        self.wait_fetching[key] = nil
        if not ok then logger.warn("graspium: wait animation fetch failed:", err) end
    end)
end

-- Books, automatically --------------------------------------------------------------------------

function Graspium:downloadDir()
    local dir = self:get("download_dir")
    if dir then return dir end
    local ok, fmu = pcall(require, "apps/filemanager/filemanagerutil")
    local home = ok and fmu.getHomeFolder and fmu.getHomeFolder() or Device.home_dir or "."
    return home .. "/Graspium"
end

function Graspium:rememberSeen(fingerprint)
    if type(fingerprint) ~= "string" then return end
    local seen = self:get("seen", {})
    if seen[fingerprint] then return end
    seen[fingerprint] = true
    self:set("seen", seen)
end

--- Fingerprints of books on this reader: the ones opened while the plugin ran, the ones it
-- downloaded, and those in KOReader's reading history (each book's metadata keeps its partial MD5,
-- readerui.lua:497-501).
function Graspium:knownFingerprints()
    local set = {}
    for fp in pairs(self:get("seen", {})) do set[fp:lower()] = true end
    for _, entry in pairs(self:get("downloaded", {})) do
        if type(entry) == "table" and type(entry.fp) == "string" then set[entry.fp:lower()] = true end
    end
    local ok_h, ReadHistory = pcall(require, "readhistory")
    local ok_d, DocSettings = pcall(require, "docsettings")
    if ok_h and ok_d and type(ReadHistory) == "table" and type(ReadHistory.hist) == "table" then
        for i, item in ipairs(ReadHistory.hist) do
            if i > HISTORY_SCAN_MAX then break end
            if type(item) == "table" and item.file and DocSettings:hasSidecarFile(item.file) then
                local fp = DocSettings:open(item.file):readSetting("partial_md5_checksum")
                if type(fp) == "string" then set[fp:lower()] = true end
            end
        end
    end
    return set
end

--- Downloads the user's Graspium books this reader does not have yet. Runs in a Trapper coroutine.
-- opts.force: also when automatic downloads are off or ran a moment ago (Sync now).
-- Returns { downloaded, failed, have, capped, no_space, error } or nil when it did not run.
function Graspium:syncLibrary(opts)
    opts = opts or {}
    if not self:isPaired() then return nil end
    if not opts.force then
        if not self:autoDownload() then return nil end
        if os.time() - self:get("library_synced_at", 0) < LIBRARY_INTERVAL_SECONDS then return nil end
    end
    if Graspium.library_running then return nil end
    Graspium.library_running = true
    local ok, res = pcall(self._syncLibrary, self)
    Graspium.library_running = false
    if not ok then
        logger.warn("graspium: library download failed:", res)
        return { downloaded = 0, failed = 1, have = 0, capped = 0, no_space = 0 }
    end
    -- More books than one run takes (a first sync of a big library): the next batch follows by
    -- itself, until all are here, one fails for a network reason, or a run brings nothing.
    res.more_coming = false
    if res.error and res.error.code == "rate_limited" then
        -- The server's download limit per minute: go on once it allows more.
        res.more_coming = true
        self:continueLibrary(math.max(tonumber(res.error.retry_after) or 0, LIBRARY_LIMIT_WAIT_SECONDS))
    elseif res.capped > 0 and res.downloaded > 0 and not res.error then
        res.more_coming = true
        self:continueLibrary()
    end
    return res
end

--- The next batch, `delay` seconds from now. The reader going to sleep ends the chain (the flag is
-- on the class: the instance that started it may be the file manager's, gone since).
function Graspium:continueLibrary(delay)
    if Graspium.library_more then return end
    Graspium.library_more = true
    UIManager:scheduleIn(delay or LIBRARY_MORE_SECONDS, function()
        Graspium.library_more = false
        if Graspium.asleep or not self:isPaired() or not self:networkReady() then return end
        Trapper:wrap(function() self:syncLibrary{ force = true } end)
    end)
end

function Graspium:_syncLibrary()
    local client = self:client()
    local data, err = self:send(client:libraryRequest())
    if not data then return { downloaded = 0, failed = 0, have = 0, capped = 0, no_space = 0, error = err } end
    self:set("library_synced_at", os.time())
    self:set("library_count", tonumber(data.total) or #(data.books or {}))
    self:touchSync()
    local dir = self:downloadDir()
    if lfs.attributes(dir, "mode") ~= "directory" then util.makePath(dir) end
    local downloaded = self:get("downloaded", {})
    local usage = util.diskUsage and util.diskUsage(dir) or {}
    local plan, adopt, counts = Library.plan(data.books or {}, {
        dir = dir,
        have_fp = self:knownFingerprints(),
        downloaded = downloaded,
        exists = function(p) return lfs.attributes(p, "size") end,
        fingerprint_of = function(p) return util.partialMD5(p) end,
        free_bytes = usage.available,
    })
    for _, a in ipairs(adopt) do downloaded[a.book.id] = { path = a.path, fp = a.book.fingerprint } end
    local result = { downloaded = 0, failed = 0, have = counts.have, capped = counts.capped, no_space = counts.no_space }
    for _, item in ipairs(plan) do
        if not self:isPaired() then break end
        local req = client:fileRequest(item.book.id, item.path)
        local now_free = util.diskUsage and (util.diskUsage(dir) or {}).available or usage.available
        req.max_bytes = Library.downloadCap(item.book, now_free)
        local got, derr = self:request(req, { timeouts = Http.TIMEOUTS.download })
        if got and lfs.attributes(item.path, "mode") == "file" then
            local fp = util.partialMD5(item.path)
            if item.book.fingerprint and fp ~= item.book.fingerprint then
                logger.warn("graspium: downloaded file's fingerprint differs from Graspium's:", item.book.id)
            end
            downloaded[item.book.id] = { path = item.path, fp = fp }
            self:set("downloaded", downloaded)
            result.downloaded = result.downloaded + 1
        else
            result.failed = result.failed + 1
            logger.info("graspium: download failed:", derr and derr.code)
            -- The per-minute download limit ends the batch (it goes on a minute later). A longer
            -- wait is one classic's fair-use limit: that book failed, the others still download.
            local short_limit = derr and derr.code == "rate_limited" and (tonumber(derr.retry_after) or 60) <= LIBRARY_LIMIT_WAIT_SECONDS
            if derr and (derr.code == "unauthorized" or derr.code == "network" or derr.code == "timeout" or derr.code == "cancelled" or short_limit) then
                result.error = derr
                break
            end
        end
    end
    self:set("downloaded", downloaded)
    self:set("library_have", result.have + result.downloaded)
    if result.downloaded > 0 and result.capped > 0 and not result.error then
        Notification:notify(T(_("%1 new book(s) from Graspium, %2 more are coming"), result.downloaded, result.capped), Notification.SOURCE_ALWAYS_SHOW)
    elseif result.downloaded > 0 then
        Notification:notify(T(_("%1 new book(s) from Graspium in %2"), result.downloaded, dir), Notification.SOURCE_ALWAYS_SHOW)
    end
    return result
end

-- Highlight sync ----------------------------------------------------------------------------------

function Graspium:loadSyncState()
    -- A book's sync state belongs to the account it was made with; another account starts over.
    return Annotations.forAccount(self.ui.doc_settings:readSetting(SYNC_STATE_KEY), self:get("account_id"))
end

function Graspium:saveSyncState(state)
    self.ui.doc_settings:saveSetting(SYNC_STATE_KEY, state)
end

--- Highlights of the open book only, with progress and a summary (part of Sync now; kept on its
-- own for the tests and for a future gesture action).
function Graspium:syncHighlights()
    if not self:requireReady() then return end
    self:online(function() self:runSync{ interactive = true, force = true } end)
end

--- Sync now: everything, with one summary at the end.
function Graspium:syncAll()
    if not self:isPaired() then
        return self:info(_("Connect this reader to Graspium first: Graspium > Connect to Graspium…"))
    end
    self:online(function()
        local wait = Wait.new(_("Syncing with Graspium…"))
        local lines = {}
        self:drainPending(false)
        if self.ui.document then
            local book = self:bookInfo()
            if not self:positionEnabled() then
                table.insert(lines, self:kosyncHandlesPosition() and _("Reading position: KOReader's progress sync") or _("Reading position: off"))
            else
                local pushed = self:pushPosition{ force = true }
                local known, what, page = self:pullPosition{}
                if known == false or pushed == "unknown" then
                    table.insert(lines, _("Graspium does not have this book yet"))
                elseif what == "moved" then
                    table.insert(lines, T(_("Reading position: moved to page %1, where you read in Graspium"), page))
                elseif known == nil and not pushed then
                    table.insert(lines, _("Reading position: could not be synced"))
                else
                    table.insert(lines, _("Reading position: up to date"))
                end
            end
            if book and book.fingerprint then
                local hl = self:runSync{ collect = true, force = true }
                if type(hl) == "table" then for _, l in ipairs(hl) do table.insert(lines, l) end end
            end
        end
        local lib = self:syncLibrary{ force = true }
        if lib then
            if lib.error and lib.error.code ~= "rate_limited" then
                table.insert(lines, T(_("Books: %1"), self:errorText(lib.error)))
            else
                table.insert(lines, T(_("Books: %1 downloaded, %2 already on this reader"), lib.downloaded, lib.have))
                if lib.capped > 0 and lib.more_coming then
                    table.insert(lines, T(_("%1 more book(s) are downloading in the background."), lib.capped))
                elseif lib.capped > 0 then
                    table.insert(lines, T(_("%1 more book(s) follow with the next sync."), lib.capped))
                end
                if lib.no_space > 0 then table.insert(lines, T(_("%1 book(s) not downloaded: not enough free space."), lib.no_space)) end
            end
        end
        wait:close()
        if not self:isPaired() then return self:showError(Api.makeError("unauthorized")) end
        self:info(table.concat(lines, "\n\n"))
    end)
end

--- Pushes this book's highlights and (unless push_only) applies what Graspium sends back.
-- opts.interactive: show progress and a summary. opts.collect: return the summary lines instead.
-- opts.inline: run in this process (close/suspend). Must run in a Trapper coroutine unless opts.inline.
function Graspium:runSync(opts)
    if opts.push_only then return self:_runSync(opts) end
    -- Two syncs that both apply Graspium's list (the automatic one on opening the book and a
    -- tap on "Sync now") would both place the same Graspium highlight: one at a time.
    if self.sync_running then
        if opts.interactive then self:info(_("A highlight sync is already running. Try again in a moment.")) end
        if opts.collect then return { _("A highlight sync is already running. Try again in a moment.") } end
        return
    end
    self.sync_running = true
    local ok, res = pcall(self._runSync, self, opts)
    self.sync_running = false
    if not ok then error(res, 0) end
    return res
end

function Graspium:_runSync(opts)
    local book = self:bookInfo()
    if not (book and book.fingerprint and self.ui.annotation) then return end
    local state = self:loadSyncState()
    local list, stats = Annotations.buildPush(self.ui.annotation.annotations, state, { force = opts.force })
    local pushed_sig = Annotations.signature(self.ui.annotation.annotations)
    local client = self:client()
    local req = client:syncRequest(book.fingerprint, list, state.last_sync)

    local data, err
    if opts.inline then
        req.timeouts = Http.TIMEOUTS.quick
        data, err = Api.parseResponse(Http.transport(req))
    else
        local wait = opts.interactive and Wait.new(_("Syncing highlights…\n\nTap to cancel.")) or nil
        data, err = self:request(req, { wait = wait })
        if wait then wait:close() end
    end
    if not data then
        if opts.interactive then self:showError(err) end
        if err and err.code == "unauthorized" and not opts.interactive then self:forgetToken() end
        logger.info("graspium: highlight sync failed:", err and err.code)
        if opts.collect then
            if err and err.code == "book_unknown" then return {} end
            return { T(_("Highlights: %1"), self:errorText(err)) }
        end
        return
    end
    if not (self.ui.document and self.ui.annotation) then
        -- The book was closed while a background sync was running; the next sync catches up.
        return
    end
    -- The book was deleted in Graspium and added again: the server_ids we sent name rows of the
    -- old book and came back as deletions. Ignore this reply, forget the ids, sync once more.
    local reset
    state, reset = Annotations.forBook(state, data.book_id)
    if reset then
        self:saveSyncState(state)
        if opts.after_book_reset then return end
        local again = {}
        for k, v in pairs(opts) do again[k] = v end
        again.after_book_reset = true
        return self:_runSync(again)
    end

    -- When we do not apply the server's list (push only), do not move last_sync forward, or the
    -- next full sync would never receive those changes.
    local previous_sync = state.last_sync
    local sync_time = (not opts.push_only) and type(data.sync_time) == "string" and data.sync_time or nil
    Annotations.commitPush(state, list, sync_time)
    -- A highlight made while the request ran was not in it: it stays to be sent.
    self.pushed_sig = pushed_sig
    self.annotations_dirty = Annotations.signature(self.ui.annotation.annotations) ~= pushed_sig
    local counts = self:get("hl_counts", {})
    counts[book.fingerprint] = stats.live
    self:set("hl_counts", counts)
    self:touchSync()

    local applied = { added = 0, deleted = 0, notes = 0, not_found = 0, skipped = 0, capped = 0 }
    if not opts.push_only and type(data.server_highlights) == "table" then
        -- Graspium sends a highlight only once (changed since last_sync). Until every one it sent
        -- is placed, last_sync stays where it was, so the rest come again with the next sync:
        -- the ones over the per-sync search cap, or all of them when the book is closed meanwhile
        -- (the search yields; the state saved up to then is what the reader keeps).
        state.last_sync = previous_sync
        self:saveSyncState(state)
        applied = self:applyServerHighlights(data.server_highlights, state)
        if not applied then return end -- the book was closed while placing highlights
        if applied.capped == 0 then state.last_sync = sync_time or previous_sync end
    end
    self:saveSyncState(state)

    if opts.interactive or opts.collect then
        local lines = { T(_("Highlights synced.\nSent: %1\nDeleted on Graspium: %2\nReceived from Graspium: %3"),
            stats.live, stats.deleted, applied.added + applied.notes + applied.deleted) }
        if applied.not_found + applied.skipped > 0 then
            table.insert(lines, T(_("Skipped %1 highlight(s) from Graspium: the text could not be found in this book."),
                applied.not_found + applied.skipped))
        end
        if applied.capped > 0 then
            table.insert(lines, T(_("%1 more highlight(s) from Graspium follow with the next sync."), applied.capped))
        end
        if stats.skipped > 0 then
            table.insert(lines, T(_("PDF highlights are not synced yet (%1 skipped)."), stats.skipped))
        end
        if opts.collect then return lines end
        self:info(table.concat(lines, "\n\n"))
    elseif applied.added + applied.notes + applied.deleted > 0 then
        Notification:notify(T(_("Graspium updated %1 highlight(s)."), applied.added + applied.notes + applied.deleted),
            Notification.SOURCE_ALWAYS_SHOW)
    end
end

--- crengine's findAllText walks the whole book and can take seconds on an e-reader, which is why
-- KOReader's own search runs it in a subprocess (ReaderSearch:findAllText). Same here: inside a
-- coroutine the search runs in a background job and the reader stays responsive.
local function find_all(doc, pattern, max_hits)
    local status, hits = Bgjob.run(function()
        return doc:findAllText(pattern, true, 1, max_hits, false)
    end, { timeout = 60 })
    if status ~= "done" or type(hits) ~= "table" then return nil end
    return hits
end

--- Finds `text` in the book. With `near` (the xpointer of the paragraph Graspium names), the first
-- hit at or after that paragraph wins, so a phrase that occurs twice lands in the right place.
-- Returns pos0, pos1 xpointers or nil. May yield (see find_all): the caller re-checks the book.
function Graspium:locateText(text, near)
    local doc = self.ui.document
    if not (self.ui.rolling and doc.findAllText) then return nil end
    local prefix, suffix = Annotations.searchPatterns(text)
    if not prefix or prefix == "" then return nil end
    local hits = find_all(doc, prefix, 50)
    if self.ui.document ~= doc or type(hits) ~= "table" or not hits[1] then return nil end
    local hit = hits[1]
    if near and doc:isXPointerInDocument(near) then
        for _, h in ipairs(hits) do
            if doc:compareXPointers(near, h.start) ~= -1 then
                hit = h
                break
            end
        end
    end
    local start_xp, end_xp = hit.start, hit["end"]
    if suffix then
        local tails = find_all(doc, suffix, 20)
        if self.ui.document ~= doc or type(tails) ~= "table" then return nil end
        end_xp = nil
        for _, t in ipairs(tails) do
            if doc:compareXPointers(start_xp, t["end"]) == 1 then
                end_xp = t["end"]
                break
            end
        end
    end
    if not (start_xp and end_xp) then return nil end
    return start_xp, end_xp
end

function Graspium:applyServerHighlights(server_highlights, state)
    local ui = self.ui
    local doc = ui.document
    local counts = { added = 0, deleted = 0, notes = 0, not_found = 0, skipped = 0, capped = 0 }
    local annotations = ui.annotation.annotations
    local actions = Annotations.planApply(server_highlights, annotations, state)
    local taken = {}
    for _, item in ipairs(annotations) do
        if item.datetime then taken[item.datetime] = true end
    end
    local defaults = { drawer = self.view.highlight.saved_drawer, color = self.view.highlight.saved_color }
    local located = 0

    local function add(hl, pos0, pos1, server_id)
        if not (doc:isXPointerInDocument(pos0) and doc:isXPointerInDocument(pos1)) then
            counts.not_found = counts.not_found + 1
            return
        end
        local item = Annotations.serverToItem(hl, pos0, pos1, defaults, taken)
        item.chapter = item.chapter or ui.toc:getTocTitleByPage(pos0)
        local index = ui.annotation:addItem(item)
        if item.note then
            ui:handleEvent(Event:new("AnnotationsModified", { item, nb_notes_added = 1, index_modified = index }))
        else
            ui:handleEvent(Event:new("AnnotationsModified", { item, nb_highlights_added = 1, index_modified = index }))
        end
        Annotations.rememberApplied(state, item, server_id)
        counts.added = counts.added + 1
    end

    for _, a in ipairs(actions) do
        if a.kind == "delete" then
            ui.bookmark:removeItemByIndex(a.index)
            -- Graspium deleted it: forget it, so the next push sends no tombstone back.
            state.known[a.client_id] = nil
            state.server[a.client_id] = nil
            counts.deleted = counts.deleted + 1
        elseif a.kind == "update" then
            local item = annotations[a.index]
            local had_note = item.note ~= nil
            item.note = a.note
            item.color = a.color or item.color
            local evt = { item }
            if had_note and not a.note then
                evt.nb_highlights_added, evt.nb_notes_added = 1, -1
            elseif not had_note and a.note then
                evt.nb_highlights_added, evt.nb_notes_added = -1, 1
            end
            ui:handleEvent(Event:new("AnnotationsModified", evt))
            counts.notes = counts.notes + 1
        elseif a.kind == "add" then
            if ui.rolling then
                add(a.hl, a.hl.pos0, a.hl.pos1, a.server_id)
            else
                counts.skipped = counts.skipped + 1
            end
        elseif a.kind == "locate" then
            if state.unplaced[a.server_id] then
                -- Searched for in an earlier sync and not found: not searched again.
                counts.not_found = counts.not_found + 1
            elseif located >= self.max_locate_per_sync then
                counts.capped = counts.capped + 1
            else
                located = located + 1
                -- The search yields: what is placed so far must be in the saved state if the
                -- book is closed meanwhile (KOReader flushes the book's settings on close).
                self:saveSyncState(state)
                local pos0, pos1 = self:locateText(a.hl.text, a.near)
                if self.ui.document ~= doc or not self.ui.annotation then
                    return nil
                end
                if pos0 then
                    add(a.hl, pos0, pos1, a.server_id)
                else
                    state.unplaced[a.server_id] = true
                    counts.not_found = counts.not_found + 1
                end
            end
        else
            counts.skipped = counts.skipped + 1
        end
    end
    if counts.added + counts.deleted + counts.notes > 0 then
        UIManager:setDirty(self.dialog, "ui")
    end
    return counts
end

-- Automatic sync ---------------------------------------------------------------------------------

function Graspium:onAnnotationsModified()
    self.annotations_dirty = true
    self:pushHighlightsSoon()
end

--- A highlight or note was made, changed or deleted: send it HIGHLIGHT_PUSH_SECONDS after the
-- last change, so a burst of changes is one request.
function Graspium:pushHighlightsSoon()
    if self.suspending or not (self:isPaired() and self:autoSync() and self.ui.document) then return end
    UIManager:unschedule(self.highlight_task)
    UIManager:scheduleIn(HIGHLIGHT_PUSH_SECONDS, self.highlight_task)
end

--- Queues the changed highlights (on disk, like on close, so they survive being offline and a
-- restart) and sends them now when the network works. Offline they wait for the next sync: no
-- Wi-Fi dialog, no message.
function Graspium:pushHighlightsNow()
    if self.suspending or not (self.annotations_dirty and self:isPaired() and self:autoSync() and self.ui.document) then return end
    if self.sync_running or self.highlight_push_running then
        -- A sync is under way and may have been built before this change: try again after it.
        return self:pushHighlightsSoon()
    end
    self:queuePending{ highlights_only = true }
    if not self:networkReady() then return end
    self.highlight_push_running = true
    Trapper:wrap(function()
        local ok, err = pcall(self.drainPending, self, false)
        self.highlight_push_running = false
        if not ok then logger.warn("graspium: highlight push failed:", err) end
    end)
end

--- KOReader changes a note's text, or the highlighted text, without an AnnotationsModified event
-- (readerbookmark.lua setBookmarkNote, setHighlightedText only set datetime_updated). Noticed by
-- the highlights' signature on the next page turn, and before close or sleep.
function Graspium:noticeSilentEdits()
    if self.annotations_dirty or not (self.ui.annotation and self.pushed_sig) then return false end
    if Annotations.signature(self.ui.annotation.annotations) == self.pushed_sig then return false end
    self.annotations_dirty = true
    return true
end

--- A book was opened and the reader is online: send what waits, learn whether Graspium has the
-- book, move to Graspium's position if it is newer and further, sync highlights; offer to send a
-- book Graspium does not have. Runs in a Trapper coroutine.
function Graspium:onlineBookOpen()
    if not (self:isPaired() and self.ui.document) then return end
    local book = self:bookInfo()
    self:drainPending(false)
    local known = self:pullPosition{}
    if not self.ui.document or self:bookInfo().fingerprint ~= book.fingerprint then return end
    if known == false then
        return self:offerUploadOnOpen(book)
    end
    if known and self:autoSync() then self:runSync{} end
end

function Graspium:onReaderReady()
    if self.ui.annotation then self.pushed_sig = Annotations.signature(self.ui.annotation.annotations) end
    if not (self:isPaired() and self.ui.document) then return end
    local book = self:bookInfo()
    if book then self:rememberSeen(book.fingerprint) end
    self.last_page = self.ui:getCurrentPage()
    self.last_turn = nil
    self.pages_since_push = 0
    self.last_push_time = os.time()
    UIManager:scheduleIn(3, function()
        if self.ui.document and NetworkMgr:isOnline() then
            Trapper:wrap(function() self:onlineBookOpen() end)
        end
    end)
    -- The book's wait animation, apart from the catch-up so neither waits for the other.
    UIManager:scheduleIn(5, function()
        local open = self.ui.document and self:bookInfo()
        if book and open and open.fingerprint == book.fingerprint then self:prefetchWaitAnimation(book) end
    end)
end

function Graspium:onPageUpdate(page)
    if page == nil or page == self.last_page then return end
    self.last_page = page
    self.last_turn = os.time()
    self.pages_since_push = (self.pages_since_push or 0) + 1
    if self:noticeSilentEdits() then self:pushHighlightsSoon() end
    if not (self:isPaired() and self.ui.document and self:positionEnabled()) then return end
    if Position.periodicDue(self.pages_since_push, os.time() - (self.last_push_time or 0)) then
        -- Pushed 10 s after the last page turn, so skimming sends one push, not twenty.
        UIManager:unschedule(self.periodic_task)
        UIManager:scheduleIn(10, self.periodic_task)
    end
end

--- Whether the network really works: Wi-Fi connected, a default route (right after wake an
-- address can come before the route), host names resolve (NetworkMgr, manager.lua isConnected,
-- hasDefaultRoute, isOnline). Only looks; never turns Wi-Fi on.
function Graspium:networkReady()
    if NetworkMgr.isConnected and not NetworkMgr:isConnected() then return false end
    if NetworkMgr.hasDefaultRoute and NetworkMgr:hasDefaultRoute() == false then return false end
    return NetworkMgr:isOnline()
end

--- Online again: send what waits, catch up with Graspium's position, download new books. Calls
-- done(reached) at the end; reached is false only when the position pull failed for a network
-- reason, so the wake loop tries again.
function Graspium:catchUp(done)
    Trapper:wrap(function()
        local ok, reached = pcall(function()
            self:drainPending(false)
            if self.ui.document then
                local known, err = self:pullPosition{}
                if known == nil and err and RETRY_ERRORS[err.code] then return false end
            end
            self:syncLibrary{}
            return true
        end)
        if not ok then logger.warn("graspium: catch-up failed:", reached) end
        if not ok or reached then self.last_online_run = os.time() end
        if done then done(not ok or reached) end
    end)
end

function Graspium:caughtUpRecently()
    return self.last_online_run ~= nil and os.time() - self.last_online_run < ONLINE_MIN_GAP_SECONDS
end

--- Wi-Fi connected while no wake loop runs: catch up, at most once in 20 s, never while going to sleep.
function Graspium:whenOnline()
    if self.suspending or not self:isPaired() or not NetworkMgr:isOnline() or self:caughtUpRecently() then return end
    self.last_online_run = os.time()
    self:catchUp()
end

function Graspium:stopTimers()
    UIManager:unschedule(self.periodic_task)
    UIManager:unschedule(self.highlight_task)
    self.wake_loop:cancel()
end

function Graspium:onCloseDocument()
    self:closeAnswerPanel()
    self:stopTimers()
    self:leaveBook()
end

function Graspium:onSuspend()
    self.suspending = true
    Graspium.asleep = true
    self:stopTimers()
    self:leaveBook()
end

--- Woken up: Wi-Fi needs a few seconds to come back. Look every 2 s for up to 60 s and catch up
-- as soon as the network works (graspium_retry.lua); stop at the first success, when the book
-- closes or the reader sleeps again.
function Graspium:onResume()
    self.suspending = false
    Graspium.asleep = false
    if not self:isPaired() then return end
    self.wake_loop:start(
        function() return self:networkReady() end,
        function(finish)
            if self.suspending or not self:isPaired() or self:caughtUpRecently() then return finish(true) end
            self:catchUp(finish)
        end)
end

function Graspium:onNetworkConnected()
    if self.suspending then return end
    -- After wake the loop waits for exactly this: let it look now instead of starting a second run.
    if self.wake_loop:poke(1) then return end
    UIManager:scheduleIn(1, function() self:whenOnline() end)
end

function Graspium:onCloseWidget()
    self:closeAnswerPanel()
    self:stopTimers()
end

return Graspium
