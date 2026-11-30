--[[
graspium.koplugin: JSON adapter.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

On a reader this uses KOReader's bundled `rapidjson`. Outside KOReader (unit tests, the protocol
check) it falls back to the small pure-Lua codec below, so every caller sees one API:

    json.encode(value)   -> string
    json.decode(string)  -> value (raises on invalid input; call through pcall)
    json.null            -> sentinel that encodes as `null`
    json.array(t)        -> marks t as a JSON array, so an empty table encodes as `[]`
    json.isnull(v)       -> true for nil and for a decoded `null`
]]

local M = {}

local ok_rj, rapidjson = pcall(require, "rapidjson")
if ok_rj and type(rapidjson) == "table" and rapidjson.encode then
    M.null = rapidjson.null
    M.encode = function(v) return rapidjson.encode(v) end
    M.decode = function(s)
        local v, err = rapidjson.decode(s)
        if v == nil and err then error(err) end
        return v
    end
    M.array = function(t) return rapidjson.array(t or {}) end
    M.isnull = function(v) return v == nil or v == rapidjson.null end
    M.backend = "rapidjson"
    return M
end

-- Pure-Lua fallback. Written for this plugin; Lua 5.1 / LuaJIT semantics.

local NULL = setmetatable({}, { __tostring = function() return "null" end })
local ARRAY_MT = { __jsontype = "array" }

M.null = NULL
M.backend = "pure"
M.array = function(t) return setmetatable(t or {}, ARRAY_MT) end
M.isnull = function(v) return v == nil or v == NULL end

local escapes = {
    ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
    ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local function encode_string(s)
    return '"' .. s:gsub('[%c"\\]', function(c)
        return escapes[c] or string.format("\\u%04x", c:byte())
    end) .. '"'
end

local function is_array(t)
    if getmetatable(t) == ARRAY_MT then return true end
    local n = 0
    for k in pairs(t) do
        if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then return false end
        n = n + 1
    end
    return n > 0 and n == #t
end

local encode_value

local function encode_table(t, seen)
    if seen[t] then error("json: circular reference") end
    seen[t] = true
    local out = {}
    if is_array(t) then
        for i = 1, #t do out[#out + 1] = encode_value(t[i], seen) end
        seen[t] = nil
        return "[" .. table.concat(out, ",") .. "]"
    end
    local keys = {}
    for k in pairs(t) do
        if type(k) ~= "string" then error("json: object keys must be strings") end
        keys[#keys + 1] = k
    end
    table.sort(keys)
    for _, k in ipairs(keys) do
        out[#out + 1] = encode_string(k) .. ":" .. encode_value(t[k], seen)
    end
    seen[t] = nil
    return "{" .. table.concat(out, ",") .. "}"
end

encode_value = function(v, seen)
    local tv = type(v)
    if v == nil or v == NULL then return "null" end
    if tv == "boolean" then return v and "true" or "false" end
    if tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then error("json: cannot encode " .. tostring(v)) end
        if math.floor(v) == v and math.abs(v) < 2^53 then return string.format("%d", v) end
        return string.format("%.14g", v)
    end
    if tv == "string" then return encode_string(v) end
    if tv == "table" then return encode_table(v, seen) end
    error("json: cannot encode a " .. tv)
end

function M.encode(v)
    return encode_value(v, {})
end

local function utf8_char(cp)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    end
    if cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
    return string.char(0xF0 + math.floor(cp / 0x40000), 0x80 + math.floor(cp / 0x1000) % 0x40,
        0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

function M.decode(str)
    if type(str) ~= "string" then error("json: expected a string") end
    local pos = 1

    local function fail(msg) error(string.format("json: %s at position %d", msg, pos)) end
    local function skip()
        pos = str:find("[^ \t\r\n]", pos) or (#str + 1)
    end

    local parse_value

    local function parse_string()
        pos = pos + 1 -- opening quote
        local buf = {}
        while true do
            local c = str:sub(pos, pos)
            if c == "" then fail("unterminated string") end
            if c == '"' then pos = pos + 1; break end
            if c == "\\" then
                local e = str:sub(pos + 1, pos + 1)
                local map = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
                if map[e] then
                    buf[#buf + 1] = map[e]; pos = pos + 2
                elseif e == "u" then
                    local hex = str:sub(pos + 2, pos + 5)
                    if not hex:match("^%x%x%x%x$") then fail("bad unicode escape") end
                    local cp = tonumber(hex, 16)
                    pos = pos + 6
                    if cp >= 0xD800 and cp <= 0xDBFF and str:sub(pos, pos + 1) == "\\u" then
                        local lo = tonumber(str:sub(pos + 2, pos + 5), 16)
                        if lo and lo >= 0xDC00 and lo <= 0xDFFF then
                            cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                            pos = pos + 6
                        end
                    end
                    buf[#buf + 1] = utf8_char(cp)
                else
                    fail("bad escape")
                end
            else
                local stop = str:find('["\\]', pos) or (#str + 1)
                buf[#buf + 1] = str:sub(pos, stop - 1)
                pos = stop
            end
        end
        return table.concat(buf)
    end

    local function parse_number()
        local num = str:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
        if not num or num == "" then fail("bad number") end
        pos = pos + #num
        local v = tonumber(num)
        if not v then fail("bad number") end
        return v
    end

    local function parse_array()
        pos = pos + 1
        local arr = M.array({})
        skip()
        if str:sub(pos, pos) == "]" then pos = pos + 1; return arr end
        while true do
            arr[#arr + 1] = parse_value()
            skip()
            local c = str:sub(pos, pos)
            pos = pos + 1
            if c == "]" then return arr end
            if c ~= "," then fail("expected , or ]") end
        end
    end

    local function parse_object()
        pos = pos + 1
        local obj = {}
        skip()
        if str:sub(pos, pos) == "}" then pos = pos + 1; return obj end
        while true do
            skip()
            if str:sub(pos, pos) ~= '"' then fail("expected a key") end
            local k = parse_string()
            skip()
            if str:sub(pos, pos) ~= ":" then fail("expected :") end
            pos = pos + 1
            obj[k] = parse_value()
            skip()
            local c = str:sub(pos, pos)
            pos = pos + 1
            if c == "}" then return obj end
            if c ~= "," then fail("expected , or }") end
        end
    end

    parse_value = function()
        skip()
        local c = str:sub(pos, pos)
        if c == "{" then return parse_object() end
        if c == "[" then return parse_array() end
        if c == '"' then return parse_string() end
        if c == "-" or c:match("%d") then return parse_number() end
        if str:sub(pos, pos + 3) == "true" then pos = pos + 4; return true end
        if str:sub(pos, pos + 4) == "false" then pos = pos + 5; return false end
        if str:sub(pos, pos + 3) == "null" then pos = pos + 4; return NULL end
        fail("unexpected character")
    end

    local v = parse_value()
    skip()
    if pos <= #str then fail("trailing characters") end
    return v
end

return M
