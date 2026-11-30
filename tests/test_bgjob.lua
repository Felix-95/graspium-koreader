--[[
graspium.koplugin: tests of the background-job loop (graspium_bgjob.lua) with a simulated fork.
Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later

The real loop forks KOReader and reads a pipe; here the "child" runs in-process and its output
trickles out a few bytes per poll, the UI loop is a virtual scheduler, and the parent runs in a
coroutine exactly as under Trapper:wrap. This checks the loop's logic (progress before result,
cancel by tapping, deadline, a child that dies without result, the inline fallback). It does not
check fork(), pipes or ioctl on a real reader.
]]

local here = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."
local T = dofile(here .. "/lib/testlib.lua")
T.setup_paths(here)

local json = require("graspium_json")
local Bgjob = require("graspium_bgjob")

-- Virtual UI loop
local tasks = {}
local UIManager = {}
function UIManager:scheduleIn(sec, fn) table.insert(tasks, { at = sec, fn = fn }) end
function UIManager:unschedule(fn)
    for i = #tasks, 1, -1 do if tasks[i].fn == fn then table.remove(tasks, i) end end
end
local function run_loop(max_steps, on_step)
    for step = 1, max_steps or 1000 do
        if #tasks == 0 then return step end
        table.sort(tasks, function(a, b) return a.at < b.at end)
        local t = table.remove(tasks, 1)
        t.fn()
        if on_step then on_step(step) end
    end
end

-- Simulated subprocess: the child's output is delivered `rate` bytes per poll.
local sim
local function fake_env()
    local ffi = {
        new = function() return {} end,
        string = function(buf, n) return buf.data:sub(1, n) end,
    }
    local C = {
        read = function(_, buf, n)
            local chunk = sim.pipe:sub(1, n)
            sim.pipe = sim.pipe:sub(n + 1)
            buf.data = chunk
            return #chunk
        end,
        close = function() end,
    }
    local ffiutil = {
        runInSubProcess = function(func)
            if sim.fork_fails then return false, "fork failed" end
            sim.child = func
            func(4242, "WFD")
            return 4242, "RFD"
        end,
        writeToFD = function(_, data) sim.written = sim.written .. data end,
        getNonBlockingReadSize = function()
            -- release up to `rate` more bytes from what the child wrote into the readable pipe
            local take = sim.written:sub(1, sim.rate)
            sim.written = sim.written:sub(sim.rate + 1)
            sim.pipe = sim.pipe .. take
            return #sim.pipe
        end,
        isSubProcessDone = function() return sim.exited and #sim.written == 0 end,
        readAllFromFD = function()
            local all = sim.pipe .. sim.written
            sim.pipe, sim.written = "", ""
            return all
        end,
        terminateSubProcess = function() sim.killed = true; sim.exited = true end,
    }
    return { ffi = ffi, C = C, ffiutil = ffiutil, UIManager = UIManager, json = json,
        logger = { warn = function() end, dbg = function() end } }
end
Bgjob._ko_override = fake_env
package.loaded["ui/uimanager"] = UIManager

local function reset(rate)
    tasks = {}
    sim = { pipe = "", written = "", rate = rate or 7, exited = true }
end

local function run_in_coroutine(fn)
    local result = {}
    local co = coroutine.create(function() result.v = { fn() } end)
    assert(coroutine.resume(co))
    return result, co
end

print("Background job loop")

T.test("progress frames arrive before the result, in order", function()
    reset(5)
    local seen = {}
    local result = run_in_coroutine(function()
        return Bgjob.run(function(emit)
            emit({ sent = 10, total = 100 })
            emit({ sent = 100, total = 100 })
            return { code = 200, body = '{"answer":"ok"}' }
        end, { on_progress = function(v) seen[#seen + 1] = v.sent end, timeout = 60 })
    end)
    run_loop(500)
    T.eq(result.v[1], "done")
    T.eq(result.v[2].code, 200)
    T.eq(result.v[2].body, '{"answer":"ok"}')
    T.eq(table.concat(seen, ","), "10,100")
    T.eq(#tasks, 0, "nothing left scheduled")
end)

T.test("tapping the wait message cancels and kills the child", function()
    reset(1) -- slow pipe: the result is still in transit when the user taps
    local trap = {}
    local result = run_in_coroutine(function()
        return Bgjob.run(function() return string.rep("x", 200) end, { trap = trap, timeout = 60 })
    end)
    run_loop(3)
    T.ok(type(trap.dismiss_callback) == "function", "cancel callback attached")
    trap.dismiss_callback()
    T.eq(result.v[1], "cancelled")
    T.ok(sim.killed, "child killed")
    T.eq(trap.dismiss_callback, nil, "callback removed after the job")
    run_loop(50) -- the collector runs and stops
end)

T.test("a replaceable trap object gets the callback through setDismissCallback", function()
    reset(1)
    local trap = { setDismissCallback = function(self, fn) self.cb = fn end }
    local result = run_in_coroutine(function()
        return Bgjob.run(function() return string.rep("y", 300) end, { trap = trap, timeout = 60 })
    end)
    run_loop(2)
    T.ok(trap.cb)
    trap.cb()
    T.eq(result.v[1], "cancelled")
    T.eq(trap.cb, nil)
end)

T.test("deadline passed: timeout, child killed", function()
    reset(1)
    local result = run_in_coroutine(function()
        return Bgjob.run(function() return string.rep("z", 500) end, { timeout = -1 })
    end)
    run_loop(20)
    T.eq(result.v[1], "timeout")
    T.ok(sim.killed)
end)

T.test("child error is reported as failed with its message", function()
    reset(50)
    local result = run_in_coroutine(function()
        return Bgjob.run(function() error("socket exploded") end, { timeout = 60 })
    end)
    run_loop(100)
    T.eq(result.v[1], "failed")
    T.contains(result.v[2], "socket exploded")
end)

T.test("child that exits without writing anything is failed, not a hang", function()
    reset(50)
    Bgjob._ko_override = function()
        local env = fake_env()
        env.ffiutil.runInSubProcess = function() return 4242, "RFD" end -- child wrote nothing
        return env
    end
    local result = run_in_coroutine(function() return Bgjob.run(function() return 1 end, {}) end)
    run_loop(100)
    Bgjob._ko_override = fake_env
    T.eq(result.v[1], "failed")
end)

T.test("fork failure falls back to running inline", function()
    reset(50)
    sim.fork_fails = true
    local progress = 0
    local result = run_in_coroutine(function()
        return Bgjob.run(function(emit) emit(1); return "inline" end, { on_progress = function() progress = progress + 1 end })
    end)
    T.eq(result.v[1], "done")
    T.eq(result.v[2], "inline")
    T.eq(progress, 1)
end)

T.test("outside a coroutine it runs inline", function()
    reset(50)
    local status, value = Bgjob.run(function() return { ok = true } end, {})
    T.eq(status, "done")
    T.eq(value.ok, true)
end)

T.test("sleep returns false when tapped, true when the time is up", function()
    reset()
    local trap = {}
    local r1 = run_in_coroutine(function() return Bgjob.sleep(5, trap) end)
    trap.dismiss_callback()
    T.eq(r1.v[1], false)
    local r2 = run_in_coroutine(function() return Bgjob.sleep(5, trap) end)
    run_loop(5)
    T.eq(r2.v[1], true)
    T.eq(trap.dismiss_callback, nil)
end)

T.done("background job tests")
