--[[
graspium.koplugin tests: the `transport(req)` of graspium_api.lua, implemented with curl.
Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later

LuaSocket is not installed on the development machine, so the tests and protocol-check.lua send
the plugin's own request tables through curl. Everything above the socket (request building,
the streamed multipart source, response parsing) is the plugin's real code.

A streamed upload body is drained chunk by chunk from the plugin's ltn12-style source into a temp
file, and the largest chunk is recorded in M.stats.max_chunk, so a test can prove the file was
never read into memory as a whole.
]]

local M = { stats = { max_chunk = 0, chunks = 0 } }

local tmpdir = os.getenv("GRASPIUM_TEST_TMP") or "/tmp"
local counter = 0

local function tmpfile(tag)
    counter = counter + 1
    return string.format("%s/graspium-%d-%d-%s", tmpdir, os.time(), counter, tag)
end

local function sh_quote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function read_all(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

function M.transport(req)
    local body_path, out_path, hdr_path = nil, tmpfile("out"), tmpfile("hdr")
    if req.body then
        body_path = tmpfile("body")
        local f = assert(io.open(body_path, "wb"))
        f:write(req.body)
        f:close()
    elseif req.open_source then
        body_path = tmpfile("body")
        local f = assert(io.open(body_path, "wb"))
        local src = req.open_source()
        local sent = 0
        while true do
            local chunk, err = src()
            if not chunk then
                if err then f:close(); return nil, nil, nil, err end
                break
            end
            M.stats.chunks = M.stats.chunks + 1
            if #chunk > M.stats.max_chunk then M.stats.max_chunk = #chunk end
            sent = sent + #chunk
            if req.on_sent then req.on_sent(sent, req.length) end
            f:write(chunk)
        end
        f:close()
    end
    local timeout = (req.timeouts and req.timeouts.total) or 60
    local parts = { "curl -sS -X", sh_quote(req.method), "-D", sh_quote(hdr_path), "-o", sh_quote(out_path),
        "-w '%{http_code}'", "--max-time", tostring(timeout) }
    for k, v in pairs(req.headers or {}) do
        -- curl computes Content-Length from the file itself; our own value must agree with it,
        -- the mock checks the received length against the header it got.
        parts[#parts + 1] = "-H " .. sh_quote(k .. ": " .. v)
    end
    if body_path then parts[#parts + 1] = "--data-binary @" .. sh_quote(body_path) end
    parts[#parts + 1] = sh_quote(req.url)
    parts[#parts + 1] = "2>/dev/null"
    local p = io.popen(table.concat(parts, " "))
    local code = p:read("*a")
    p:close()
    local status = tonumber(code)
    local headers = {}
    local raw_headers = read_all(hdr_path) or ""
    -- Keep the last header block (after any 100-continue).
    for line in raw_headers:gmatch("[^\r\n]+") do
        if line:match("^HTTP/") then
            headers = {}
        else
            local k, v = line:match("^([^:]+):%s*(.*)$")
            if k then headers[k:lower()] = v end
        end
    end
    os.remove(hdr_path)
    if body_path then os.remove(body_path) end
    if not status or status == 0 then
        os.remove(out_path)
        return nil, nil, nil, "connection failed"
    end
    if req.sink_path then
        -- Like graspium_http.lua: the body goes to disk, renamed into place only after a full 200.
        M.stats.downloads = (M.stats.downloads or 0) + 1
        if status == 200 then
            local f = io.open(out_path, "rb")
            local got = f and f:seek("end") or -1
            if f then f:close() end
            local expected = tonumber(headers["content-length"])
            if expected and got ~= expected then
                os.remove(out_path)
                return nil, nil, nil, "download incomplete"
            end
            assert(os.rename(out_path, req.sink_path))
            return status, headers, "", nil
        end
    end
    local body = read_all(out_path) or ""
    os.remove(out_path)
    return status, headers, body, nil
end

return M
