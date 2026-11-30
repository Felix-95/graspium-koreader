--[[
graspium.koplugin: the two pairing paths that need no typing, without any KOReader dependency.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

1. Pairing with a QR code (an OAuth device authorization grant, RFC 8628): the reader asks for a
   request, shows a QR code of the approval link and a short code, and polls with a long secret
   until the owner approves or refuses on a phone. `checkStart` validates the server's answer,
   `pollStep` decides what to do after each poll.
2. A plugin downloaded already paired: the zip carries `graspium_claim.json` with the server
   address and a single-use claim. `readClaim` reads it (as data, never as code), `claimOutcome`
   says whether to keep the file for a later try or to delete it.

Nothing here logs or returns a secret in a message.
]]

local M = {}

M.CLAIM_FILE = "graspium_claim.json"
M.DEFAULT_INTERVAL = 5
M.MAX_INTERVAL = 30
M.SLOW_DOWN_STEP = 5

local function clamp(n, lo, hi)
    n = tonumber(n)
    if not n then return nil end
    return math.max(lo, math.min(hi, math.floor(n)))
end

--- The answer of POST /device/code, checked: { device_code, user_code, verification_uri,
-- verification_uri_complete, interval, expires_in }, or nil when it is not usable.
function M.checkStart(data)
    if type(data) ~= "table" then return nil end
    local device_code, user_code = data.device_code, data.user_code
    if type(device_code) ~= "string" or not device_code:match("^grd_[%w_%-]+$") or #device_code < 20 then return nil end
    if type(user_code) ~= "string" or not user_code:match("^[%w%-]+$") or #user_code > 16 then return nil end
    local complete = data.verification_uri_complete
    local uri = data.verification_uri
    if type(complete) ~= "string" or not complete:match("^https?://") then return nil end
    if type(uri) ~= "string" or not uri:match("^https?://") then uri = complete:match("^([^?]*)") end
    return {
        device_code = device_code,
        user_code = user_code,
        verification_uri = uri,
        verification_uri_complete = complete,
        interval = clamp(data.interval, 1, M.MAX_INTERVAL) or M.DEFAULT_INTERVAL,
        expires_in = clamp(data.expires_in, 60, 1800) or 600,
    }
end

--- "https://graspium.com/koreader/connect" -> "graspium.com/koreader/connect", for typing by hand.
function M.displayUri(uri)
    return (tostring(uri or ""):gsub("^https?://", ""))
end

--- What to do after one poll. `flow` = { interval, deadline } (os.time seconds); it is updated
-- in place on `slow_down`. Returns
--   "token"           data holds the device token: pairing is done
--   "wait", seconds   poll again after that many seconds
--   "stop", err       give up and show err (refused, expired, or the request's life is over)
function M.pollStep(flow, data, err, now)
    if data and type(data.token) == "string" and data.token ~= "" then return "token" end
    local code = type(err) == "table" and err.code or nil
    if code == "access_denied" or code == "expired_token" then return "stop", err end
    if now >= flow.deadline then return "stop", { code = "expired_token" } end
    if code == "slow_down" then
        local asked = tonumber(err.interval) or 0
        flow.interval = math.min(M.MAX_INTERVAL, math.max(asked, flow.interval + M.SLOW_DOWN_STEP))
        return "wait", flow.interval
    end
    if code == "authorization_pending" then return "wait", flow.interval end
    if data and not err then
        -- A 200 without a token: the server answered something the plugin cannot use.
        return "stop", { code = "bad_response" }
    end
    -- The network dropped or the server hiccuped: keep polling at the same pace (or as told).
    local wait = flow.interval
    if type(err) == "table" and tonumber(err.retry_after) then
        wait = math.max(wait, math.min(60, tonumber(err.retry_after)))
    end
    return "wait", wait
end

--- True when a claim file is on disk (cheap: no parsing).
function M.hasClaim(path)
    local f = io.open(path, "rb")
    if not f then return false end
    f:close()
    return true
end

--- Reads a claim file as data. Returns { claim, server } or nil, reason ("missing", "malformed").
-- `decode` is the JSON decoder (graspium_json.decode).
function M.readClaim(path, decode)
    local f = io.open(path, "rb")
    if not f then return nil, "missing" end
    local text = f:read(4096)
    f:close()
    if type(text) ~= "string" or #text >= 4096 then return nil, "malformed" end
    local ok, data = pcall(decode, text)
    if not ok or type(data) ~= "table" or data.version ~= 1 then return nil, "malformed" end
    if type(data.claim) ~= "string" or not data.claim:match("^grc_[%w_%-]+$") or #data.claim ~= 47 then
        return nil, "malformed"
    end
    if type(data.server) ~= "string" or not data.server:match("^https?://[%w%.%-%[%]:]+$") then
        return nil, "malformed"
    end
    return { claim = data.claim, server = data.server }
end

--- After POST /claim: "paired" (data holds the token; delete the file), "drop" (the claim can
-- never work: used, expired, revoked, refused; delete the file and say so), or "retry" (no
-- answer, a server hiccup, too many tries: keep the file for the next start with a network).
function M.claimOutcome(data, err)
    if data and type(data.token) == "string" and data.token ~= "" then return "paired" end
    local code = type(err) == "table" and err.code or nil
    if code == "invalid_claim" or code == "bad_request" then return "drop" end
    return "retry"
end

return M
