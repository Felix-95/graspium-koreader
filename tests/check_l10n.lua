-- graspium.koplugin: every user-facing string has a German entry.
-- Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later
-- luajit tests/check_l10n.lua   (from koreader-plugin/)
package.path = "graspium.koplugin/?.lua;" .. package.path
local L = require("graspium_l10n")
local Api = require("graspium_api")
local missing, used = {}, {}
for _, f in ipairs({ "graspium.koplugin/main.lua", "graspium.koplugin/_meta.lua", "graspium.koplugin/graspium_panel.lua" }) do
  local src = io.open(f):read("*a")
  for s in src:gmatch('_%("(.-)"%)') do used[s:gsub("\\n", "\n")] = true end
  for s in src:gmatch('_%(%[%[(.-)%]%]%)') do used[s] = true end
end
for _, m in pairs(Api.FALLBACK_MESSAGES) do used[m] = true end
local n = 0
for s in pairs(used) do n = n + 1; if not L.de[s] then missing[#missing + 1] = s end end
local unused = {}
for k in pairs(L.de) do if not used[k] then unused[#unused + 1] = k end end
print("strings used:", n, "missing German:", #missing, "unused German:", #unused)
for _, s in ipairs(missing) do print("  missing: " .. s) end
for _, s in ipairs(unused) do print("  unused: " .. s) end
os.exit(#missing == 0 and #unused == 0 and 0 or 1)
