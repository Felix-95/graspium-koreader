-- graspium.koplugin tests: a minimal test runner.
-- Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later

local T = { passed = 0, failed = 0, failures = {} }

local function fmt(v)
    if type(v) == "string" then return string.format("%q", v) end
    return tostring(v)
end

function T.eq(actual, expected, msg)
    if actual ~= expected then
        error((msg or "values differ") .. ": expected " .. fmt(expected) .. ", got " .. fmt(actual), 2)
    end
end

function T.ok(v, msg)
    if not v then error(msg or "expected a true value", 2) end
end

function T.contains(haystack, needle, msg)
    if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
        error((msg or "missing text") .. ": " .. fmt(needle) .. " not in " .. fmt(haystack), 2)
    end
end

function T.test(name, fn)
    local ok, err = xpcall(fn, debug.traceback)
    if ok then
        T.passed = T.passed + 1
        io.write("  pass  ", name, "\n")
    else
        T.failed = T.failed + 1
        table.insert(T.failures, name)
        io.write("  FAIL  ", name, "\n        ", tostring(err):gsub("\n", "\n        "), "\n")
    end
end

function T.done(label)
    io.write(string.format("%s: %d passed, %d failed\n", label, T.passed, T.failed))
    os.exit(T.failed == 0 and 0 or 1)
end

--- Adds the plugin folder and tests/lib to package.path. `here` is the test file's directory.
function T.setup_paths(here)
    package.path = here .. "/../graspium.koplugin/?.lua;" .. here .. "/lib/?.lua;" .. package.path
end

return T
