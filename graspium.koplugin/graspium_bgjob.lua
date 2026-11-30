--[[
graspium.koplugin: run a network task in a background subprocess, with progress and cancel.

Copyright (C) 2026 Graspium
Portions copyright (C) the KOReader authors and contributors (https://github.com/koreader/koreader)
SPDX-License-Identifier: AGPL-3.0-only

This file is adapted from KOReader and is therefore licensed like KOReader: under the GNU Affero
General Public License version 3 (KOReader's COPYING), with no "or any later version" grant,
because KOReader does not give one. It is distributed WITHOUT ANY WARRANTY. See the LICENSE and
NOTICE files in this folder.

Why: LuaSocket blocks. A request that takes 30 seconds would freeze the reader for 30 seconds.
KOReader's answer is to fork the request into a subprocess and keep the UI loop running while
polling the pipe; tapping the "please wait" message kills the subprocess.

Adapted from KOReader, frontend/ui/trapper.lua, Trapper:dismissableRunInSubprocess (AGPL-3.0;
compared against KOReader v2026.07.1): the inline fallback outside a coroutine, the fork with a pipe, the dismiss callback
that resumes the coroutine, the poll loop that yields to the UI with a growing interval, and the
kill-and-collect of a cancelled child. The technique of reading the pipe while the child still
runs (getNonBlockingReadSize + read) follows assistant.koplugin, core/querier.lua (GPL-3.0,
https://github.com/omer-faruq/assistant.koplugin); no code of it is copied.
Graspium's additions: the length-prefixed frames, so the child can report upload progress before
its result, and the overall deadline.

Must be called from inside a coroutine (Trapper:wrap). Outside one, it runs the task inline.
]]

local M = {}

-- A trap is either a widget with a `dismiss_callback` field (InfoMessage) or an object with a
-- setDismissCallback(fn) method (the plugin's replaceable progress message).
local function set_dismiss(trap, fn)
    if not trap then return end
    if trap.setDismissCallback then
        trap:setDismissCallback(fn)
    else
        trap.dismiss_callback = fn
    end
end
M.setDismiss = set_dismiss

-- Frames: "<kind> <length>\n<payload>". Kinds: progress, result, error. Pure Lua, unit-tested.

function M.encodeFrame(kind, payload)
    payload = payload or ""
    return kind .. " " .. #payload .. "\n" .. payload
end

--- Returns a reader: feed(chunk) appends bytes, next() returns kind, payload or nil when the
-- next frame is not complete yet.
function M.newFrameReader()
    local buf = ""
    local reader = {}
    function reader.feed(chunk)
        if chunk and chunk ~= "" then buf = buf .. chunk end
    end
    function reader.next()
        local nl = buf:find("\n", 1, true)
        if not nl then return nil end
        local kind, len = buf:sub(1, nl - 1):match("^(%a+) (%d+)$")
        if not kind then
            buf = ""
            return "error", "corrupt frame from background job"
        end
        len = tonumber(len)
        if #buf - nl < len then return nil end
        local payload = buf:sub(nl + 1, nl + len)
        buf = buf:sub(nl + len + 1)
        return kind, payload
    end
    function reader.pending()
        return #buf
    end
    return reader
end

-- The KOReader side. Loaded lazily so the frame code above can be tested without KOReader.

local function ko()
    if M._ko_override then return M._ko_override() end -- tests inject a fake fork/pipe here
    local ffi = require("ffi")
    require("ffi/posix_h")
    return {
        ffi = ffi,
        C = ffi.C,
        ffiutil = require("ffi/util"),
        UIManager = require("ui/uimanager"),
        json = require("graspium_json"),
        logger = require("logger"),
    }
end

--- Runs `task(emit)` in a subprocess. `emit(value)` sends a progress value (any JSON value) to
-- the parent, where opts.on_progress(value) receives it. The task's return value (one JSON-able
-- value) comes back as the result.
--
-- opts.trap: a shown, dismissable widget (InfoMessage). Tapping it cancels the job.
-- opts.timeout: seconds after which the job is killed (default 120).
--
-- Returns "done", result | "cancelled" | "timeout" | "failed", message
function M.run(task, opts)
    opts = opts or {}
    local K = ko()
    local json = K.json
    local co = coroutine.running()

    if not co then
        K.logger.warn("graspium: background job outside a coroutine, running inline")
        local ok, res = pcall(task, function(v) if opts.on_progress then opts.on_progress(v) end end)
        if ok then return "done", res end
        return "failed", tostring(res)
    end

    local pid, read_fd = K.ffiutil.runInSubProcess(function(_child_pid, write_fd)
        local function send(kind, value)
            local payload = json.encode({ v = value == nil and json.null or value })
            K.ffiutil.writeToFD(write_fd, M.encodeFrame(kind, payload))
        end
        local ok, res = pcall(task, function(v) send("progress", v) end)
        if ok then
            send("result", res)
        else
            send("error", tostring(res))
        end
        K.C.close(write_fd)
    end, true)

    if not pid then
        K.logger.warn("graspium: cannot start subprocess, running inline:", read_fd)
        local ok, res = pcall(task, function(v) if opts.on_progress then opts.on_progress(v) end end)
        if ok then return "done", res end
        return "failed", tostring(res)
    end

    local trap = opts.trap
    set_dismiss(trap, function()
        coroutine.resume(co, false)
    end)

    local reader = M.newFrameReader()
    local chunk_size = 16 * 1024
    local buffer = K.ffi.new("char[?]", chunk_size)
    local deadline = os.time() + (opts.timeout or 120)
    local interval = 0.2
    local outcome, value

    local function kill_and_collect()
        K.ffiutil.terminateSubProcess(pid)
        local fd = read_fd
        read_fd = nil
        local collect
        collect = function()
            if K.ffiutil.isSubProcessDone(pid) then
                if fd then K.C.close(fd) end
            else
                if fd and (K.ffiutil.getNonBlockingReadSize(fd) or 0) > 0 then
                    K.ffiutil.readAllFromFD(fd) -- unblocks the child's write, closes fd
                    fd = nil
                end
                K.UIManager:scheduleIn(2, collect)
            end
        end
        K.UIManager:scheduleIn(1, collect)
    end

    local function drain_frames()
        while true do
            local kind, payload = reader.next()
            if not kind then return end
            local ok, decoded = pcall(json.decode, payload)
            local v = nil
            if ok and type(decoded) == "table" and not json.isnull(decoded.v) then v = decoded.v end
            if kind == "progress" then
                if opts.on_progress then pcall(opts.on_progress, v) end
            elseif kind == "result" then
                outcome, value = "done", v
            else
                outcome, value = "failed", (v ~= nil and tostring(v)) or payload
            end
        end
    end

    while not outcome do
        local resume = function() coroutine.resume(co, true) end
        K.UIManager:scheduleIn(interval, resume)
        local go_on = coroutine.yield()
        if not go_on then
            K.UIManager:unschedule(resume)
            kill_and_collect()
            outcome = "cancelled"
            break
        end
        if interval < 1 then interval = math.min(1, interval * 1.25) end

        local available = K.ffiutil.getNonBlockingReadSize(read_fd) or 0
        while available > 0 do
            local n = tonumber(K.C.read(read_fd, buffer, math.min(available, chunk_size)))
            if not n or n <= 0 then break end
            reader.feed(K.ffi.string(buffer, n))
            available = available - n
        end
        drain_frames()
        if outcome then break end

        if K.ffiutil.isSubProcessDone(pid) then
            -- The child is gone: whatever it still wrote is in the pipe until EOF.
            reader.feed(K.ffiutil.readAllFromFD(read_fd))
            read_fd = nil
            drain_frames()
            if not outcome then outcome, value = "failed", "background job ended without a result" end
            break
        end

        if os.time() > deadline then
            kill_and_collect()
            outcome = "timeout"
        end
    end

    if read_fd and outcome == "done" then
        -- Result received while the child is still closing: collect it in the background.
        local fd, cpid = read_fd, pid
        read_fd = nil
        local collect
        collect = function()
            if K.ffiutil.isSubProcessDone(cpid) then
                K.ffiutil.readAllFromFD(fd)
            else
                K.UIManager:scheduleIn(1, collect)
            end
        end
        K.UIManager:scheduleIn(0.5, collect)
    end

    set_dismiss(trap, nil)
    return outcome, value
end

--- Waits `seconds` without blocking the UI. Returns false if the trap widget was tapped.
function M.sleep(seconds, trap)
    local co = coroutine.running()
    local UIManager = require("ui/uimanager")
    if not co then return true end
    set_dismiss(trap, function() coroutine.resume(co, false) end)
    local resume = function() coroutine.resume(co, true) end
    UIManager:scheduleIn(seconds, resume)
    local go_on = coroutine.yield()
    if not go_on then UIManager:unschedule(resume) end
    set_dismiss(trap, nil)
    return go_on and true or false
end

return M
