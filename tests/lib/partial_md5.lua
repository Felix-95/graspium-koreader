--[[
graspium.koplugin tests: KOReader's partial MD5 of a file (the book fingerprint), outside KOReader.
Copyright (C) 2026 Graspium
Portions copyright (C) the KOReader authors and contributors (https://github.com/koreader/koreader)
SPDX-License-Identifier: AGPL-3.0-only

The sampling loop is adapted from KOReader's util.partialMD5 (frontend/util.lua, AGPL-3.0,
https://github.com/koreader/koreader), so this file is licensed like KOReader (see NOTICE): 1 KiB samples at offsets lshift(1024, 2*i) for i = -1..10,
where LuaJIT's bit.lshift(1024, -2) wraps to 0. The MD5 of the samples is taken by the system's
`md5 -q` (macOS) or `md5sum`, because there is no MD5 in plain LuaJIT.
]]

local bit = require("bit")

local M = {}

function M.samples(path)
    local f = assert(io.open(path, "rb"))
    local parts = {}
    for i = -1, 10 do
        f:seek("set", bit.lshift(1024, 2 * i))
        local s = f:read(1024)
        if not s then break end
        parts[#parts + 1] = s
    end
    f:close()
    return table.concat(parts)
end

function M.of(path, tmpdir)
    local tmp = (tmpdir or "/tmp") .. "/graspium-pmd5-" .. os.time()
    local f = assert(io.open(tmp, "wb"))
    f:write(M.samples(path))
    f:close()
    local p = io.popen("(md5 -q '" .. tmp .. "' 2>/dev/null || md5sum '" .. tmp .. "' | cut -d' ' -f1)")
    local out = p:read("*a")
    p:close()
    os.remove(tmp)
    return (out:gsub("%s+", ""))
end

return M
