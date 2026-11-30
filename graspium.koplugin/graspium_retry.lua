--[[
graspium.koplugin: after the reader wakes, wait until the network really works, then catch up
once; look again every few seconds for up to a minute. Pure Lua.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

Why: right after wake, Wi-Fi is still associating and getting an address and a route, which takes
a few seconds (more on some devices), and KOReader does not always send NetworkConnected
afterwards. One check two seconds after wake therefore often found no network and nothing was
pulled until the next trigger. The idea of polling every 2 s for up to 60 s for a connection and a
default route before pulling follows the wake pull of Readest's KOReader plugin (see NOTICE); no
code of it is copied.

Rules:
  - one loop per plugin instance: start() while it runs starts it over, never a second timer;
  - every INTERVAL_SECONDS: ready()? No: look again. Yes: attempt(finish) runs, and while it runs
    nothing else starts; finish(true) ends the loop, finish(false) looks again;
  - it gives up after MAX_SECONDS: MAX_SECONDS / INTERVAL_SECONDS looks, or MAX_SECONDS on the
    clock when an attempt itself took long;
  - cancel() (book closed, reader asleep) stops it; a finish that arrives afterwards is ignored;
  - poke(delay) (KOReader says the network connected) looks sooner, without a second timer.
It never turns Wi-Fi on: ready() only looks. KOReader's UIManager is passed in (`env`), so this
runs in the tests with a fake scheduler and clock.
]]

local M = {}

M.INTERVAL_SECONDS = 2
M.MAX_SECONDS = 60

local Loop = {}
Loop.__index = Loop

--- env = { UIManager, now = os.time, logger }
function M.new(env)
    return setmetatable({ env = env, gen = 0, state = "idle" }, Loop)
end

function Loop:now()
    return (self.env.now or os.time)()
end

--- "idle", "waiting", "attempting", "done", "gave_up" or "cancelled".
function Loop:status()
    return self.state
end

function Loop:running()
    return self.state == "waiting" or self.state == "attempting"
end

function Loop:_unschedule()
    if self.task then
        self.env.UIManager:unschedule(self.task)
        self.task = nil
    end
end

function Loop:_schedule(delay)
    self:_unschedule()
    local gen = self.gen
    local task
    task = function()
        if self.task == task then self.task = nil end
        if self.gen == gen then self:_check() end
    end
    self.task = task
    self.env.UIManager:scheduleIn(delay, task)
end

function Loop:_stop(state)
    self:_unschedule()
    self.gen = self.gen + 1
    self.state = state
end

function Loop:_expired()
    return self.looks >= M.MAX_SECONDS / M.INTERVAL_SECONDS or self:now() - self.started >= M.MAX_SECONDS
end

--- ready() -> boolean: the network works. attempt(finish): do the work, then call finish(true)
-- when it reached the server or there is nothing to retry, finish(false) to try again.
function Loop:start(ready, attempt)
    self:_stop("idle")
    self.ready, self.attempt = ready, attempt
    self.started = self:now()
    self.looks = 0
    self.state = "waiting"
    self:_schedule(M.INTERVAL_SECONDS)
end

function Loop:cancel()
    if self:running() then self:_stop("cancelled") end
end

--- Look sooner (the network just connected). Returns true while the loop runs, so the caller
-- starts nothing else.
function Loop:poke(delay)
    if self.state == "waiting" then self:_schedule(delay or 1) end
    return self:running()
end

function Loop:_check()
    if self.state ~= "waiting" then return end
    self.looks = self.looks + 1
    local ok, is_ready = pcall(self.ready)
    if not (ok and is_ready) then
        if self:_expired() then return self:_stop("gave_up") end
        return self:_schedule(M.INTERVAL_SECONDS)
    end
    self.state = "attempting"
    local gen, finished = self.gen, false
    local function finish(success)
        if finished or self.gen ~= gen then return end
        finished = true
        if success then return self:_stop("done") end
        self.state = "waiting"
        if self:_expired() then return self:_stop("gave_up") end
        self:_schedule(M.INTERVAL_SECONDS)
    end
    local ran, err = pcall(self.attempt, finish)
    if not ran then
        if self.env.logger then self.env.logger.warn("graspium: catch-up after wake failed:", err) end
        finish(false)
    end
end

return M
