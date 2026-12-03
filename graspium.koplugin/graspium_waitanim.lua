--[[
graspium.koplugin: the book's own wait animation for the waiting strip, cached on the reader.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

From 0.6.0 the waiting strip shows the open book's own small loop (a lighthouse blinking, a
dragon beating its wings: the same four poses the Graspium app shows while it answers) instead of
the stepping dot, once it is on the reader. POST /wait-animation answers the frames as small
black-on-white PNGs; this module checks them, keeps them on disk per book, and holds the pure
parts: the ping-pong frame order and when to ask the server again.

On disk, under KOReader's data folder (main.lua passes the root):

  <root>/<key>/frame-<n>.png   the frames in loop order, n = 1..count
  <root>/<key>/meta.json       { version, checked_at, status, frames }

<key> is the book's fingerprint, reduced to [A-Za-z0-9_-]. Nothing is ever written outside
<root>/<key>/, and only names this module makes. Everything but the disk side is pure Lua and
unit-tested (tests/test_unit.lua).
]]

local M = {}

--- How long each frame stands on the screen. One constant, tuned after the device test.
M.FRAME_SECONDS = 0.6
--- A book whose animation is cached is asked about again at most this often.
M.RECHECK_SECONDS = 24 * 60 * 60
M.MIN_FRAMES = 2
M.MAX_FRAMES = 8
M.MAX_FRAME_BYTES = 64 * 1024
-- The server sends 144 px squares; nothing larger is ever decoded.
M.MAX_FRAME_EDGE = 512
M.MAX_KEY = 64
M.PNG_SIGNATURE = "\137PNG\r\n\26\n"
--- Server states after which the next question looks again (an animation is being made).
M.PENDING = { queued = true, generating = true }

-- Pure helpers ---------------------------------------------------------------------------------------

--- The frame order of one loop pass, 1-based: 1 2 3 4 3 2 for four frames (ping-pong, as the app's
-- `waitFrameOrder`), 1 2 for two, {} for none.
function M.frameOrder(count)
    count = math.floor(tonumber(count) or 0)
    local order = {}
    for i = 1, count do order[#order + 1] = i end
    if count >= 3 then
        for i = count - 1, 2, -1 do order[#order + 1] = i end
    end
    return order
end

--- The frame (1-based) to show at tick `step` (0, 1, 2, …) of a loop of `count` frames.
function M.frameAt(step, count)
    local order = M.frameOrder(count)
    if #order == 0 then return nil end
    step = math.floor(tonumber(step) or 0)
    if step < 0 then step = 0 end
    return order[(step % #order) + 1]
end

--- The cache folder name of a book: only [A-Za-z0-9_-], at most MAX_KEY characters; nil when
-- nothing usable is left.
function M.sanitizeKey(key)
    if type(key) ~= "string" then return nil end
    local clean = key:gsub("[^%w_%-]", "")
    if clean == "" then return nil end
    return clean:sub(1, M.MAX_KEY)
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_INDEX = {}
for i = 1, #B64 do B64_INDEX[B64:byte(i)] = i - 1 end

--- Standard base64 (with or without padding) to bytes; nil for anything else.
function M.base64decode(s)
    if type(s) ~= "string" then return nil end
    s = s:gsub("%s", "")
    local pad = s:match("(=*)$")
    if #pad > 2 then return nil end
    s = s:sub(1, #s - #pad)
    if s:find("[^%w%+/]") then return nil end
    if (#s + #pad) % 4 ~= 0 and #pad > 0 then return nil end
    if #s % 4 == 1 then return nil end
    local out, bits, nbits = {}, 0, 0
    for i = 1, #s do
        bits = bits * 64 + B64_INDEX[s:byte(i)]
        nbits = nbits + 6
        if nbits >= 8 then
            nbits = nbits - 8
            local byte = math.floor(bits / 2 ^ nbits)
            out[#out + 1] = string.char(byte)
            bits = bits - byte * 2 ^ nbits
        end
    end
    return table.concat(out)
end

--- Whether PNG bytes (at least the first 24) declare a picture of 1..MAX_FRAME_EDGE px a side.
-- A small file can declare a huge canvas; decoding that would exhaust a reader's memory.
function M.saneDimensions(bytes)
    if type(bytes) ~= "string" or #bytes < 24 or bytes:sub(13, 16) ~= "IHDR" then return false end
    local function be32(at)
        local a, b, c, d = bytes:byte(at, at + 3)
        return ((a * 256 + b) * 256 + c) * 256 + d
    end
    local w, h = be32(17), be32(21)
    return w >= 1 and h >= 1 and w <= M.MAX_FRAME_EDGE and h <= M.MAX_FRAME_EDGE
end

--- The frames of a server reply, decoded and checked: { bytes, … } or nil, reason.
-- A reply passes with a `version` string, 2..8 frames, each a PNG under 64 KB and at most
-- MAX_FRAME_EDGE px a side.
function M.validate(data)
    if type(data) ~= "table" or data.ready ~= true then return nil, "not ready" end
    if type(data.version) ~= "string" or data.version == "" or #data.version > 64 then return nil, "no version" end
    local frames = data.frames
    if type(frames) ~= "table" or #frames < M.MIN_FRAMES or #frames > M.MAX_FRAMES then return nil, "frame count" end
    local out = {}
    for i, f in ipairs(frames) do
        -- Base64 grows by a third: anything longer cannot decode under the cap.
        if type(f) ~= "string" or #f > math.ceil(M.MAX_FRAME_BYTES / 3) * 4 + 4 then return nil, "frame " .. i .. " too large" end
        local bytes = M.base64decode(f)
        if not bytes then return nil, "frame " .. i .. " not base64" end
        if #bytes > M.MAX_FRAME_BYTES then return nil, "frame " .. i .. " too large" end
        if bytes:sub(1, #M.PNG_SIGNATURE) ~= M.PNG_SIGNATURE then return nil, "frame " .. i .. " not a PNG" end
        if not M.saneDimensions(bytes) then return nil, "frame " .. i .. " dimensions" end
        out[i] = bytes
    end
    return out
end

--- Whether to ask the server about a book now. meta: the cached meta.json (or nil), now: os.time().
-- Never asked: yes. An animation being made (queued, generating): yes, on the next question.
-- Otherwise once every RECHECK_SECONDS.
function M.needsCheck(meta, now)
    if type(meta) ~= "table" or not tonumber(meta.checked_at) then return true end
    if M.PENDING[meta.status] then return true end
    return (tonumber(now) or 0) - tonumber(meta.checked_at) >= M.RECHECK_SECONDS
end

-- The disk side --------------------------------------------------------------------------------------

local Cache = {}
Cache.__index = Cache

--- opts: root (the cache folder, required), json (graspium_json), makePath(dir), exists(path)
-- (true for a file), logger (optional).
function M.new(opts)
    assert(type(opts.root) == "string" and opts.root ~= "", "graspium_waitanim: no cache root")
    local self = setmetatable({}, Cache)
    self.root = opts.root:gsub("/+$", "")
    self.json = opts.json
    self.makePath = opts.makePath
    self.logger = opts.logger
    return self
end

--- The folder of a book, or nil for a key with nothing usable in it.
function Cache:dir(key)
    local clean = M.sanitizeKey(key)
    if not clean then return nil end
    return self.root .. "/" .. clean
end

local function read_file(path, max)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read(max or "*a")
    f:close()
    return s
end

--- Writes atomically: to <path>.part, then renamed over <path>.
local function write_file(path, bytes)
    local part = path .. ".part"
    local f = io.open(part, "wb")
    if not f then return false end
    local ok = f:write(bytes)
    f:close()
    if not ok then
        os.remove(part)
        return false
    end
    local renamed = os.rename(part, path)
    if not renamed then os.remove(part) end
    return renamed and true or false
end

function Cache:readMeta(key)
    local dir = self:dir(key)
    if not dir then return nil end
    local s = read_file(dir .. "/meta.json", 4096)
    if not s then return nil end
    local ok, meta = pcall(self.json.decode, s)
    if ok and type(meta) == "table" then return meta end
    return nil
end

function Cache:writeMeta(key, meta)
    local dir = self:dir(key)
    if not dir then return false end
    self.makePath(dir)
    return write_file(dir .. "/meta.json", self.json.encode(meta))
end

--- The cached frames of a book as file paths in loop order (n = 1..count), or nil when there are
-- none, or any of them is missing or not a PNG.
function Cache:frames(key)
    local dir = self:dir(key)
    local meta = dir and self:readMeta(key)
    local count = meta and tonumber(meta.frames) or 0
    if count < M.MIN_FRAMES or count > M.MAX_FRAMES then return nil end
    local paths = {}
    for n = 1, count do
        local path = dir .. "/frame-" .. n .. ".png"
        local head = read_file(path, 24)
        if not head or head:sub(1, #M.PNG_SIGNATURE) ~= M.PNG_SIGNATURE or not M.saneDimensions(head) then return nil end
        paths[n] = path
    end
    return paths
end

--- Stores a checked reply's frames (M.validate) under `version`; the meta file goes last, so a
-- write cut short leaves the old meta (and frames it may no longer match are checked again on
-- the next look). Returns true when everything was written.
function Cache:store(key, version, frames, now)
    local dir = self:dir(key)
    if not dir or type(frames) ~= "table" or #frames < M.MIN_FRAMES or #frames > M.MAX_FRAMES then return false end
    self.makePath(dir)
    -- The old meta first: while the frames change, the folder holds no usable animation.
    os.remove(dir .. "/meta.json")
    for n, bytes in ipairs(frames) do
        if not write_file(dir .. "/frame-" .. n .. ".png", bytes) then return false end
    end
    for n = #frames + 1, M.MAX_FRAMES do os.remove(dir .. "/frame-" .. n .. ".png") end
    return self:writeMeta(key, { version = version, checked_at = now or os.time(), status = "ready", frames = #frames })
end

--- Records a look that brought no new frames: `status` from the server ("ready" for unchanged).
-- With `drop`, the cached frames no longer count (the book has no animation any more).
function Cache:touch(key, status, now, drop)
    local meta = self:readMeta(key) or {}
    meta.checked_at = now or os.time()
    meta.status = status
    if drop then
        meta.frames = 0
        meta.version = nil
    end
    return self:writeMeta(key, meta)
end

M.Cache = Cache
return M
