--[[
graspium.koplugin: bring Wi-Fi up for one sync, then put it back as it was.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

The mechanism is KOReader's own "Action when Wi-Fi is off: turn on" (frontend/ui/network/manager.lua,
AGPL-3.0, https://github.com/koreader/koreader): NetworkMgr:beforeWifiAction calls
turnOnWifiAndWaitForConnection(callback) for "turn_on" (manager.lua:605-619, :517-566), which the
progress-sync plugin uses on suspend (plugins/kosync.koplugin/main.lua:728, :1006-1010) and then
turns Wi-Fi off again (main.lua:800-806). We call turnOnWifiAndWaitForConnection directly, because
the plugin's own setting "Turn Wi-Fi on to sync" is the user's choice here (KOReader's default
"prompt" would put a question on the sleep screen).

Guards:
  - only on devices that toggle Wi-Fi without leaving KOReader (Device:hasSeamlessWifiToggle;
    on Android it means a trip to the system settings, which also fires Suspend/Resume);
  - one attempt at a time; a failed or timed-out attempt backs off for BACKOFF_SECONDS;
  - a hard deadline: if the connection is not up within `deadline` seconds, Wi-Fi is put back and
    `fn` never runs; `fn` itself gets the deadline to cap its own requests;
  - Wi-Fi is turned off afterwards only if it was off before.
Every KOReader object is passed in (`env`), so this runs in the tests with stubs.
]]

local M = {}

M.DEADLINE_SECONDS = 10
M.BACKOFF_SECONDS = 30 * 60

local busy = false

function M._reset()
    busy = false
end

--- env = { NetworkMgr, UIManager, Device, now = os.time, logger, backoff_until, set_backoff(t) }
-- fn(deadline_epoch) runs once the reader is online. Returns "online" (ran at once), "started",
-- "busy", "unsupported", "backoff" or "failed".
function M.run(env, fn, opts)
    opts = opts or {}
    local net, ui, device = env.NetworkMgr, env.UIManager, env.Device
    local now = env.now or os.time
    local log = env.logger or { info = function() end, warn = function() end }
    local deadline_s = opts.deadline or M.DEADLINE_SECONDS

    if net:isOnline() then
        fn(now() + deadline_s)
        return "online"
    end
    if busy then return "busy" end
    if not (device.hasSeamlessWifiToggle and device:hasSeamlessWifiToggle()) then return "unsupported" end
    if env.backoff_until and now() < env.backoff_until then return "backoff" end

    busy = true
    local was_on = net:isWifiOn()
    local finished = false
    local info
    local timer

    local function restore()
        if not was_on then
            local ok, err = pcall(net.disableWifi, net)
            if not ok then log.warn("graspium: could not turn Wi-Fi off again:", err) end
        end
    end
    local function give_up(why)
        if finished then return end
        finished = true
        busy = false
        if timer then ui:unschedule(timer) end
        if info and type(info) == "table" then pcall(ui.close, ui, info) end
        if env.set_backoff then env.set_backoff(now() + M.BACKOFF_SECONDS) end
        log.info("graspium: Wi-Fi for sync gave up:", why)
        restore()
    end
    timer = function() give_up("timeout") end

    local function connected()
        if finished then return end
        finished = true
        if timer then ui:unschedule(timer) end
        local deadline = now() + deadline_s
        if net:isOnline() then
            local ok, err = pcall(fn, deadline)
            if not ok then log.warn("graspium: sync after turning Wi-Fi on failed:", err) end
        else
            if env.set_backoff then env.set_backoff(now() + M.BACKOFF_SECONDS) end
            log.info("graspium: Wi-Fi connected but no internet")
        end
        busy = false
        restore()
    end

    ui:scheduleIn(deadline_s, timer)
    local ok, result = pcall(net.turnOnWifiAndWaitForConnection, net, connected)
    if not ok then
        log.warn("graspium: turning Wi-Fi on failed:", result)
        give_up("error")
        return "failed"
    end
    if result == false then
        give_up("failed")
        return "failed"
    end
    -- nil: the callback ran already (Wi-Fi was up), or KOReader dropped it because another
    -- connection attempt is running (manager.lua:556-561); the timer covers the second case.
    -- Otherwise the "Connecting to Wi-Fi…" message, which the timer closes if it fires.
    if result ~= nil then info = result end
    return "started"
end

return M
