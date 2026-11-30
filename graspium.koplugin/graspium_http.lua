--[[
graspium.koplugin: HTTP transport on the reader (LuaSocket + LuaSec as bundled with KOReader).

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

Implements the `transport(req)` contract of graspium_api.lua. It is called inside a background
subprocess (graspium_bgjob.lua), so a slow network never blocks the reader's UI. Timeouts follow
KOReader's own socketutil (the same mechanism the OPDS and Wikipedia code uses).
]]

local http = require("socket.http")
local ltn12 = require("ltn12")
local socket = require("socket")
local socketutil = require("socketutil")

local M = {}

-- Certificates. LuaSec's own https module does not check the server's certificate (its default
-- is verify = "none", luasec src/https.lua), and LuaSec never compares the certificate with the
-- host name. So every https request here goes through `verified_create` below: the chain is
-- checked against KOReader's CA bundle and the certificate must name the host of the URL.
-- KOReader ships Mozilla's CA list as data/ca-bundle.crt in its own folder, which is the working
-- directory of the KOReader process (koreader-base: thirdparty/certifi, also used by its libcurl).
M.CA_FILE = "data/ca-bundle.crt"

-- The most a reply may hold in memory (JSON, answers). A book download goes to a file and is
-- capped by req.max_bytes, or MAX_DOWNLOAD_BYTES when the caller gives none.
M.MAX_BODY_BYTES = 16 * 1024 * 1024
M.MAX_DOWNLOAD_BYTES = 200 * 1024 * 1024

--- Whether a certificate name (a SAN dNSName, possibly "*.example.com") covers `host`.
-- A wildcard stands for exactly one leftmost label and never for a top-level domain alone.
function M.hostMatches(pattern, host)
    if type(pattern) ~= "string" or type(host) ~= "string" or pattern == "" or host == "" then return false end
    pattern, host = pattern:lower(), host:lower()
    if pattern == host then return true end
    local rest = pattern:match("^%*%.(.+)$")
    if not rest or not rest:find(".", 1, true) then return false end
    local label, host_rest = host:match("^([^%.]+)%.(.+)$")
    return label ~= nil and host_rest == rest
end

--- Whether the certificate's subjectAltName entries (LuaSec: cert:extensions()["2.5.29.17"])
-- name `host`. No fallback to the subject's CN: every publicly trusted certificate has SANs.
function M.sanMatchesHost(san, host)
    if type(san) ~= "table" then return false end
    for _, name in ipairs(type(san.dNSName) == "table" and san.dNSName or {}) do
        if M.hostMatches(name, host) then return true end
    end
    local bare = host:match("^%[(.*)%]$") or host
    for _, ip in ipairs(type(san.iPAddress) == "table" and san.iPAddress or {}) do
        if type(ip) == "string" and ip:lower() == bare:lower() then return true end
    end
    return false
end

--- A LuaSocket `create` function for one https request to `host`. Adapted from LuaSec 1.3.2,
-- src/https.lua, tcp() (Copyright (C) 2009-2023 PUC-Rio, MIT licence, see NOTICE), with
-- verification on and a host name check added.
local function verified_create(host)
    local params = {
        mode = "client",
        protocol = "any",
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
        verify = "peer",
        cafile = M.CA_FILE,
    }
    return function()
        local ssl = require("ssl")
        local https = require("ssl.https")
        local conn = {}
        conn.sock = socket.try(socket.tcp())
        local st = getmetatable(conn.sock).__index.settimeout
        function conn:settimeout()
            return st(self.sock, https.TIMEOUT)
        end
        function conn:connect(connect_host, port)
            socket.try(self.sock:connect(connect_host, port))
            self.sock = socket.try(ssl.wrap(self.sock, params))
            self.sock:sni(host)
            self.sock:settimeout(https.TIMEOUT)
            socket.try(self.sock:dohandshake())
            local cert = self.sock:getpeercertificate()
            local ok, exts = pcall(function() return cert:extensions() end)
            if not (ok and type(exts) == "table" and M.sanMatchesHost(exts["2.5.29.17"], host)) then
                pcall(self.sock.close, self.sock)
                socket.try(nil, "certificate does not name " .. host)
            end
            local mt = getmetatable(self.sock).__index
            for name, method in pairs(mt) do
                if type(method) == "function" then
                    self[name] = function(s, ...) return method(s.sock, ...) end
                end
            end
            return 1
        end
        return conn
    end
end

--- Wraps an ltn12 sink so that more than `max` bytes end the transfer with an error.
local function capped(sink, max)
    local got = 0
    return function(chunk, err)
        if chunk then
            got = got + #chunk
            if got > max then return nil, "reply too large" end
        end
        return sink(chunk, err)
    end
end

-- Seconds. The answer of an AI request can take a while before the first byte arrives, so the
-- per-read timeout is generous; the background job itself enforces the hard overall limit.
M.TIMEOUTS = {
    default = { block = 20, total = 60 },
    ask = { block = 90, total = 120 },
    upload = { block = 60, total = 600 },
    download = { block = 30, total = 900 },
    -- On close and before sleep, when nothing may wait long (KOReader's sleep runs ~15 s later).
    quick = { block = 4, total = 8 },
}

local function read_small(path)
    local f = io.open(path, "rb")
    if not f then return "" end
    local s = f:read(64 * 1024) or ""
    f:close()
    return s
end

--- req: method, url, headers, body | (open_source, length), timeouts (one of M.TIMEOUTS),
--       on_sent(bytes_sent, total) optional progress callback for streamed bodies,
--       sink_path (a download) with max_bytes (its cap; default MAX_DOWNLOAD_BYTES).
function M.transport(req)
    local t = req.timeouts or M.TIMEOUTS.default
    local scheme, host = tostring(req.url):match("^(%a[%w+.-]*)://([^/?#]*)")
    scheme = scheme and scheme:lower()
    if scheme ~= "https" and scheme ~= "http" then return nil, nil, nil, "unsupported URL" end
    -- No user info ("a@b" would send the request to b); then without the port: "[::1]:8080" ->
    -- "[::1]", "host:443" -> "host".
    if not host or host:find("@", 1, true) then return nil, nil, nil, "unsupported URL" end
    host = host:match("^(%[[^%]]*%])") or host:match("^([^:]*)")
    if not host or host == "" then return nil, nil, nil, "unsupported URL" end
    local create
    if scheme == "https" then
        local f = io.open(M.CA_FILE, "rb")
        if not f then return nil, nil, nil, "certificate bundle missing: " .. M.CA_FILE end
        f:close()
        create = verified_create(host)
    end
    local response = {}
    local source
    if req.open_source then
        local inner = req.open_source()
        local sent = 0
        local on_sent = req.on_sent
        source = function()
            local chunk, err = inner()
            if chunk and on_sent then
                sent = sent + #chunk
                on_sent(sent, req.length)
            end
            return chunk, err
        end
    elseif req.body then
        source = ltn12.source.string(req.body)
    end

    -- A download is streamed into `<dest>.part` (KOReader's own file sink with the total timeout,
    -- frontend/socketutil.lua:118-140), renamed to `<dest>` only after a complete 200, so a cut
    -- download never looks like a book. An error answer is small JSON and is read back as body.
    local sink, part, fh
    if req.sink_path then
        part = req.sink_path .. ".part"
        local ferr
        fh, ferr = io.open(part, "wb")
        if not fh then return nil, nil, nil, "cannot write " .. part .. ": " .. tostring(ferr) end
        sink = capped(socketutil.file_sink(fh), tonumber(req.max_bytes) or M.MAX_DOWNLOAD_BYTES)
    else
        sink = capped(socketutil.table_sink(response), M.MAX_BODY_BYTES)
    end

    socketutil:set_timeout(t.block, t.total)
    local ok, code, headers, status = pcall(function()
        return socket.skip(1, http.request{
            url = req.url,
            method = req.method,
            headers = req.headers,
            source = source,
            sink = sink,
            redirect = false,
            create = create,
        })
    end)
    socketutil:reset_timeout()
    if fh then pcall(fh.close, fh) end

    if not ok or type(code) ~= "number" then
        if part then os.remove(part) end
        -- LuaSocket returns nil plus an error string ("timeout", "closed", host not found ...).
        return nil, nil, nil, tostring(not ok and code or (headers or code))
    end
    if part then
        if code == 200 then
            local expected = tonumber(headers and (headers["content-length"] or headers["Content-Length"]))
            local f = io.open(part, "rb")
            local got = f and f:seek("end") or -1
            if f then f:close() end
            if expected and got ~= expected then
                os.remove(part)
                return nil, nil, nil, "download incomplete (" .. tostring(got) .. " of " .. tostring(expected) .. " bytes)"
            end
            local renamed, rerr = os.rename(part, req.sink_path)
            if not renamed then
                os.remove(part)
                return nil, nil, nil, "cannot rename download: " .. tostring(rerr)
            end
            return code, headers or {}, "", status
        end
        local body = read_small(part)
        os.remove(part)
        return code, headers or {}, body, status
    end
    return code, headers or {}, table.concat(response), status
end

return M
