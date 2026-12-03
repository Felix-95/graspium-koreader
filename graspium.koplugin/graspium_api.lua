--[[
graspium.koplugin: the Graspium plugin API client, without any KOReader dependency.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

This module only builds requests and reads responses. The network itself is a `transport`
function handed in by the caller (graspium_http.lua on a reader, a curl transport in the tests):

    transport(req) -> status, headers, body, err
      req.method, req.url, req.headers
      req.body                (string)            for JSON requests
      req.source, req.length  (ltn12-style source) for the streamed book upload
      req.sink_path           (string)            a download: the body goes to this file, never
                                                  into memory; the transport returns body ""

Every endpoint is one function that returns a request table; `Client:call(req)` sends it and
turns the reply into `data` or `nil, err` where err = { code, message, status, retry_after }.
The HTTP contract this follows is documented in ../README.md ("What leaves your reader").
]]

local json = require("graspium_json")

local M = {}

M.API_PATH = "/api/koreader/plugin/v1"
-- The largest book file the reader may send (POST /books): the server accepts up to 30 MiB, and
-- the plugin checks before it starts the upload.
M.MAX_UPLOAD_BYTES = 30 * 1024 * 1024
M.DEFAULT_BASE_URL = "https://graspium.com"

-- Plain-language fallbacks when the server sends no `message`. The caller translates them.
M.FALLBACK_MESSAGES = {
    network = "Could not reach Graspium. Check that Wi-Fi is on and try again.",
    timeout = "Graspium took too long to answer. Please try again.",
    unauthorized = "This reader is no longer connected to Graspium. Connect it again with a new code.",
    invalid_code = "That code did not work. Codes are valid for 10 minutes and only once.",
    book_unknown = "Graspium does not have this book yet",
    book_not_ready = "Graspium is still preparing this book. Try again in a minute.",
    limit_reached = "You have reached your Graspium limit for now",
    rate_limited = "Too many requests. Wait a moment and try again.",
    too_large = "This book file is too large to send from the reader (30 MB at most)",
    bad_request = "Graspium could not understand the request",
    server = "Graspium had a problem answering. Please try again later.",
    server_error = "Graspium had a problem answering. Please try again later.",
    answer_failed = "Graspium could not answer right now. Please try again later.",
    bad_response = "Graspium sent an answer the plugin could not read",
    -- Pairing with a QR code (RFC 8628 names) and the paired download's claim.
    authorization_pending = "Waiting for you to approve this reader on your phone.",
    slow_down = "Checking a little less often.",
    access_denied = "Connecting was refused on your phone. Nothing was connected.",
    expired_token = "This QR code has expired. Start again with a new one.",
    invalid_claim = "This plugin download cannot connect any more. Connect with a QR code or a code from Graspium, Settings > KOReader.",
}

local STATUS_TO_CODE = {
    -- No 403: the API never sends one, and a proxy's or firewall's 403 must not make the plugin
    -- forget its token (an `unauthorized` error disconnects the reader).
    [400] = "bad_request", [401] = "unauthorized", [402] = "limit_reached",
    [404] = "book_unknown", [409] = "book_not_ready", [413] = "too_large", [429] = "rate_limited",
    [503] = "server_error",
}

local function trim_slash(s)
    return (s:gsub("/+$", ""))
end

local function header(headers, name)
    if type(headers) ~= "table" then return nil end
    local lname = name:lower()
    for k, v in pairs(headers) do
        if type(k) == "string" and k:lower() == lname then return v end
    end
end
M.header = header

--- True for a host on this machine or the local network, the only places plain http may go.
local function is_local_host(host)
    host = (host or ""):lower()
    -- "10.0.0.1:80@evil.example" is evil.example with user info: never local.
    if host:find("@", 1, true) then return false end
    if host == "localhost" or host:match("%.localhost$") or host:match("%.local$") or host == "[::1]" then
        return true
    end
    local parts = { host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$") }
    if #parts ~= 4 then return false end
    -- Plain decimal only: the C library reads "0127" as octal (87), "0x7f" as hex.
    for _, p in ipairs(parts) do
        if not (p == "0" or p:match("^[1-9]%d?%d?$")) or tonumber(p) > 255 then return false end
    end
    local a, b = tonumber(parts[1]), tonumber(parts[2])
    return a == 127 or a == 10 or (a == 192 and b == 168) or (a == 172 and b >= 16 and b <= 31)
end

--- Normalises a base URL typed by the user: trims spaces and trailing slashes, adds https://.
-- Plain http only for a local development server; any other host gets https, so the pairing
-- code and the token never cross the internet unencrypted.
function M.normalizeBaseUrl(url)
    if type(url) ~= "string" then return M.DEFAULT_BASE_URL end
    url = url:gsub("^%s+", ""):gsub("%s+$", "")
    if url == "" then return M.DEFAULT_BASE_URL end
    if not url:match("^[Hh][Tt][Tt][Pp][Ss]?://") then url = "https://" .. url end
    local rest = url:match("^[Hh][Tt][Tt][Pp]://(.*)$")
    if rest then
        local authority = rest:match("^([^/?#]*)") or ""
        local host = authority:find("@", 1, true) and authority
            or authority:match("^(%[[^%]]*%])") or authority:match("^([^:]*)")
        if not is_local_host(host) then url = "https://" .. rest end
    end
    return trim_slash(url)
end

--- Pairing codes: 8 characters, typed on an e-ink keyboard. Uppercase, drop spaces and dashes.
function M.normalizeCode(code)
    if type(code) ~= "string" then return nil end
    code = code:upper():gsub("[%s%-]", "")
    if not code:match("^[A-Z0-9]+$") or #code ~= 8 then return nil end
    return code
end

-- Reading the reply -----------------------------------------------------------------------------

-- A reply nested deeper than this is refused before it reaches the JSON decoder (KOReader's
-- rapidjson parses recursively; the API's deepest reply is 4 levels).
M.MAX_JSON_DEPTH = 64

--- The deepest nesting of [ and { in a JSON text, outside strings. Stops early once past `limit`.
function M.jsonDepth(s, limit)
    local depth, max, pos = 0, 0, 1
    while true do
        local i, _, c = s:find('([%[%]{}"])', pos)
        if not i then return max end
        if c == '"' then
            local j = i + 1
            while true do
                local q = s:find('["\\]', j)
                if not q then return max end
                if s:byte(q) == 92 then
                    j = q + 2
                else
                    j = q + 1
                    break
                end
            end
            pos = j
        else
            if c == "[" or c == "{" then
                depth = depth + 1
                if depth > max then
                    max = depth
                    if limit and max > limit then return max end
                end
            else
                depth = depth - 1
            end
            pos = i + 1
        end
    end
end

local function decode(s)
    if M.jsonDepth(s, M.MAX_JSON_DEPTH) > M.MAX_JSON_DEPTH then error("json: nested too deep") end
    return json.decode(s)
end

--- Server-Sent Events body (`data: {"delta": "..."}` lines, ended by `data: [DONE]`) to text.
-- `data: {"reset": true}` discards the text so far (the answer starts over); an error event
-- `data: {"error": "<code>", "message": "..."}` makes the whole reply an error. Also accepts a
-- final `data: {"answer": ...}` event.
function M.parseSSE(body)
    local parts, final, err = {}, nil, nil
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
        line = line:gsub("\r$", "")
        local payload = line:match("^data:%s?(.*)$")
        if payload and payload ~= "" then
            if payload == "[DONE]" then break end
            local ok, ev = pcall(decode, payload)
            if ok and type(ev) == "table" then
                if ev.reset == true then
                    parts = {}
                elseif type(ev.delta) == "string" then
                    parts[#parts + 1] = ev.delta
                elseif type(ev.answer) == "string" then
                    final = ev
                elseif ev.error ~= nil and not json.isnull(ev.error) then
                    err = ev
                end
            end
        end
    end
    if err then return nil, err end
    if final then return final end
    return { answer = table.concat(parts) }
end

local function make_error(code, status, server_message, retry_after)
    local message = server_message
    if type(message) ~= "string" or message == "" then message = nil end
    return {
        code = code,
        status = status,
        message = message, -- the server's own sentence, shown as-is when present
        fallback = M.FALLBACK_MESSAGES[code] or M.FALLBACK_MESSAGES.server,
        retry_after = tonumber(retry_after),
    }
end
M.makeError = make_error

--- Turns a transport result into `data` or `nil, err`.
function M.parseResponse(status, headers, body, transport_err)
    if not status or type(status) ~= "number" then
        local te = tostring(transport_err or status or "")
        if te:find("timeout", 1, true) then return nil, make_error("timeout", nil) end
        -- A reply or download over its cap (graspium_http.lua): this item failed, the network is fine.
        if te:find("reply too large", 1, true) then return nil, make_error("reply_too_large", nil) end
        return nil, make_error("network", nil)
    end
    body = body or ""
    local ctype = (header(headers, "content-type") or ""):lower()
    local data
    if ctype:find("text/event-stream", 1, true) then
        local sse, sse_err = M.parseSSE(body)
        if not sse then
            return nil, make_error(sse_err.error or "server", status, sse_err.message)
        end
        data = sse
    elseif body ~= "" then
        local ok, decoded = pcall(decode, body)
        if ok then data = decoded end
    end
    if status >= 200 and status < 300 then
        if body ~= "" and data == nil then
            return nil, make_error("bad_response", status)
        end
        return data or {}
    end
    local code = STATUS_TO_CODE[status] or "server"
    local server_message
    if type(data) == "table" then
        if type(data.error) == "string" and M.FALLBACK_MESSAGES[data.error] then code = data.error end
        server_message = data.message
    end
    local err = make_error(code, status, server_message, header(headers, "retry-after"))
    -- `slow_down` and `authorization_pending` say how long to wait before the next poll.
    if type(data) == "table" and tonumber(data.interval) then err.interval = tonumber(data.interval) end
    return nil, err
end

-- Multipart upload, streamed from disk -------------------------------------------------------------

local CHUNK = 64 * 1024

local function quote_field(s)
    return (tostring(s):gsub('[\r\n"]', function(c) return c == '"' and "%22" or " " end))
end

--- Builds a multipart/form-data body whose file part is read from disk in 64 KiB chunks.
-- Returns { boundary, content_type, length, open_source } where open_source() returns a fresh
-- ltn12-style source (a function returning the next chunk, or nil at the end). The file is never
-- held in memory as a whole. `fields` is an ordered list of { name, value }.
-- `file` = { field, path, filename, content_type, size }.
function M.multipart(fields, file, boundary)
    boundary = boundary or ("graspium-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999)))
    local head = {}
    for _, f in ipairs(fields) do
        head[#head + 1] = "--" .. boundary .. "\r\n"
            .. 'Content-Disposition: form-data; name="' .. quote_field(f[1]) .. '"\r\n\r\n'
            .. tostring(f[2] or "") .. "\r\n"
    end
    head[#head + 1] = "--" .. boundary .. "\r\n"
        .. 'Content-Disposition: form-data; name="' .. quote_field(file.field) .. '"; filename="'
        .. quote_field(file.filename) .. '"\r\n'
        .. "Content-Type: " .. (file.content_type or "application/octet-stream") .. "\r\n\r\n"
    local preamble = table.concat(head)
    local epilogue = "\r\n--" .. boundary .. "--\r\n"
    local length = #preamble + file.size + #epilogue

    local function open_source()
        local stage, fh = 1, nil
        return function()
            if stage == 1 then
                stage = 2
                return preamble
            elseif stage == 2 then
                if not fh then
                    local err
                    fh, err = io.open(file.path, "rb")
                    if not fh then
                        stage = 4
                        return nil, "cannot open file: " .. tostring(err)
                    end
                end
                local chunk = fh:read(CHUNK)
                if chunk then return chunk end
                fh:close()
                fh = nil
                stage = 3
                return epilogue
            end
            return nil
        end
    end

    return {
        boundary = boundary,
        content_type = "multipart/form-data; boundary=" .. boundary,
        length = length,
        open_source = open_source,
        chunk_size = CHUNK,
    }
end

-- The client ----------------------------------------------------------------------------------------

local Client = {}
Client.__index = Client

--- opts: base_url, token, transport, plugin_version, user_agent
function M.new(opts)
    local self = setmetatable({}, Client)
    self.base_url = M.normalizeBaseUrl(opts.base_url)
    self.token = opts.token
    self.transport = opts.transport
    self.plugin_version = opts.plugin_version or "0"
    self.user_agent = opts.user_agent
    return self
end

function Client:url(path)
    return self.base_url .. M.API_PATH .. path
end

function Client:headers(extra, with_auth)
    local h = {
        ["Accept"] = "application/json",
        ["Accept-Encoding"] = "identity",
    }
    if self.user_agent then h["User-Agent"] = self.user_agent end
    -- The device token travels in its own header, never as
    -- `Authorization: Bearer` (that one is reserved for Graspium web sessions).
    if with_auth ~= false and self.token then h["X-Graspium-Token"] = self.token end
    for k, v in pairs(extra or {}) do h[k] = v end
    return h
end

function Client:jsonRequest(method, path, body, with_auth)
    local req = {
        method = method,
        url = self:url(path),
        headers = self:headers(nil, with_auth),
    }
    if body ~= nil then
        req.body = json.encode(body)
        req.headers["Content-Type"] = "application/json"
        req.headers["Content-Length"] = tostring(#req.body)
    end
    return req
end

local function nn(v)
    if v == nil then return json.null end
    return v
end

local function position_body(p)
    p = p or {}
    local percent = tonumber(p.percent)
    if not percent and tonumber(p.page) and tonumber(p.pages) and tonumber(p.pages) > 0 then
        percent = tonumber(p.page) / tonumber(p.pages)
    end
    -- percent is required by the server; clamp to 0..1.
    percent = math.max(0, math.min(1, percent or 0))
    return {
        percent = percent,
        xpointer = nn(p.xpointer),
        page = nn(p.page),
        pages = nn(p.pages),
    }
end
M.positionBody = position_body

-- Endpoint builders. Each returns a request table for Client:call or a background job.

function Client:pairRequest(code, device_name, device_model)
    return self:jsonRequest("POST", "/pair", {
        code = code,
        device_name = nn(device_name),
        device_model = nn(device_model),
        plugin_version = self.plugin_version,
    }, false)
end

--- Pairing with a QR code: open a request (POST /device/code, no token). The answer holds the
-- secret device code to poll with and the short user code plus link the reader shows.
function Client:deviceCodeRequest(device_name, device_model, language)
    return self:jsonRequest("POST", "/device/code", {
        device_name = nn(device_name),
        device_model = nn(device_model),
        plugin_version = self.plugin_version,
        language = nn(language),
    }, false)
end

--- One poll (POST /device/token, no token): an error `authorization_pending` / `slow_down` /
-- `access_denied` / `expired_token`, or the same answer as /pair.
function Client:deviceTokenRequest(device_code)
    return self:jsonRequest("POST", "/device/token", { device_code = device_code }, false)
end

--- A plugin downloaded already paired trades the claim from its zip (POST /claim, no token) for
-- the same answer as /pair.
function Client:claimRequest(claim, device_name, device_model)
    return self:jsonRequest("POST", "/claim", {
        claim = claim,
        device_name = nn(device_name),
        device_model = nn(device_model),
        plugin_version = self.plugin_version,
    }, false)
end

function Client:meRequest()
    return self:jsonRequest("GET", "/me")
end

function Client:unpairRequest()
    return self:jsonRequest("DELETE", "/session")
end

--- book = { fingerprint, title, authors, size }, position = { percent, xpointer, page, pages }
function Client:resolveRequest(book, position)
    return self:jsonRequest("POST", "/book/resolve", {
        fingerprint = book.fingerprint,
        title = nn(book.title),
        authors = nn(book.authors),
        file_size = nn(book.file_size or book.size),
        position = position_body(position),
    })
end

--- q = { fingerprint, position, mode = ask|explain|recap, selection, question, language, format }
-- format "rich" (0.5.0): the reply adds `answer_html` (bold and italics, see graspium_rich.lua);
-- without it the server answers plain text only, as for 0.4.0.
function Client:askRequest(q)
    if q.mode ~= "ask" and q.mode ~= "explain" and q.mode ~= "recap" then
        error("graspium_api: unknown mode " .. tostring(q.mode))
    end
    local selection, question = q.selection, q.question
    if q.mode == "recap" then selection, question = nil, nil end
    if q.mode == "explain" then question = nil end
    return self:jsonRequest("POST", "/ask", {
        fingerprint = q.fingerprint,
        position = position_body(q.position),
        mode = q.mode,
        selection = nn(selection),
        question = nn(question),
        language = nn(q.language),
        format = q.format,
    })
end

--- The book's wait animation (0.6.0): `version` is the one the reader has cached (or nil); the
-- server answers {ready:true, version, motif, size, frames}, {ready:true, version, unchanged:true}
-- or {ready:false, status}.
function Client:waitAnimationRequest(fingerprint, version)
    return self:jsonRequest("POST", "/wait-animation", {
        fingerprint = fingerprint,
        version = nn(version),
    })
end

--- book = { fingerprint, title, authors, path, size, filename }
function Client:uploadRequest(book)
    local mp = M.multipart({
        { "fingerprint", book.fingerprint },
        { "title", book.title or "" },
        { "authors", book.authors or "" },
    }, {
        field = "file",
        path = book.path,
        filename = book.filename or "book.epub",
        content_type = "application/epub+zip",
        size = book.size,
    })
    local req = {
        method = "POST",
        url = self:url("/books"),
        headers = self:headers({
            ["Content-Type"] = mp.content_type,
            ["Content-Length"] = tostring(mp.length),
        }),
        length = mp.length,
        open_source = mp.open_source,
    }
    return req
end

local function urlencode(s)
    return (tostring(s):gsub("[^%w%-_%.~]", function(c) return string.format("%%%02X", c:byte()) end))
end

--- Graspium's reading position of a book (GET /position): { known, book_id, position | null }.
function Client:positionGetRequest(fingerprint)
    return self:jsonRequest("GET", "/position?fingerprint=" .. urlencode(fingerprint))
end

--- The reader's position of a book (PUT /position) -> { known, book_id, status, word, updated_at_ms }.
--- age_s: seconds since the reader was there, for a position queued while offline (nil or 0: now).
function Client:positionPutRequest(fingerprint, position, age_s)
    age_s = tonumber(age_s)
    return self:jsonRequest("PUT", "/position", {
        fingerprint = fingerprint,
        position = position_body(position),
        age_s = (age_s and age_s > 0) and math.floor(age_s) or nil,
    })
end

--- The user's Graspium books (GET /library): { books = [{ id, title, author, fingerprint, size,
-- filename, updated_at }], total, truncated }.
function Client:libraryRequest()
    return self:jsonRequest("GET", "/library")
end

--- One book's file (GET /library/:id/file), streamed to `dest` by the transport: it writes
-- `dest .. ".part"` and renames it to `dest` only after a complete 200 (graspium_http.lua).
function Client:fileRequest(book_id, dest)
    local req = self:jsonRequest("GET", "/library/" .. urlencode(book_id) .. "/file")
    req.headers["Accept"] = "application/epub+zip, application/json"
    req.sink_path = dest
    return req
end

--- highlights: list in the contract shape (see graspium_annotations.lua)
function Client:syncRequest(fingerprint, highlights, last_sync)
    local list = {}
    for i, h in ipairs(highlights or {}) do
        list[i] = {
            client_id = h.client_id,
            text = h.text or "",
            note = nn(h.note),
            chapter = nn(h.chapter),
            pos0 = nn(h.pos0),
            pos1 = nn(h.pos1),
            page = nn(h.page),
            color = nn(h.color),
            created_at = nn(h.created_at),
            updated_at = nn(h.updated_at),
            deleted = h.deleted and true or false,
        }
        -- Set only for annotations that came from Graspium.
        if h.server_id ~= nil then list[i].server_id = tostring(h.server_id) end
    end
    return self:jsonRequest("POST", "/highlights/sync", {
        fingerprint = fingerprint,
        highlights = json.array(list),
        last_sync = nn(last_sync),
    })
end

--- Sends a request through the transport and parses the reply.
function Client:call(req)
    local status, headers, body, err = self.transport(req)
    return M.parseResponse(status, headers, body, err)
end

--- Plain sentence for an error, preferring the server's own message.
function M.errorText(err, translate)
    translate = translate or function(s) return s end
    if type(err) ~= "table" then return translate(M.FALLBACK_MESSAGES.server) end
    if err.message then return err.message end
    return translate(err.fallback or M.FALLBACK_MESSAGES.server)
end

M.Client = Client
return M
