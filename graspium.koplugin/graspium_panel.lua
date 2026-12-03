--[[
graspium.koplugin: the answer panel, half the screen, with the book readable beside it.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

One panel per question, on the side of the screen away from the selected passage. In turn:

  waiting   a strip two lines high: a sentence, a dot stepping once a second, Cancel. It is small
            on purpose: KOReader turns whole pages, so a half-screen panel would hide half of
            every page turned while waiting. From 0.6.0, when the book's own animation is cached
            (graspium_waitanim.lua), its frames take the dot's place: a small black-and-white
            picture left of the sentence, one frame every Waitanim.FRAME_SECONDS in ping-pong
            order, each step a fast refresh of the picture's rectangle only.
  answer    half the screen (more for the recap): what was asked as the title, the page as the
            subtitle, the answer with bold and italics (KOReader's MuPDF HTML widget), scrollable,
            buttons below. Or a message (an error) with its buttons.

While waiting the book stays usable: every gesture outside the strip, and every key the panel does
not use, goes to the reader underneath (UIManager only gives events to the topmost widget,
frontend/ui/uimanager.lua sendEvent, so the panel forwards them itself). Once the answer is shown,
a tap or swipe outside closes the panel, as KOReader's dictionary popup does; a long press outside
still reaches the book, so the next passage can be selected.

Built from KOReader's own widgets (AGPL-3.0, https://github.com/koreader/koreader); their APIs as
in KOReader v2026.07.1: TitleBar, ButtonTable, ScrollHtmlWidget (frontend/ui/widget/
scrollhtmlwidget.lua: html_body, css, default_font_size, width, height, dialog), and the font of
TextViewer's "lookup" text (textviewer.lua: x_smallinfofont at the user's size, default 20).
]]

local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local RenderImage = require("ui/renderimage")
local Button = require("ui/widget/button")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local Rich = require("graspium_rich")
local Waitanim = require("graspium_waitanim")
local _ = require("graspium_l10n")
local Screen = Device.screen

-- MuPDF's HTML widget; a KOReader without it gets the plain answer in a ScrollTextWidget.
local has_html, ScrollHtmlWidget = pcall(require, "ui/widget/scrollhtmlwidget")
local ScrollTextWidget = require("ui/widget/scrolltextwidget")

local Panel = InputContainer:extend{
    name = "graspium_answer_panel",
    title = "",
    position = "bottom", -- or "top"
    ui = nil,            -- the ReaderUI underneath: unused gestures and keys go there
    on_close = nil,      -- called once when the panel is closed, by whatever means
    height_ratio = 0.5,  -- the answer; the waiting strip is strip_ratio
    strip_ratio = 0.12,
}

--- The size and face of TextViewer's "lookup" text, which the plain answer viewer used (0.4.0).
local function text_settings()
    local size, justified = 20, false
    local ok, types = pcall(function() return G_reader_settings:readSetting("textviewer_text_types") end)
    if ok and type(types) == "table" and type(types.lookup) == "table" then
        size = tonumber(types.lookup.font_size) or size
        justified = types.lookup.justified == true
    end
    return size, justified
end

function Panel:init()
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    self.width = screen_w
    self.screen_h = screen_h
    self:_setHeight(math.floor(screen_h * self.height_ratio))
    self.font_size, self.justified = text_settings()
    if Device:hasKeys() then
        self.key_events = { ClosePanel = { { Device.input.group.Back } } }
    end
    -- The caller sets a state (setWaiting, showAnswer, showMessage) before show().
    self.state = "new"
end

-- Layout ---------------------------------------------------------------------------------------------

--- The panel's place for a height: the same side, the old place remembered for the refresh.
function Panel:_setHeight(height)
    self.old_region = self.region
    self.height = height
    self.region = Geom:new{
        x = 0,
        y = self.position == "top" and 0 or self.screen_h - height,
        w = self.width,
        h = height,
    }
    self.dimen = self.region
end

--- Puts a new widget tree in place and frees the old one (its MuPDF document and buffers:
-- htmlboxwidget.lua asks for an explicit free when a widget is replaced).
function Panel:_replace(frame)
    local old = self[1]
    self[1] = frame
    if old and old ~= frame and old.free then pcall(old.free, old) end
end

--- Rebuilds the panel: title bar, `make_content(width, height)`, a row of buttons.
function Panel:_layout(make_content, buttons)
    local border = Size.border.window
    local inner_w = self.width - 2 * border
    self.titlebar = TitleBar:new{
        width = inner_w,
        title = self.title,
        subtitle = self.subtitle,
        with_bottom_line = true,
        close_callback = function() self:cancel() end,
        show_parent = self,
    }
    self.button_table = ButtonTable:new{
        width = inner_w,
        buttons = { buttons },
        zero_sep = true,
        show_parent = self,
    }
    local pad = Size.padding.large
    local content_h = self.height - 2 * border - self.titlebar:getHeight() - self.button_table:getSize().h - 2 * pad
    local content_w = inner_w - 2 * pad
    self.content = make_content(content_w, math.max(content_h, Screen:scaleBySize(40)))
    self.frame = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding = 0,
        margin = 0,
        bordersize = border,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "left",
            self.titlebar,
            FrameContainer:new{ padding = pad, margin = 0, bordersize = 0, self.content },
            self.button_table,
        },
    }
    self:_replace(self.frame)
end

function Panel:paintTo(bb, x, y)
    -- UIManager paints top-level widgets at 0,0: place the frame at the panel's own region.
    self.frame:paintTo(bb, self.region.x, self.region.y)
end

function Panel:getSize()
    return self.region
end

--- Repaints the panel. When it changed size, everything under the old and the new place is
-- repainted too (the book shows again where the panel shrank).
function Panel:_refresh(mode)
    local region = self.region
    if self.old_region and self.old_region ~= region then
        region = region:combine(self.old_region)
        self.old_region = nil
        UIManager:setDirty("all", function() return mode or "ui", region end)
        return
    end
    UIManager:setDirty(self, function() return mode or "ui", region end)
end

--- True when nothing covers the panel (a keyboard, a menu): only then the ticker refreshes.
function Panel:_isOnTop()
    local ok, top = pcall(function() return UIManager:getTopmostVisibleWidget() end)
    if not ok then return true end
    return top == nil or top == self
end

-- States -----------------------------------------------------------------------------------------------

--- The waiting state: a strip with `text`, the stepping dot and Cancel. After
-- Rich.SLOW_SECONDS the text becomes `slow_text`. `frames`: the book's animation as PNG paths in
-- loop order (graspium_waitanim Cache:frames), shown instead of the dot; nil for the dot.
function Panel:setWaiting(text, slow_text, frames)
    self.state = "waiting"
    self.started = os.time()
    self.step = 0
    self.wait_text, self.slow_text, self.is_slow = text or "", slow_text, false
    self:_freeAnim()
    if type(frames) == "table" and #frames >= Waitanim.MIN_FRAMES then self.anim_files = frames end
    self:_setHeight(math.max(math.floor(self.screen_h * self.strip_ratio), Screen:scaleBySize(70)))
    self:_layoutStrip()
    self:_scheduleTick()
    if self.shown then self:_refresh("ui") end
end

function Panel:_layoutStrip()
    local border = Size.border.window
    local pad = Size.padding.large
    local inner_w, inner_h = self.width - 2 * border, self.height - 2 * border
    local face = Font:getFace("x_smallinfofont", self.font_size)
    self.cancel_button = Button:new{
        text = _("Cancel"),
        width = math.floor(inner_w * 0.28),
        callback = function() self:cancel() end,
        show_parent = self,
    }
    local text_w = inner_w - self.cancel_button:getSize().w - 3 * pad
    self.ticker = self.anim_files and self:_animFrame(self.step, inner_h - 2 * Size.padding.default)
        or TextWidget:new{ text = Rich.waitLine(self.step), face = face }
    -- A frame records where it was painted: the region of each tick's refresh.
    self.ticker_frame = FrameContainer:new{ padding = 0, margin = 0, bordersize = 0, self.ticker }
    local ticker_w = self.ticker:getSize().w
    self.frame = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding = 0,
        margin = 0,
        bordersize = border,
        background = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = inner_h },
            HorizontalGroup:new{
                align = "center",
                LeftContainer:new{
                    dimen = Geom:new{ w = text_w, h = inner_h },
                    HorizontalGroup:new{
                        align = "center",
                        self.ticker_frame,
                        HorizontalSpan:new{ width = pad },
                        TextWidget:new{
                            text = self.is_slow and self.slow_text or self.wait_text,
                            face = face,
                            max_width = text_w - ticker_w - pad,
                        },
                    },
                },
                HorizontalSpan:new{ width = pad },
                self.cancel_button,
            },
        },
    }
    self:_replace(self.frame)
end

--- The animation's frame for tick `step` as an ImageWidget, `size` px square at most. The frames
-- are decoded once per waiting state and swapped, never re-read per tick. Nil (and the dot from
-- then on) when a frame cannot be decoded.
--
-- The frames are pure black and white. KOReader's own image scaling (MuPDF) would smooth them
-- into greys, which e-ink shows as ghosts under the fast refresh, so they are decoded at their
-- own size and, only where the strip is smaller than a frame, scaled here with the blitbuffer's
-- nearest-neighbour `scale`, which keeps every pixel black or white. Never scaled up.
function Panel:_animFrame(step, size)
    local files = self.anim_files
    if not files then return nil end
    if not self.anim_widgets then
        local widgets = {}
        local ok, err = pcall(function()
            for i, file in ipairs(files) do
                local bb = RenderImage:renderImageFile(file, false)
                if not bb then error("frame " .. i .. " not decoded") end
                local edge = math.max(math.min(math.floor(size), bb:getWidth(), bb:getHeight()), Screen:scaleBySize(16))
                if bb:getWidth() ~= edge or bb:getHeight() ~= edge then
                    local scaled = bb:scale(edge, edge)
                    bb:free()
                    bb = scaled
                end
                widgets[i] = ImageWidget:new{
                    image = bb,
                    -- The panel frees it (_freeAnim): a strip rebuilt for "Still working…" frees
                    -- its old widget tree, and the same frame must still paint in the new one.
                    image_disposable = false,
                    original_in_nightmode = false, -- inverted with the strip in night mode
                }
            end
        end)
        if not ok then
            logger.warn("graspium: wait animation not shown, using the dot:", err)
            for _, w in ipairs(widgets) do pcall(function() w:free(); w.image:free() end) end
            self.anim_files = nil
            return nil
        end
        self.anim_widgets = widgets
    end
    return self.anim_widgets[Waitanim.frameAt(step, #self.anim_widgets)]
end

function Panel:_freeAnim()
    for _, w in ipairs(self.anim_widgets or {}) do
        pcall(function()
            w:free()
            if w.image then w.image:free() end
        end)
    end
    self.anim_widgets, self.anim_files = nil, nil
end

function Panel:_scheduleTick()
    if self._tick then UIManager:unschedule(self._tick) end
    self._tick = function()
        self._tick = nil
        if self.state ~= "waiting" or not self.shown then return end
        self.step = self.step + 1
        if not self.is_slow and self.slow_text and os.time() - self.started >= Rich.SLOW_SECONDS then
            self.is_slow = true
            self:_layoutStrip()
            if self:_isOnTop() then self:_refresh("ui") end
        else
            if self.anim_widgets then
                -- Swap the picture in place: same size, same place, only its pixels change.
                self.ticker = self.anim_widgets[Waitanim.frameAt(self.step, #self.anim_widgets)]
                self.ticker_frame[1] = self.ticker
            else
                self.ticker:setText(Rich.waitLine(self.step))
            end
            -- Only the dots (or the picture), with the fast waveform: no flash. Not while
            -- something covers the strip (the keyboard of a next question, a menu): it would
            -- flicker through it.
            local d = self.ticker_frame.dimen
            if self:_isOnTop() then
                if d and d.w and d.w > 0 then
                    local region = Geom:new{ x = d.x, y = d.y, w = d.w, h = d.h }
                    UIManager:setDirty(self, function() return "fast", region end)
                else
                    self:_refresh("fast")
                end
            end
        end
        self:_scheduleTick()
    end
    UIManager:scheduleIn(self.anim_widgets and Waitanim.FRAME_SECONDS or Rich.TICK_SECONDS, self._tick)
end

--- The answer. html: the body (graspium_rich.body), plain: the same as text for a KOReader
-- without the HTML widget, buttons: one row of { text, callback }.
function Panel:showAnswer(title, subtitle, html, plain, buttons)
    self.title, self.subtitle = title or self.title, subtitle
    local grows = self.state ~= "answer"
    self:_freeAnim()
    self.state = "answer"
    self.answer = { title = self.title, subtitle = subtitle, html = html, plain = plain }
    if grows then self:_setHeight(math.floor(self.screen_h * self.height_ratio)) end
    self:_layout(function(w, h)
        if has_html then
            local ok, widget = pcall(ScrollHtmlWidget.new, ScrollHtmlWidget, {
                html_body = html,
                css = Rich.css(self.justified),
                default_font_size = Screen:scaleBySize(self.font_size),
                width = w,
                height = h,
                dialog = self,
            })
            if ok then return widget end
            logger.warn("graspium: HTML answer could not be shown, using plain text:", widget)
        end
        return ScrollTextWidget:new{
            text = plain or "",
            face = Font:getFace("x_smallinfofont", self.font_size),
            width = w,
            height = h,
            dialog = self,
            justified = self.justified,
        }
    end, buttons)
    -- A clean (flashing) refresh when the answer appears over book text; quiet for a button change.
    if self.shown then self:_refresh(grows and "flashui" or "ui") end
end

--- The same answer with other buttons (after "Save as note").
function Panel:setButtons(buttons)
    local a = self.answer
    if self.state ~= "answer" or not a then return end
    self:showAnswer(a.title, a.subtitle, a.html, a.plain, buttons)
end

--- A sentence in place of the answer (an error), with the given buttons.
function Panel:showMessage(title, text, buttons)
    self.title, self.subtitle = title or self.title, nil
    self:_freeAnim()
    self.state = "message"
    self:_setHeight(math.floor(self.screen_h * 0.3))
    self:_layout(function(w, h)
        return CenterContainer:new{
            dimen = Geom:new{ w = w, h = h },
            TextBoxWidget:new{ text = text or "", face = Font:getFace("x_smallinfofont", self.font_size), width = w, alignment = "center" },
        }
    end, buttons)
    if self.shown then self:_refresh("flashui") end
end

-- Showing, closing, cancelling -------------------------------------------------------------------------

function Panel:show()
    self.shown = true
    self.old_region = nil
    UIManager:show(self, self.state == "waiting" and "ui" or "flashui", self.region)
    if self.state == "waiting" then self:_scheduleTick() end
end

--- graspium_bgjob's trap: Cancel (or closing the panel) cancels the running request.
function Panel:setDismissCallback(fn)
    self.dismiss_callback = fn
end

function Panel:cancel()
    local cb = self.dismiss_callback
    self.dismiss_callback = nil
    if cb then
        cb()
    else
        self:close()
    end
end

function Panel:close()
    if self.closed then return end
    self.closed = true
    if self._tick then
        UIManager:unschedule(self._tick)
        self._tick = nil
    end
    if self.shown then
        self.shown = false
        UIManager:close(self, "ui", self.region)
    else
        self:onCloseWidget()
    end
end

function Panel:onCloseWidget()
    if self._tick then
        UIManager:unschedule(self._tick)
        self._tick = nil
    end
    self:_freeAnim()
    self.closed = true
    self.shown = false
    -- Closed by anything while a request runs (the book closed): the request is cancelled.
    local cb = self.dismiss_callback
    self.dismiss_callback = nil
    if cb then cb() end
    local on_close = self.on_close
    self.on_close = nil
    if on_close then on_close(self) end
end

function Panel:onClosePanel()
    self:cancel()
    return true
end

-- Handing the rest to the book ---------------------------------------------------------------------------

local function inside(region, pos)
    return type(pos) == "table" and tonumber(pos.x) and tonumber(pos.y)
        and region:contains(Geom:new{ x = pos.x, y = pos.y, w = 0, h = 0 }) or false
end

local FOLLOW_UPS = { hold_pan = true, hold_release = true, pan = true, pan_release = true }
local CLOSING = { tap = true, swipe = true, double_tap = true }

function Panel:_toBook(ev)
    if self.ui and self.ui.handleEvent then
        return self.ui:handleEvent(Event:new("Gesture", ev))
    end
    return false
end

--- Gestures inside the panel stay here (scrolling, buttons). Outside it: while waiting everything
-- goes to the book (a tap or swipe turns the page, the top menu opens); once the answer or a
-- message is shown, a tap or swipe closes the panel and a long press goes to the book. A long
-- press or drag that began outside keeps going to the book wherever it ends, so a selection
-- dragged over the panel is not left hanging.
function Panel:onGesture(ev)
    if not ev then return false end
    local ges = ev.ges
    -- A swipe ends as "swipe", not "pan_release": any other gesture ends an outside drag too.
    if not FOLLOW_UPS[ges] then self._outside_drag = nil end
    if self._outside_drag and FOLLOW_UPS[ges] then
        if ges == "hold_release" or ges == "pan_release" then self._outside_drag = nil end
        return self:_toBook(ev)
    end
    if inside(self.region, ev.pos) then
        InputContainer.onGesture(self, ev)
        return true
    end
    if ges == "hold" or ges == "pan" then self._outside_drag = true end
    if self.state ~= "waiting" and CLOSING[ges] then
        self:close()
        return true
    end
    return self:_toBook(ev)
end

--- Keys the panel does not use (its scroll keys only scroll while there is more to read) turn the
-- book's page.
function Panel:onKeyPress(key)
    if InputContainer.onKeyPress(self, key) then return true end
    if self.ui and self.ui.handleEvent then
        return self.ui:handleEvent(Event:new("KeyPress", key))
    end
end

return Panel
