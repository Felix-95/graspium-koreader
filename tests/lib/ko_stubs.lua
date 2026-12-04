--[[
graspium.koplugin tests: just enough of KOReader to load main.lua and drive it.
Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later

Widgets are plain tables that record what was shown, so a test can "tap" their buttons. The
network goes through the curl transport. These stubs prove the plugin's flow and wiring; they do
not prove KOReader renders the widgets as expected (that needs a real reader, see README).
]]

local curl = require("curl_transport")
local pmd5 = require("partial_md5")

local S = { shown = {}, events = {}, scheduled = {}, notifications = {} }

local function widget_class(kind)
    local C = { kind = kind }
    C.__index = C
    function C:new(o)
        o = o or {}
        o.kind = kind
        return setmetatable(o, C)
    end
    return C
end

local function preload(name, value)
    package.loaded[name] = value
end

function S.install(opts)
    opts = opts or {}
    local tmpdir = opts.tmpdir or "/tmp"
    -- A fresh KOReader home per run, so downloads of an earlier run are not "already there".
    S.home = tmpdir .. "/home-" .. tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))

    local UIManager = {}
    function UIManager:show(w) table.insert(S.shown, w); w._open = true end
    function UIManager:close(w)
        if w then
            w._open = false
            if w.dismiss_callback then
                -- Like InfoMessage:onCloseWidget: closing also fires dismiss_callback.
                local cb = w.dismiss_callback
                cb()
            end
        end
    end
    function UIManager:forceRePaint() end
    function UIManager:setDirty() end
    function UIManager:scheduleIn(sec, fn) table.insert(S.scheduled, { sec = sec, fn = fn }) end
    function UIManager:unschedule(fn)
        for i = #S.scheduled, 1, -1 do
            if S.scheduled[i].fn == fn then table.remove(S.scheduled, i) end
        end
    end
    function UIManager:nextTick(fn) fn() end
    preload("ui/uimanager", UIManager)

    local ButtonDialog = widget_class("ButtonDialog")
    -- KOReader's ButtonDialog:addWidget: widgets shown between the title and the buttons.
    function ButtonDialog:addWidget(w) self.added = self.added or {}; table.insert(self.added, w) end
    function ButtonDialog:getAddedWidgetAvailableWidth() return 500 end
    preload("ui/widget/buttondialog", ButtonDialog)
    preload("ui/widget/container/centercontainer", widget_class("CenterContainer"))
    preload("ui/geometry", widget_class("Geom"))
    preload("ui/widget/confirmbox", widget_class("ConfirmBox"))
    preload("ui/widget/textviewer", widget_class("TextViewer"))
    local InfoMessage = widget_class("InfoMessage")
    preload("ui/widget/infomessage", InfoMessage)
    local InputDialog = widget_class("InputDialog")
    function InputDialog:getInputText() return self._typed or self.input or "" end
    function InputDialog:onShowKeyboard() end
    preload("ui/widget/inputdialog", InputDialog)
    local Notification = widget_class("Notification")
    Notification.SOURCE_ALWAYS_SHOW = 0x8000
    function Notification:notify(text) table.insert(S.notifications, text) end
    preload("ui/widget/notification", Notification)

    local WidgetContainer = {}
    WidgetContainer.__index = WidgetContainer
    function WidgetContainer:extend(t)
        t = t or {}
        t.__index = t
        return setmetatable(t, { __index = self })
    end
    function WidgetContainer:new(o)
        o = o or {}
        setmetatable(o, self)
        self.__index = self
        if o.init then o:init() end
        return o
    end
    preload("ui/widget/container/widgetcontainer", WidgetContainer)

    S.datadir = S.home .. "-data"
    preload("datastorage", { getSettingsDir = function() return tmpdir end, getDataDir = function() return S.datadir end })
    S.seamless = true
    preload("device", {
        model = "Kobo_spaBW",
        home_dir = S.home,
        hasSeamlessWifiToggle = function() return S.seamless end,
        screen = {
            scaleBySize = function(_, n) return n end,
            getWidth = function() return S.screen_w or 1072 end,
            getHeight = function() return S.screen_h or 1448 end,
        },
    })
    -- KOReader's QRWidget (frontend/ui/widget/qrwidget.lua): records the text it encodes.
    S.qr_texts = {}
    preload("ui/widget/qrwidget", {
        new = function(_, o)
            table.insert(S.qr_texts, o.text)
            return { image = { qr = o.text, width = o.width } }
        end,
    })
    -- The answer panel (graspium_panel.lua is KOReader widgets only, checked in a real KOReader
    -- build): records its states, so a test can read the
    -- answer's HTML and tap its buttons. `buttons_table` as in TextViewer, for S.button.
    local Panel = widget_class("AnswerPanel")
    function Panel:new(o)
        o = o or {}
        o.kind = "AnswerPanel"
        o.states = {}
        return setmetatable(o, Panel)
    end
    function Panel:setWaiting(text, slow_text, frames)
        self.state, self.text, self.slow_text, self.frames = "waiting", text, slow_text, frames
        table.insert(self.states, "waiting")
        self.buttons_table = { { { text = "Cancel", callback = function() self:cancel() end } } }
    end
    function Panel:setButtons(buttons) self.buttons_table = { buttons } end
    function Panel:showAnswer(title, subtitle, html, plain, buttons)
        self.title, self.subtitle, self.state, self.html, self.text = title or self.title, subtitle, "answer", html, plain
        table.insert(self.states, "answer")
        self.buttons_table = { buttons }
    end
    function Panel:showMessage(title, text, buttons)
        self.title, self.state, self.text = title or self.title, "message", text
        table.insert(self.states, "message")
        self.buttons_table = { buttons }
    end
    function Panel:show() self.shown = true; table.insert(S.shown, self); self._open = true end
    function Panel:setDismissCallback(fn) self.dismiss_callback = fn end
    function Panel:cancel()
        local cb = self.dismiss_callback
        self.dismiss_callback = nil
        if cb then cb() else self:close() end
    end
    function Panel:close()
        if self.closed then return end
        self.closed, self._open = true, false
        if self.on_close then self.on_close(self) end
    end
    preload("graspium_panel", Panel)
    preload("ui/event", { new = function(_, name, ...) return { name = name, handler = "on" .. name, args = { ... } } end })
    preload("logger", { dbg = function() end, info = function() end, warn = function() end, err = function() end })
    preload("ffi/posix_h", {})

    local store = {}
    local LuaSettings = {}
    LuaSettings.__index = LuaSettings
    function LuaSettings:open(path)
        store[path] = store[path] or setmetatable({ data = {} }, LuaSettings)
        return store[path]
    end
    function LuaSettings:readSetting(k, default)
        local v = self.data[k]
        if v == nil and default ~= nil then self.data[k] = default; return default end
        return v
    end
    function LuaSettings:saveSetting(k, v) self.data[k] = v end
    function LuaSettings:delSetting(k) self.data[k] = nil end
    function LuaSettings:flush() end
    S.LuaSettings = LuaSettings
    preload("luasettings", LuaSettings)

    S.online = true
    S.wifi_on = true
    S.wifi_prompts = 0
    S.wifi_turn_ons, S.wifi_offs = 0, 0
    S.wifi_connects = true
    -- KOReader's NetworkMgr as the plugin uses it (frontend/ui/network/manager.lua): Wi-Fi on/off,
    -- turnOnWifiAndWaitForConnection (callback once connected, a "Connecting…" widget otherwise).
    preload("ui/network/manager", {
        isOnline = function() return S.online end,
        -- Connected and a default route: S.online, unless S.connected / S.route say otherwise
        -- (Wi-Fi associated but no route yet, right after wake).
        isConnected = function() if S.connected ~= nil then return S.connected end return S.online end,
        hasDefaultRoute = function() if S.route ~= nil then return S.route end return S.online end,
        isWifiOn = function() return S.wifi_on end,
        runWhenOnline = function(_, cb)
            if S.online then cb() else S.wifi_prompts = S.wifi_prompts + 1 end
        end,
        turnOnWifiAndWaitForConnection = function(_, cb)
            S.wifi_turn_ons = S.wifi_turn_ons + 1
            if S.wifi_connects then
                S.wifi_on, S.online = true, true
                if cb then cb() end
                return nil
            end
            S.wifi_on = true
            return { kind = "InfoMessage", text = "Connecting to Wi-Fi…" }
        end,
        disableWifi = function()
            S.wifi_offs = S.wifi_offs + 1
            S.wifi_on, S.online = false, false
        end,
    })
    preload("ui/trapper", { wrap = function(_, fn) return fn() end })

    local function is_dir(path)
        return os.execute("test -d '" .. tostring(path):gsub("'", "'\\''") .. "'") == 0
    end
    preload("libs/libkoreader-lfs", {
        attributes = function(path, what)
            if is_dir(path) then
                if what == "mode" then return "directory" end
                if what == "size" then return nil end
                return { mode = "directory" }
            end
            local f = io.open(path, "rb")
            if not f then return nil end
            local size = f:seek("end")
            f:close()
            if what == "size" then return size end
            if what == "mode" then return "file" end
            return { size = size, mode = "file" }
        end,
    })
    S.free_bytes = 4 * 1024 * 1024 * 1024
    S.history, S.sidecars = {}, {}
    preload("readhistory", setmetatable({}, { __index = function(_, k) if k == "hist" then return S.history end end }))
    local DocSettings = {}
    function DocSettings:hasSidecarFile(path) return S.sidecars[path] ~= nil end
    function DocSettings:open(path)
        S.sidecars[path] = S.sidecars[path] or {}
        local data = S.sidecars[path]
        return {
            readSetting = function(_, k) return data[k] end,
            saveSetting = function(_, k, v) data[k] = v end,
            flush = function() S.sidecar_flushes = (S.sidecar_flushes or 0) + 1 end,
        }
    end
    preload("docsettings", DocSettings)
    preload("apps/filemanager/filemanagerutil", { getHomeFolder = function() return S.home end })

    preload("util", {
        cleanupSelectedText = function(t) return (t:gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s%s+", " ")) end,
        tableDeepCopy = function(t)
            if type(t) ~= "table" then return t end
            local c = {}
            for k, v in pairs(t) do c[k] = v end
            return c
        end,
        splitFilePathName = function(p) return p:match("^(.*/)([^/]*)$") end,
        getFileNameSuffix = function(p) return p:match("%.([^./]+)$") end,
        partialMD5 = function(p) return pmd5.of(p, tmpdir) end,
        makePath = function(p) os.execute("mkdir -p '" .. p .. "'") end,
        diskUsage = function() return { available = S.free_bytes } end,
    })
    preload("ffi/util", {
        template = function(s, ...)
            local args = { ... }
            return (s:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
        end,
    })

    local gettext = setmetatable({ current_lang = "C" }, { __call = function(_, s) return s end })
    S.gettext = gettext
    preload("gettext", gettext)

    preload("graspium_http", {
        transport = curl.transport,
        TIMEOUTS = { default = { block = 20, total = 60 }, ask = { block = 90, total = 120 }, upload = { block = 60, total = 600 },
            download = { block = 30, total = 900 }, quick = { block = 4, total = 8 } },
    })
end

--- A fake ReaderUI with a reflowable book, enough for the plugin's calls. S.xpointer/S.percent/
-- S.page are where the reader is; a GotoXPointer event moves them.
function S.reader(opts)
    S.xpointer, S.percent, S.page = "/body/DocFragment[2]/body/p[300]/text().0", 0.25, 30
    local annotations = {}
    local ui
    local doc = {
        file = opts.file,
        getPageCount = function() return 120 end,
        -- The test layout: p[N] is on page N.
        getPageFromXPointer = function(_, xp) return tonumber(tostring(xp):match("p%[(%d+)%]")) or 1 end,
        compareXPointers = function(_, a, b)
            if a == b then return 0 end
            return opts.compare and opts.compare(a, b) or 1
        end,
        isXPointerInDocument = function(_, xp) return type(xp) == "string" and xp:sub(1, 5) == "/body" end,
        findAllText = function(_, pattern)
            local hit = opts.book_text and opts.book_text[pattern]
            if hit then return { hit } end
            return nil
        end,
    }
    local doc_settings = setmetatable({ data = { partial_md5_checksum = opts.fingerprint } }, S.LuaSettings)
    ui = {
        document = doc,
        doc_settings = doc_settings,
        doc_props = { display_title = opts.title or "Plugin Test Book", authors = "Test Author" },
        rolling = {
            getLastProgress = function() return S.xpointer end,
            getLastPercent = function() return S.percent end,
        },
        getCurrentPage = function() return S.page end,
        link = { stack = {}, addCurrentLocationToStack = function(self) table.insert(self.stack, S.xpointer) end },
        menu = { registerToMainMenu = function(_, plugin) ui._menu_plugin = plugin end },
        highlight = {
            buttons = {},
            addToHighlightDialog = function(self, idx, fn) self.buttons[idx] = fn end,
            writePdfAnnotation = function() end,
        },
        annotation = {
            annotations = annotations,
            addItem = function(self, item)
                item.datetime = item.datetime or os.date("%Y-%m-%d %H:%M:%S")
                item.pageno = 7
                table.insert(self.annotations, item)
                return #self.annotations
            end,
        },
        bookmark = {
            removeItemByIndex = function(_, index)
                local item = table.remove(annotations, index)
                ui:handleEvent({ name = "AnnotationsModified", handler = "onAnnotationsModified", args = { { item, nb_highlights_added = -1 } } })
            end,
        },
        toc = { getTocTitleByPage = function() return "Chapter One" end },
    }
    function ui:handleEvent(ev)
        table.insert(S.events, ev)
        if ev.name == "GotoXPointer" then
            S.xpointer = ev.args[1]
            S.page = doc:getPageFromXPointer(ev.args[1])
        end
        local p = self._plugin
        if p and p[ev.handler] then p[ev.handler](p, ev.args and ev.args[1]) end
    end
    return ui
end

function S.last(kind)
    for i = #S.shown, 1, -1 do
        if S.shown[i].kind == kind then return S.shown[i] end
    end
end

function S.reset()
    S.shown, S.events, S.scheduled, S.notifications = {}, {}, {}, {}
end

--- Runs what UIManager:scheduleIn queued so far (once each), like the UI loop would.
function S.runScheduled()
    local list = S.scheduled
    S.scheduled = {}
    for _, t in ipairs(list) do t.fn() end
end

function S.event(name)
    for i = #S.events, 1, -1 do
        if S.events[i].name == name then return S.events[i] end
    end
end

--- Finds a button by its text in a ButtonDialog / TextViewer / InputDialog button table.
function S.button(w, text)
    local rows = w.buttons or w.buttons_table or {}
    for _, row in ipairs(rows) do
        for _, b in ipairs(row) do
            if b.text == text then return b end
        end
    end
    error("no button " .. text .. " in " .. tostring(w.kind))
end

return S
