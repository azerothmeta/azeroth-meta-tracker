local ADDON_NAME = ...
if type(ADDON_NAME) ~= "string" or ADDON_NAME == "" then
  ADDON_NAME = "AzerothMetaTracker"
end

local ADDON_VERSION = "0.1.0"
local EXPORT_PREFIX = "AMT1:"
local INSTANCE_WINDOW_SEC = 3600
local INSTANCE_DEDUPE_SEC = 90
local INSTANCE_CAP = 5
local MAX_SEEN_GUIDS = 1000
local MAX_EXPORT_KILLS = 80
local MAX_EXPORT_DROPS = 120
local MAX_EXPORT_BYTES = 61440
local MAX_EXPORT_DURATION_SEC = 604800
local MAX_EXPORT_COPPER = 100000000000
local MAX_EXPORT_COUNT = 50000
local MAX_EXPORT_ID = 10000000
local MAX_EXPORT_INSTANCES = 50
local MAX_REALM_LEN = 80
local MAX_FACTION_LEN = 32
local MAX_ZONE_LEN = 80
local MAX_NAME_LEN = 100
local MAX_HISTORY_RUNS = 10
local HISTORY_DISPLAY_LIMIT = 5
local MAX_TOOLTIP_MOBS = 3
local MAX_TOOLTIP_DROPS = 5
local MAX_TOOLTIP_NAME_LEN = 28
local RESET_CONFIRM_SEC = 3
local HUD_WIDTH = 220
local HUD_HEIGHT = 78
local MIN_GPH_SECONDS = 10
local HUD_REFRESH_INTERVAL = 0.5
local INSTANCE_TICK_INTERVAL = 15

local FLAG_REACTION_FRIENDLY = 0x00000010
local FLAG_CONTROL_PLAYER = 0x00000100
local FLAG_TYPE_PLAYER = 0x00000400
local FLAG_TYPE_PET = 0x00001000
local FLAG_TYPE_GUARDIAN = 0x00002000

local VALID_ANCHOR_POINTS = {
  TOPLEFT = true,
  TOP = true,
  TOPRIGHT = true,
  LEFT = true,
  CENTER = true,
  RIGHT = true,
  BOTTOMLEFT = true,
  BOTTOM = true,
  BOTTOMRIGHT = true,
}

local COLOR_GOLD = "|cfff5c451"
local COLOR_GREEN = "|cff4ade80"
local COLOR_AMBER = "|cfffbbf24"
local COLOR_RED = "|cfff87171"
local COLOR_MUTED = "|cff9ca3af"
local COLOR_WHITE = "|cffe5e7eb"
local COLOR_RESET = "|r"

local BACKDROP_TEMPLATE = (BackdropTemplateMixin and "BackdropTemplate") or nil

local db
local hudFrame
local exportFrame
local exportEditBox
local exportStatsText
local lastExportText = ""
local hudDirty = true
local lastInstanceTick = 0
local resetConfirmUntil = 0

-- Bounded FIFO deduplication cache for killed creature GUIDs + recent NPC lookup
local seenKillGuids = {}
local seenKillQueue = {}
local seenKillHead = 1
local seenKillTail = 0
local knownNpcByGuid = {}
local knownNpcByName = {}
local knownNpcOrder = {}
local knownNpcHead = 1
local knownNpcTail = 0
local MAX_KNOWN_NPCS = 250
local PENDING_XP_KILL_TTL_SEC = 180
local pendingXpKillsByNpc = {}
local recentGuidKillByNameAt = {}

local function Print(msg)
  local line = COLOR_GOLD .. "[Azeroth Meta]" .. COLOR_RESET .. " " .. tostring(msg)
  if DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
    DEFAULT_CHAT_FRAME:AddMessage(line)
  elseif print then
    print(line)
  end
end

local function SafeCall(fn, ...)
  if type(fn) ~= "function" then
    return nil
  end
  local ok, r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11 = pcall(fn, ...)
  if not ok then
    return nil
  end
  return r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11
end

local function IsFinite(n)
  return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function IsInCombat()
  if type(InCombatLockdown) == "function" then
    local ok, locked = pcall(InCombatLockdown)
    return ok and locked == true
  end
  return false
end

local function Now()
  if type(time) == "function" then
    local ok, t = pcall(time)
    if ok and IsFinite(t) and t >= 0 then
      return t
    end
  end
  return 0
end

local function MonoNow()
  if type(GetTime) == "function" then
    local ok, t = pcall(GetTime)
    if ok and IsFinite(t) and t >= 0 then
      return t
    end
  end
  return Now()
end

local function Round1(n)
  if not IsFinite(n) then
    return nil
  end
  return math.floor(n * 10 + 0.5) / 10
end

local function Trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function TruncateUtf8(s, maxBytes)
  if #s <= maxBytes then
    return s
  end
  local cut = maxBytes
  -- Avoid splitting a multi-byte UTF-8 sequence (continuation bytes 0x80..0xBF)
  while cut > 0 do
    local nextByte = string.byte(s, cut + 1)
    if nextByte and nextByte >= 128 and nextByte < 192 then
      cut = cut - 1
    else
      break
    end
  end
  if cut <= 0 then
    return s:sub(1, maxBytes)
  end
  return s:sub(1, cut)
end

local function SanitizeText(value, maxBytes, fallback)
  if type(value) ~= "string" then
    return fallback
  end
  local clean = value:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|T.-|t", "")
  clean = Trim(clean)
  if clean == "" then
    return fallback
  end
  clean = Trim(TruncateUtf8(clean, maxBytes))
  if clean == "" then
    return fallback
  end
  return clean
end

local function TruncateDisplay(value, maxBytes, fallback)
  local clean = SanitizeText(value, MAX_NAME_LEN, fallback)
  if type(clean) ~= "string" then
    return fallback or ""
  end
  if #clean <= maxBytes then
    return clean
  end
  if maxBytes <= 3 then
    return TruncateUtf8(clean, maxBytes)
  end
  return TruncateUtf8(clean, maxBytes - 3) .. "..."
end

local function SafeGetItemInfo(itemId)
  if not IsFinite(itemId) or itemId <= 0 then
    return nil, 0
  end
  local fn = GetItemInfo
  if type(fn) ~= "function" and C_Item and type(C_Item.GetItemInfo) == "function" then
    fn = C_Item.GetItemInfo
  end
  if type(fn) ~= "function" then
    return nil, 0
  end
  local name, _, _, _, _, _, _, _, _, _, sellPrice = SafeCall(fn, itemId)
  if not IsFinite(sellPrice) or sellPrice < 0 then
    sellPrice = 0
  end
  return name, sellPrice
end

local function SafeZoneName()
  local z = SafeCall(GetRealZoneText)
  if type(z) == "string" and z ~= "" then
    return z
  end
  z = SafeCall(GetZoneText)
  if type(z) == "string" and z ~= "" then
    return z
  end
  return "Unknown Zone"
end

local function SafeSubZoneName()
  local sz = SafeCall(GetSubZoneText)
  if type(sz) == "string" then
    return sz
  end
  return ""
end

local function SafeRealmName()
  local r = SafeCall(GetRealmName)
  if type(r) == "string" and r ~= "" then
    return r
  end
  return "Unknown Realm"
end

local function SafeFaction()
  if type(UnitFactionGroup) == "function" then
    local eng = SafeCall(UnitFactionGroup, "player")
    if type(eng) == "string" and eng ~= "" then
      return eng
    end
  end
  return "Unknown"
end

local function SafeInstanceInfo()
  if type(IsInInstance) ~= "function" then
    return false, "none", nil
  end
  local inInstance, instanceType = SafeCall(IsInInstance)
  if not inInstance then
    return false, "none", nil
  end
  local instName
  if type(GetInstanceInfo) == "function" then
    local name = SafeCall(GetInstanceInfo)
    if type(name) == "string" and name ~= "" then
      instName = name
    end
  end
  if not instName or instName == "" then
    instName = SafeZoneName()
  end
  return true, instanceType or "none", instName
end

local function SafePlayerCoords()
  if not (C_Map and type(C_Map.GetBestMapForUnit) == "function" and type(C_Map.GetPlayerMapPosition) == "function") then
    return nil, nil
  end
  local mapId = SafeCall(C_Map.GetBestMapForUnit, "player")
  if not IsFinite(mapId) or mapId <= 0 then
    return nil, nil
  end
  local pos = SafeCall(C_Map.GetPlayerMapPosition, mapId, "player")
  if (type(pos) ~= "table" and type(pos) ~= "userdata") or type(pos.GetXY) ~= "function" then
    return nil, nil
  end
  local x, y = SafeCall(pos.GetXY, pos)
  if not IsFinite(x) or not IsFinite(y) then
    return nil, nil
  end
  if (x == 0 and y == 0) or x < 0 or x > 1 or y < 0 or y > 1 then
    return nil, nil
  end
  return Round1(x * 100), Round1(y * 100)
end

local function ResetSeenGuids()
  seenKillGuids = {}
  seenKillQueue = {}
  seenKillHead = 1
  seenKillTail = 0
end

local function RememberKillGuid(guid)
  if seenKillGuids[guid] then
    return false
  end
  seenKillGuids[guid] = true
  seenKillTail = seenKillTail + 1
  seenKillQueue[seenKillTail] = guid
  if (seenKillTail - seenKillHead + 1) > MAX_SEEN_GUIDS then
    local oldest = seenKillQueue[seenKillHead]
    seenKillQueue[seenKillHead] = nil
    seenKillHead = seenKillHead + 1
    if oldest then
      seenKillGuids[oldest] = nil
    end
  end
  return true
end

local function NewSession()
  return {
    active = false,
    startedAt = nil,
    elapsedSec = 0,
    zone = SafeZoneName(),
    subzone = SafeSubZoneName(),
    realm = SafeRealmName(),
    faction = SafeFaction(),
    rawCopper = 0,
    killsByNpc = {},
    dropsByItem = {},
  }
end

local function EnsureDB()
  if type(AzerothMetaTrackerDB) ~= "table" then
    AzerothMetaTrackerDB = {}
  end
  db = AzerothMetaTrackerDB

  if type(db.session) ~= "table" then
    db.session = NewSession()
  else
    local s = db.session
    if type(s.active) ~= "boolean" then s.active = false end
    if not IsFinite(s.startedAt) or s.startedAt < 0 then s.startedAt = nil end
    if not IsFinite(s.elapsedSec) or s.elapsedSec < 0 then s.elapsedSec = 0 end
    if type(s.zone) ~= "string" then s.zone = SafeZoneName() end
    if type(s.subzone) ~= "string" then s.subzone = SafeSubZoneName() end
    if type(s.realm) ~= "string" then s.realm = SafeRealmName() end
    if type(s.faction) ~= "string" then s.faction = SafeFaction() end
    if not IsFinite(s.rawCopper) or s.rawCopper < 0 then s.rawCopper = 0 end
    if type(s.killsByNpc) ~= "table" then s.killsByNpc = {} end
    if type(s.dropsByItem) ~= "table" then s.dropsByItem = {} end
  end

  if type(db.instances) ~= "table" then
    db.instances = {}
  end
  if type(db.history) ~= "table" then
    db.history = {}
  end
  if db.inPartyInstance ~= nil and type(db.inPartyInstance) ~= "string" then
    db.inPartyInstance = nil
  end
  if type(db.pos) ~= "table" then
    db.pos = { point = "CENTER", relativePoint = "CENTER", x = 0, y = 180 }
  end
  if type(db.locked) ~= "boolean" then
    db.locked = false
  end
  if type(db.hidden) ~= "boolean" then
    db.hidden = false
  end
end

local function GetElapsedSeconds()
  if not db or not db.session then
    return 0
  end
  local s = db.session
  local total = IsFinite(s.elapsedSec) and s.elapsedSec > 0 and s.elapsedSec or 0
  if s.active and IsFinite(s.startedAt) then
    local delta = Now() - s.startedAt
    if IsFinite(delta) and delta > 0 then
      total = total + delta
    end
  end
  if not IsFinite(total) or total < 0 then
    return 0
  end
  return math.floor(total)
end

local function RefreshSessionMeta(forceZone)
  if not db or not db.session then
    return
  end
  local hasKills = next(db.session.killsByNpc) ~= nil
  if forceZone or not hasKills or db.session.zone == "" or db.session.zone == "Unknown Zone" then
    local z = SafeZoneName()
    if z ~= "Unknown Zone" or db.session.zone == "" then
      db.session.zone = z
    end
    db.session.subzone = SafeSubZoneName()
  end
  local r = SafeRealmName()
  if r ~= "Unknown Realm" or db.session.realm == "" then
    db.session.realm = r
  end
  local f = SafeFaction()
  if f ~= "Unknown" or db.session.faction == "" then
    db.session.faction = f
  end
end

local function PruneInstances()
  if not db then
    return 0, 0
  end
  if type(db.instances) ~= "table" then
    db.instances = {}
    return 0, 0
  end
  local now = Now()
  local kept = {}
  local oldest = nil
  for i = 1, #db.instances do
    local entry = db.instances[i]
    if type(entry) == "table" and IsFinite(entry.enteredAt) then
      local age = now - entry.enteredAt
      if age >= 0 and age < INSTANCE_WINDOW_SEC then
        kept[#kept + 1] = entry
        if not oldest or entry.enteredAt < oldest then
          oldest = entry.enteredAt
        end
      end
    end
  end
  db.instances = kept
  local count = #kept
  local expireMin = 0
  if oldest then
    local remainSec = INSTANCE_WINDOW_SEC - (now - oldest)
    if remainSec > 0 then
      expireMin = math.max(1, math.ceil(remainSec / 60))
    end
  end
  return count, expireMin
end

local function CheckInstanceEntry(isInitialLogin, isReloadingUi)
  if not db then
    return
  end
  local inInstance, instanceType, instName = SafeInstanceInfo()
  PruneInstances()
  if not inInstance or instanceType ~= "party" then
    db.inPartyInstance = nil
    hudDirty = true
    return
  end

  -- Prevent double-counting on /reload or relog inside the same dungeon
  if isReloadingUi == true or (isInitialLogin == true and db.inPartyInstance == instName) then
    db.inPartyInstance = instName
    hudDirty = true
    return
  end

  local now = Now()
  for i = 1, #db.instances do
    local entry = db.instances[i]
    local age = now - entry.enteredAt
    if entry.name == instName and age >= 0 and age < INSTANCE_DEDUPE_SEC then
      db.inPartyInstance = instName
      hudDirty = true
      return
    end
  end

  db.inPartyInstance = instName
  db.instances[#db.instances + 1] = {
    name = instName,
    enteredAt = now,
  }
  local count, expireMin = PruneInstances()
  if count >= INSTANCE_CAP then
    Print(COLOR_RED .. "Instance cap reached (" .. count .. "/5 hr)" .. COLOR_RESET .. " in " .. instName .. ". Oldest expires in " .. expireMin .. "m.")
  elseif count == INSTANCE_CAP - 1 then
    Print(COLOR_AMBER .. "Instance warning (" .. count .. "/5 hr)" .. COLOR_RESET .. " in " .. instName .. ". Oldest expires in " .. expireMin .. "m.")
  end
  hudDirty = true
end

local function GetSessionTotals()
  local kills = 0
  local items = 0
  local vendorCopper = 0
  local rawCopper = 0
  if db and db.session then
    if IsFinite(db.session.rawCopper) and db.session.rawCopper > 0 then
      rawCopper = db.session.rawCopper
    end
    for _, k in pairs(db.session.killsByNpc) do
      if type(k) == "table" and IsFinite(k.count) and k.count > 0 then
        kills = kills + k.count
      end
    end
    for itemId, d in pairs(db.session.dropsByItem) do
      if type(d) == "table" and IsFinite(d.count) and d.count > 0 then
        items = items + d.count
        local unitVendor = d.vendorCopper
        if not IsFinite(unitVendor) or unitVendor < 0 then
          unitVendor = 0
        end
        if unitVendor == 0 then
          local cachedName, cachedPrice = SafeGetItemInfo(tonumber(itemId))
          if cachedPrice and cachedPrice > 0 then
            d.vendorCopper = cachedPrice
            unitVendor = cachedPrice
          end
          if (not d.name or d.name == "") and cachedName then
            d.name = cachedName
          end
        end
        vendorCopper = vendorCopper + (d.count * unitVendor)
      end
    end
  end
  return kills, items, rawCopper, vendorCopper
end

local function FormatDuration(sec)
  if not IsFinite(sec) or sec < 0 then
    sec = 0
  end
  sec = math.floor(sec)
  local h = math.floor(sec / 3600)
  local m = math.floor((sec % 3600) / 60)
  local s = sec % 60
  if h > 0 then
    return string.format("%d:%02d:%02d", h, m, s)
  end
  return string.format("%02d:%02d", m, s)
end

local function FormatGoldShort(copper)
  if not IsFinite(copper) or copper < 0 then
    copper = 0
  end
  local g = copper / 10000
  if g >= 100 then
    return string.format("%.0fg", g)
  end
  return string.format("%.1fg", g)
end

local function FormatGoldExact(copper)
  if not IsFinite(copper) or copper < 0 then
    copper = 0
  end
  copper = math.floor(copper)
  local g = math.floor(copper / 10000)
  local s = math.floor((copper % 10000) / 100)
  local c = copper % 100
  if g > 0 then
    return string.format("%dg %ds %dc", g, s, c)
  elseif s > 0 then
    return string.format("%ds %dc", s, c)
  end
  return string.format("%dc", c)
end

-- Pure-Lua RFC 8259 JSON helpers
local JSON_ESCAPES = {
  ["\\"] = "\\\\",
  ["\""] = "\\\"",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}

local function JsonEscape(value)
  local str = tostring(value or "")
  str = str:gsub('[%z\1-\31\\"]', function(ch)
    local mapped = JSON_ESCAPES[ch]
    if mapped then
      return mapped
    end
    return string.format("\\u%04x", string.byte(ch))
  end)
  return "\"" .. str .. "\""
end

local function JsonInt(n)
  if not IsFinite(n) then
    return "0"
  end
  local rounded = math.floor(n + 0.5)
  if rounded == 0 then
    return "0"
  end
  return string.format("%.0f", rounded)
end

local function JsonCoord(n)
  if not IsFinite(n) or n < 0 or n > 100 then
    return nil
  end
  local rounded = math.floor(n * 10 + 0.5) / 10
  if rounded == 0 then
    return "0.0"
  end
  return string.format("%.1f", rounded)
end

local function BuildExportString()
  EnsureDB()
  RefreshSessionMeta()
  local s = db.session
  local rawDur = GetElapsedSeconds()
  -- Web importer requires dur >= 1 and <= 604800
  local exportDur = math.max(1, math.min(MAX_EXPORT_DURATION_SEC, rawDur))
  local rawCopper = IsFinite(s.rawCopper) and s.rawCopper > 0 and math.min(MAX_EXPORT_COPPER, math.floor(s.rawCopper)) or 0
  local instCount = math.max(0, math.min(MAX_EXPORT_INSTANCES, PruneInstances()))

  -- Collect and sort kills deterministically (count desc, npcId asc)
  local kills = {}
  for npcId, entry in pairs(s.killsByNpc) do
    local idNum = tonumber(npcId)
    if idNum and IsFinite(idNum) and idNum > 0 and idNum <= MAX_EXPORT_ID and type(entry) == "table" and IsFinite(entry.count) and entry.count > 0 then
      local cleanId = math.floor(idNum)
      kills[#kills + 1] = {
        npcId = cleanId,
        name = SanitizeText(entry.name, MAX_NAME_LEN, "Unknown NPC " .. cleanId),
        count = math.min(MAX_EXPORT_COUNT, math.max(1, math.floor(entry.count))),
        x = entry.x,
        y = entry.y,
      }
    end
  end
  table.sort(kills, function(a, b)
    if a.count ~= b.count then
      return a.count > b.count
    end
    return a.npcId < b.npcId
  end)

  -- Collect and sort drops deterministically (count desc, itemId asc)
  local drops = {}
  for itemId, entry in pairs(s.dropsByItem) do
    local idNum = tonumber(itemId)
    if idNum and IsFinite(idNum) and idNum > 0 and idNum <= MAX_EXPORT_ID and type(entry) == "table" and IsFinite(entry.count) and entry.count > 0 then
      local cleanId = math.floor(idNum)
      local name = entry.name
      if not name or name == "" then
        local cachedName, cachedPrice = SafeGetItemInfo(cleanId)
        if cachedName then
          name = cachedName
          entry.name = cachedName
        end
        if cachedPrice and cachedPrice > 0 and (not IsFinite(entry.vendorCopper) or entry.vendorCopper == 0) then
          entry.vendorCopper = cachedPrice
        end
      end
      drops[#drops + 1] = {
        itemId = cleanId,
        name = SanitizeText(name, MAX_NAME_LEN, "Item " .. cleanId),
        count = math.min(MAX_EXPORT_COUNT, math.max(1, math.floor(entry.count))),
      }
    end
  end
  table.sort(drops, function(a, b)
    if a.count ~= b.count then
      return a.count > b.count
    end
    return a.itemId < b.itemId
  end)

  local totalKills = #kills
  local totalDrops = #drops
  local killLimit = math.min(totalKills, MAX_EXPORT_KILLS)
  local dropLimit = math.min(totalDrops, MAX_EXPORT_DROPS)

  local killParts = {}
  for i = 1, killLimit do
    local k = kills[i]
    local xs = JsonCoord(k.x)
    local ys = JsonCoord(k.y)
    if xs and ys then
      killParts[#killParts + 1] =
        "{\"npcId\":" .. JsonInt(k.npcId) ..
        ",\"name\":" .. JsonEscape(k.name) ..
        ",\"count\":" .. JsonInt(k.count) ..
        ",\"x\":" .. xs ..
        ",\"y\":" .. ys .. "}"
    else
      killParts[#killParts + 1] =
        "{\"npcId\":" .. JsonInt(k.npcId) ..
        ",\"name\":" .. JsonEscape(k.name) ..
        ",\"count\":" .. JsonInt(k.count) .. "}"
    end
  end

  local dropParts = {}
  for i = 1, dropLimit do
    local d = drops[i]
    dropParts[#dropParts + 1] =
      "{\"itemId\":" .. JsonInt(d.itemId) ..
      ",\"name\":" .. JsonEscape(d.name) ..
      ",\"count\":" .. JsonInt(d.count) .. "}"
  end

  local header =
    EXPORT_PREFIX ..
    "{\"v\":1" ..
    ",\"realm\":" .. JsonEscape(SanitizeText(s.realm, MAX_REALM_LEN, "Unknown Realm")) ..
    ",\"faction\":" .. JsonEscape(SanitizeText(s.faction, MAX_FACTION_LEN, "Unknown")) ..
    ",\"zone\":" .. JsonEscape(SanitizeText(s.zone, MAX_ZONE_LEN, "Unknown Zone")) ..
    ",\"dur\":" .. JsonInt(exportDur) ..
    ",\"rawCopper\":" .. JsonInt(rawCopper) ..
    ",\"instances\":" .. JsonInt(instCount)

  local function Assemble()
    return header ..
      ",\"kills\":[" .. table.concat(killParts, ",") .. "]" ..
      ",\"drops\":[" .. table.concat(dropParts, ",") .. "]}"
  end

  local payload = Assemble()
  -- Guarantee strict sub-64KB payload even with extreme escaping
  while #payload > MAX_EXPORT_BYTES and (#dropParts > 0 or #killParts > 0) do
    if #dropParts > 0 then
      dropParts[#dropParts] = nil
    else
      killParts[#killParts] = nil
    end
    payload = Assemble()
  end

  return payload, #killParts, #dropParts, totalKills, totalDrops
end

-- Loot & Money parsing helpers
local function EscapePattern(text)
  return (text:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

local function ExtractPrefix(globalFmt)
  if type(globalFmt) ~= "string" then
    return nil
  end
  local idx = globalFmt:find("%%s")
  if not idx or idx <= 1 then
    return nil
  end
  return globalFmt:sub(1, idx - 1)
end

local SELF_LOOT_PREFIXES = {
  "You receive loot:",
}

local function InitLootPrefixes()
  local localized = ExtractPrefix(LOOT_ITEM_SELF)
  if localized and localized ~= "" then
    local found = false
    for i = 1, #SELF_LOOT_PREFIXES do
      if SELF_LOOT_PREFIXES[i] == localized then
        found = true
        break
      end
    end
    if not found then
      SELF_LOOT_PREFIXES[#SELF_LOOT_PREFIXES + 1] = localized
    end
  end
  local localizedMulti = ExtractPrefix(LOOT_ITEM_SELF_MULTIPLE)
  if localizedMulti and localizedMulti ~= "" then
    local found = false
    for i = 1, #SELF_LOOT_PREFIXES do
      if SELF_LOOT_PREFIXES[i] == localizedMulti then
        found = true
        break
      end
    end
    if not found then
      SELF_LOOT_PREFIXES[#SELF_LOOT_PREFIXES + 1] = localizedMulti
    end
  end
end

local function IsSelfLootMessage(msg)
  for i = 1, #SELF_LOOT_PREFIXES do
    local prefix = SELF_LOOT_PREFIXES[i]
    if msg:sub(1, #prefix) == prefix then
      return true
    end
  end
  return false
end

local function BuildCurrencyPattern(globalFmt, fallbackPattern)
  if type(globalFmt) == "string" and globalFmt:find("%%d") then
    local pat = EscapePattern(globalFmt):gsub("%%%%d", "(%%d+)")
    if pat ~= "" then
      return pat
    end
  end
  return fallbackPattern
end

local function ParseMoneyCopper(msg)
  if type(msg) ~= "string" or msg == "" then
    return 0
  end
  -- Ignore explicit other-player money loot lines (e.g. "Thrall loots 5 Silver.")
  if msg:match("^[^%s]+%s+loots%s+") and msg:sub(1, 4) ~= "You " then
    return 0
  end
  -- Strip trailing guild bank deposit note so it is never counted in personal share
  local cleaned = msg:gsub("%s*%([^%)]*[Gg]uild [Bb]ank[^%)]*%)", "")
  if cleaned == "" then
    return 0
  end

  local goldPat = BuildCurrencyPattern(GOLD_AMOUNT, "(%d+)%s*[Gg]old")
  local silverPat = BuildCurrencyPattern(SILVER_AMOUNT, "(%d+)%s*[Ss]ilver")
  local copperPat = BuildCurrencyPattern(COPPER_AMOUNT, "(%d+)%s*[Cc]opper")

  local gold = tonumber(cleaned:match("(%d+)%s*[Gg]old"))
    or tonumber(cleaned:match(goldPat))
    or tonumber(cleaned:match("(%d+)%s*|T[^|]*[Gg]old[^|]*|t"))
    or 0
  local silver = tonumber(cleaned:match("(%d+)%s*[Ss]ilver"))
    or tonumber(cleaned:match(silverPat))
    or tonumber(cleaned:match("(%d+)%s*|T[^|]*[Ss]ilver[^|]*|t"))
    or 0
  local copper = tonumber(cleaned:match("(%d+)%s*[Cc]opper"))
    or tonumber(cleaned:match(copperPat))
    or tonumber(cleaned:match("(%d+)%s*|T[^|]*[Cc]opper[^|]*|t"))
    or 0

  local total = (gold * 10000) + (silver * 100) + copper
  if not IsFinite(total) or total <= 0 then
    return 0
  end
  return math.floor(total)
end

local function ParseNpcIdFromGuid(guid)
  if type(guid) ~= "string" then
    return nil
  end
  local unitType, npcIdStr = guid:match("^([^-]+)%-[^-]+%-[^-]+%-[^-]+%-[^-]+%-(%d+)%-")
  if unitType ~= "Creature" and unitType ~= "Vehicle" then
    return nil
  end
  local npcId = tonumber(npcIdStr)
  if not npcId or not IsFinite(npcId) or npcId <= 0 or npcId > MAX_EXPORT_ID then
    return nil
  end
  return math.floor(npcId)
end

local function HasFlag(flags, mask)
  if not IsFinite(mask) or mask <= 0 then
    return false
  end
  if bit and type(bit.band) == "function" then
    return bit.band(flags, mask) ~= 0
  end
  if bit32 and type(bit32.band) == "function" then
    return bit32.band(flags, mask) ~= 0
  end
  -- Pure-Lua fallback for single-bit power-of-2 flags
  return math.floor(flags / mask) % 2 == 1
end

local function IsIgnoredDestFlags(destFlags)
  if not IsFinite(destFlags) or destFlags < 0 then
    return false
  end
  local playerMask = COMBATLOG_OBJECT_TYPE_PLAYER or FLAG_TYPE_PLAYER
  local petMask = COMBATLOG_OBJECT_TYPE_PET or FLAG_TYPE_PET
  local guardianMask = COMBATLOG_OBJECT_TYPE_GUARDIAN or FLAG_TYPE_GUARDIAN
  local controlPlayerMask = COMBATLOG_OBJECT_CONTROL_PLAYER or FLAG_CONTROL_PLAYER
  local friendlyMask = COMBATLOG_OBJECT_REACTION_FRIENDLY or FLAG_REACTION_FRIENDLY

  if HasFlag(destFlags, playerMask) then return true end
  if HasFlag(destFlags, petMask) then return true end
  if HasFlag(destFlags, guardianMask) then return true end
  if HasFlag(destFlags, controlPlayerMask) then return true end
  if HasFlag(destFlags, friendlyMask) then return true end
  return false
end

-- Session control actions
local function StartSession()
  EnsureDB()
  RefreshSessionMeta()
  if db.session.active then
    Print("Session is already running.")
    return
  end
  db.session.active = true
  db.session.startedAt = Now()
  hudDirty = true
  Print(COLOR_GREEN .. "Session started" .. COLOR_RESET .. " in " .. db.session.zone .. ".")
end

local function PauseSession(reason)
  EnsureDB()
  if not db.session.active then
    if reason ~= "quiet" then
      Print("Session is already paused.")
    end
    return
  end
  db.session.elapsedSec = GetElapsedSeconds()
  db.session.startedAt = nil
  db.session.active = false
  hudDirty = true
  if reason ~= "quiet" then
    Print(COLOR_AMBER .. "Session paused" .. COLOR_RESET .. " (" .. FormatDuration(db.session.elapsedSec) .. "). Run /am export to copy data.")
  end
end

local function ArchiveCurrentSession()
  if not db or not db.session then
    return false
  end
  local kills, items, rawCopper, vendorCopper = GetSessionTotals()
  if kills <= 0 and items <= 0 and rawCopper <= 0 then
    return false
  end
  if type(db.history) ~= "table" then
    db.history = {}
  end
  local dur = GetElapsedSeconds()
  local exportString = BuildExportString()
  local s = db.session
  local snapshot = {
    endedAt = Now(),
    zone = SanitizeText(s.zone, MAX_ZONE_LEN, SafeZoneName()),
    realm = SanitizeText(s.realm, MAX_REALM_LEN, SafeRealmName()),
    faction = SanitizeText(s.faction, MAX_FACTION_LEN, SafeFaction()),
    dur = dur,
    rawCopper = IsFinite(rawCopper) and rawCopper > 0 and math.floor(rawCopper) or 0,
    vendorCopper = IsFinite(vendorCopper) and vendorCopper > 0 and math.floor(vendorCopper) or 0,
    kills = math.floor(kills),
    items = math.floor(items),
    exportString = exportString,
  }
  table.insert(db.history, 1, snapshot)
  while #db.history > MAX_HISTORY_RUNS do
    db.history[#db.history] = nil
  end
  return true
end

local function ResetSession()
  EnsureDB()
  local archived = ArchiveCurrentSession()
  db.session = NewSession()
  ResetSeenGuids()
  pendingXpKillsByNpc = {}
  recentGuidKillByNameAt = {}
  resetConfirmUntil = 0
  hudDirty = true
  if archived then
    Print("Session archived to history (" .. #db.history .. "/" .. MAX_HISTORY_RUNS .. ") and reset. Instance lockout tracker preserved.")
  else
    Print("Session reset. Instance lockout tracker preserved.")
  end
end

local function ToggleLock()
  EnsureDB()
  db.locked = not db.locked
  hudDirty = true
  if db.locked then
    Print("HUD locked. Run /am lock to unlock.")
  else
    Print("HUD unlocked. Drag to reposition.")
  end
end

local function ToggleHUD()
  EnsureDB()
  db.hidden = not db.hidden
  if hudFrame then
    if db.hidden then
      hudFrame:Hide()
      Print("HUD hidden. Run /am to show.")
    else
      hudFrame:Show()
      hudDirty = true
    end
  end
end

-- Event handlers (100% unprotected read-only WoW Forever 1.60.1 / 12.0+ safe)
local function RememberKnownNpc(guid, npcId, name)
  if type(guid) ~= "string" or guid == "" or not npcId then
    return
  end
  local nowMono = MonoNow()
  local cleanName = (type(name) == "string" and name ~= "") and SanitizeText(name, MAX_NAME_LEN, nil) or nil
  local existing = knownNpcByGuid[guid]
  if existing then
    if cleanName and cleanName ~= "" then
      existing.name = cleanName
      knownNpcByName[string.lower(cleanName)] = { npcId = npcId, name = cleanName, lastGuid = guid, seenAt = nowMono }
    end
    return
  end
  knownNpcTail = knownNpcTail + 1
  knownNpcOrder[knownNpcTail] = guid
  knownNpcByGuid[guid] = { npcId = npcId, name = cleanName }
  if cleanName and cleanName ~= "" then
    knownNpcByName[string.lower(cleanName)] = { npcId = npcId, name = cleanName, lastGuid = guid, seenAt = nowMono }
  end
  if (knownNpcTail - knownNpcHead + 1) > MAX_KNOWN_NPCS then
    local oldest = knownNpcOrder[knownNpcHead]
    knownNpcOrder[knownNpcHead] = nil
    knownNpcHead = knownNpcHead + 1
    if oldest then
      knownNpcByGuid[oldest] = nil
    end
  end
end

local function SafeUnitBool(fn, ...)
  local ok, val = pcall(fn, ...)
  return ok and val == true
end

local function IsTrackableEnemyUnit(unit)
  if type(unit) ~= "string" or unit == "" then
    return false
  end
  if type(UnitExists) == "function" and not SafeUnitBool(UnitExists, unit) then
    return false
  end
  if type(UnitIsPlayer) == "function" and SafeUnitBool(UnitIsPlayer, unit) then
    return false
  end
  if type(UnitPlayerControlled) == "function" and SafeUnitBool(UnitPlayerControlled, unit) then
    return false
  end
  if type(UnitIsFriend) == "function" and SafeUnitBool(UnitIsFriend, "player", unit) then
    return false
  end
  if type(UnitIsTapDenied) == "function" and SafeUnitBool(UnitIsTapDenied, unit) then
    return false
  end
  return true
end

local function ConsumePendingXpKill(npcId, nowMono)
  local queue = pendingXpKillsByNpc[npcId]
  if not queue or #queue == 0 then
    return false
  end
  local kept = {}
  local consumed = false
  for i = 1, #queue do
    local ts = queue[i]
    if (nowMono - ts) <= PENDING_XP_KILL_TTL_SEC then
      if not consumed then
        consumed = true
      else
        kept[#kept + 1] = ts
      end
    end
  end
  if #kept > 0 then
    pendingXpKillsByNpc[npcId] = kept
  else
    pendingXpKillsByNpc[npcId] = nil
  end
  return consumed
end

local function RecordKill(npcId, npcName, guid, fromXpFallback)
  if not db or not db.session or not db.session.active then
    return false
  end
  if not npcId or not IsFinite(npcId) or npcId <= 0 or npcId > MAX_EXPORT_ID then
    return false
  end
  npcId = math.floor(npcId)

  local nowMono = MonoNow()
  local lowerName = (type(npcName) == "string" and npcName ~= "") and string.lower(npcName) or nil

  if type(guid) == "string" and guid ~= "" then
    if not RememberKillGuid(guid) then
      return false
    end
    -- If an unbound XP kill already counted this npcId within corpse lifetime (180s),
    -- bind this corpse GUID to that kill instead of double-counting.
    if ConsumePendingXpKill(npcId, nowMono) then
      if lowerName then
        recentGuidKillByNameAt[lowerName] = nowMono
      end
      return false
    end
    if lowerName then
      recentGuidKillByNameAt[lowerName] = nowMono
    end
  elseif fromXpFallback then
    -- Do not double-count if a GUID-backed kill for this mob name already fired within 3s
    if lowerName and recentGuidKillByNameAt[lowerName] and (nowMono - recentGuidKillByNameAt[lowerName]) <= 3.0 then
      return false
    end
    local q = pendingXpKillsByNpc[npcId]
    if not q then
      q = {}
      pendingXpKillsByNpc[npcId] = q
    end
    q[#q + 1] = nowMono
  end

  local kills = db.session.killsByNpc
  if next(kills) == nil then
    RefreshSessionMeta(true)
  end
  local entry = kills[npcId]
  local x, y = SafePlayerCoords()
  local cleanName = (type(npcName) == "string" and npcName ~= "") and SanitizeText(npcName, MAX_NAME_LEN, nil) or nil
  if not entry then
    entry = {
      name = cleanName or ("Unknown NPC " .. npcId),
      count = 0,
      x = x,
      y = y,
    }
    kills[npcId] = entry
  else
    if (not entry.name or entry.name == "" or entry.name:find("^Unknown NPC ")) and cleanName then
      entry.name = cleanName
    end
    if (entry.x == nil or entry.y == nil) and x ~= nil and y ~= nil then
      entry.x = x
      entry.y = y
    end
  end
  entry.count = entry.count + 1
  hudDirty = true
  return true
end

local function InspectUnit(unit, allowDeadRecord)
  if not IsTrackableEnemyUnit(unit) then
    return
  end
  local guid = SafeCall(UnitGUID, unit)
  if type(guid) ~= "string" or guid == "" then
    return
  end
  local npcId = ParseNpcIdFromGuid(guid)
  if not npcId then
    return
  end
  local name = SafeCall(UnitName, unit)
  RememberKnownNpc(guid, npcId, name)
  if allowDeadRecord and type(UnitIsDead) == "function" and SafeUnitBool(UnitIsDead, unit) then
    RecordKill(npcId, name, guid, false)
  end
end

local function OnLootSourcesReady()
  if not db or not db.session or not db.session.active then
    return
  end
  if type(GetNumLootItems) ~= "function" or type(GetLootSourceInfo) ~= "function" then
    return
  end
  local numSlots = SafeCall(GetNumLootItems)
  if type(numSlots) ~= "number" or numSlots <= 0 then
    return
  end
  for slot = 1, math.min(64, math.floor(numSlots)) do
    local ok, s1, s2, s3, s4, s5, s6, s7, s8, s9, s10 = pcall(GetLootSourceInfo, slot)
    if ok then
      local vals = { s1, s2, s3, s4, s5, s6, s7, s8, s9, s10 }
      for i = 1, #vals, 2 do
        local srcGuid = vals[i]
        if type(srcGuid) == "string" and srcGuid ~= "" then
          local npcId = ParseNpcIdFromGuid(srcGuid)
          if npcId then
            local cached = knownNpcByGuid[srcGuid]
            local npcName = cached and cached.name or nil
            if not npcName and type(UnitGUID) == "function" and SafeCall(UnitGUID, "target") == srcGuid then
              npcName = SafeCall(UnitName, "target")
            end
            RecordKill(npcId, npcName, srcGuid, false)
          end
        end
      end
    end
  end
end

local function ParseXpKillMobName(msg)
  if type(msg) ~= "string" or msg == "" then
    return nil
  end
  local mobName = msg:match("^(.+) dies, you gain %d+ experience")
  if mobName and mobName ~= "" then
    return Trim(mobName)
  end
  if type(COMBATLOG_XPGAIN_FIRSTPERSON) == "string" then
    local pat = EscapePattern(COMBATLOG_XPGAIN_FIRSTPERSON)
    pat = pat:gsub("%%%%s", "(.+)"):gsub("%%%%d", "%%d+")
    local locName = msg:match("^" .. pat)
    if locName and locName ~= "" then
      return Trim(locName)
    end
  end
  return nil
end

local function OnCombatXpGain(msg)
  if not db or not db.session or not db.session.active then
    return
  end
  local mobName = ParseXpKillMobName(msg)
  if not mobName or mobName == "" then
    return
  end
  local lowerName = string.lower(mobName)
  local cached = knownNpcByName[lowerName]
  if not cached or not cached.npcId then
    return
  end
  -- Prefer binding the exact corpse GUID immediately if the current target matches or was just seen
  local matchedGuid = nil
  if type(UnitGUID) == "function" and type(UnitName) == "function" then
    local tName = SafeCall(UnitName, "target")
    if type(tName) == "string" and string.lower(Trim(tName)) == lowerName then
      local tGuid = SafeCall(UnitGUID, "target")
      if type(tGuid) == "string" and tGuid ~= "" and ParseNpcIdFromGuid(tGuid) == cached.npcId then
        matchedGuid = tGuid
      end
    end
  end
  if not matchedGuid and type(cached.lastGuid) == "string" and cached.lastGuid ~= "" and not seenKillGuids[cached.lastGuid] then
    if cached.seenAt and (MonoNow() - cached.seenAt) <= 30 then
      matchedGuid = cached.lastGuid
    end
  end
  if matchedGuid then
    RecordKill(cached.npcId, cached.name or mobName, matchedGuid, false)
  else
    RecordKill(cached.npcId, cached.name or mobName, nil, true)
  end
end

local function OnLootMessage(msg)
  if not db or not db.session or not db.session.active then
    return
  end
  if type(msg) ~= "string" or msg == "" then
    return
  end
  if not IsSelfLootMessage(msg) then
    return
  end
  local itemIdStr = msg:match("|Hitem:(%d+)[:|]")
  if not itemIdStr then
    return
  end
  local itemId = tonumber(itemIdStr)
  if not itemId or not IsFinite(itemId) or itemId <= 0 or itemId > MAX_EXPORT_ID then
    return
  end
  itemId = math.floor(itemId)

  local linkName = msg:match("|h%[([^%]]+)%]|h")
  local qtyStr = msg:match("|h|r%s*[xX](%d+)") or msg:match("|h%s*[xX](%d+)")
  local qty = tonumber(qtyStr) or 1
  if not IsFinite(qty) or qty < 1 then
    qty = 1
  elseif qty > MAX_EXPORT_COUNT then
    qty = MAX_EXPORT_COUNT
  else
    qty = math.floor(qty)
  end

  local cachedName, vendorCopper = SafeGetItemInfo(itemId)
  local finalName = SanitizeText(linkName or cachedName, MAX_NAME_LEN, "Item " .. itemId)
  local drops = db.session.dropsByItem
  local entry = drops[itemId]
  if not entry then
    entry = {
      name = finalName,
      count = 0,
      vendorCopper = vendorCopper or 0,
    }
    drops[itemId] = entry
  else
    if (not entry.name or entry.name == "" or entry.name:find("^Item ")) and finalName then
      entry.name = finalName
    end
    if (not IsFinite(entry.vendorCopper) or entry.vendorCopper == 0) and vendorCopper and vendorCopper > 0 then
      entry.vendorCopper = vendorCopper
    end
  end
  local prevCount = IsFinite(entry.count) and entry.count > 0 and entry.count or 0
  entry.count = prevCount + qty
  hudDirty = true
end

local function OnMoneyMessage(msg)
  if not db or not db.session or not db.session.active then
    return
  end
  local gained = ParseMoneyCopper(msg)
  if gained > 0 then
    local prev = IsFinite(db.session.rawCopper) and db.session.rawCopper > 0 and db.session.rawCopper or 0
    local nextCopper = prev + gained
    if IsFinite(nextCopper) then
      db.session.rawCopper = nextCopper
      hudDirty = true
    end
  end
end

local function OnItemInfoReceived(itemId, success)
  if not success or not db or not db.session then
    return
  end
  local idNum = tonumber(itemId)
  if not idNum or not IsFinite(idNum) then
    return
  end
  local entry = db.session.dropsByItem[math.floor(idNum)]
  if not entry then
    return
  end
  local cachedName, vendorCopper = SafeGetItemInfo(math.floor(idNum))
  if cachedName and (not entry.name or entry.name == "" or entry.name:find("^Item ")) then
    entry.name = SanitizeText(cachedName, MAX_NAME_LEN, entry.name or ("Item " .. math.floor(idNum)))
  end
  if vendorCopper and vendorCopper > 0 and (not IsFinite(entry.vendorCopper) or entry.vendorCopper == 0) then
    entry.vendorCopper = vendorCopper
    hudDirty = true
  end
end

-- UI Helpers
local function SetSolidColor(tex, r, g, b, a)
  if not tex then
    return
  end
  if type(tex.SetColorTexture) == "function" then
    tex:SetColorTexture(r, g, b, a)
  elseif type(tex.SetTexture) == "function" then
    tex:SetTexture(r, g, b, a)
  end
end

local function ApplyBackdrop(frame, bgR, bgG, bgB, bgA, bdR, bdG, bdB, bdA)
  if not frame or type(frame.SetBackdrop) ~= "function" then
    return
  end
  frame:SetBackdrop({
    bgFile = "Interface\\Buttons\\WHITE8X8",
    edgeFile = "Interface\\Buttons\\WHITE8X8",
    tile = false,
    edgeSize = 1,
    insets = { left = 0, right = 0, top = 0, bottom = 0 },
  })
  if type(frame.SetBackdropColor) == "function" then
    frame:SetBackdropColor(bgR, bgG, bgB, bgA)
  end
  if type(frame.SetBackdropBorderColor) == "function" then
    frame:SetBackdropBorderColor(bdR, bdG, bdB, bdA)
  end
end

local function CreateCompactButton(parent, width, height, label)
  local btn = CreateFrame("Button", nil, parent, BACKDROP_TEMPLATE)
  btn:SetSize(width, height)
  ApplyBackdrop(btn, 0.11, 0.125, 0.165, 0.95, 0.35, 0.37, 0.42, 0.7)

  local text = btn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  text:SetPoint("CENTER", 0, 0)
  text:SetText(label)
  btn.label = text
  btn._hovered = false

  btn:SetScript("OnEnter", function(self)
    self._hovered = true
    if self.hoverBorder then
      ApplyBackdrop(self, 0.16, 0.18, 0.23, 1.0, self.hoverBorder[1], self.hoverBorder[2], self.hoverBorder[3], 0.95)
    else
      ApplyBackdrop(self, 0.16, 0.18, 0.23, 1.0, 0.961, 0.769, 0.318, 0.9)
    end
  end)
  btn:SetScript("OnLeave", function(self)
    self._hovered = false
    if self.applyRestStyle then
      self:applyRestStyle()
    else
      ApplyBackdrop(self, 0.11, 0.125, 0.165, 0.95, 0.35, 0.37, 0.42, 0.7)
    end
  end)

  return btn
end

local function StyleStartPauseActive(self)
  ApplyBackdrop(self, 0.16, 0.13, 0.06, 0.95, 0.984, 0.749, 0.141, 0.65)
end

local function StyleStartPauseIdle(self)
  ApplyBackdrop(self, 0.06, 0.14, 0.10, 0.95, 0.29, 0.87, 0.5, 0.65)
end

local function StyleResetConfirm(self)
  ApplyBackdrop(self, 0.20, 0.07, 0.07, 0.95, 0.973, 0.443, 0.443, 0.85)
end

local function StyleResetIdle(self)
  ApplyBackdrop(self, 0.11, 0.125, 0.165, 0.95, 0.35, 0.37, 0.42, 0.65)
end

local function ShowExportWindow()
  EnsureDB()
  if not exportFrame then
    exportFrame = CreateFrame("Frame", "AzerothMetaTrackerExportFrame", UIParent, BACKDROP_TEMPLATE)
    exportFrame:SetSize(460, 260)
    exportFrame:SetPoint("CENTER", 0, 40)
    exportFrame:SetFrameStrata("DIALOG")
    exportFrame:SetClampedToScreen(true)
    exportFrame:EnableMouse(true)
    exportFrame:SetMovable(true)
    exportFrame:RegisterForDrag("LeftButton")
    exportFrame:SetScript("OnDragStart", function(self)
      if not IsInCombat() then
        self:StartMoving()
      end
    end)
    exportFrame:SetScript("OnDragStop", function(self)
      self:StopMovingOrSizing()
    end)
    ApplyBackdrop(exportFrame, 0.055, 0.063, 0.086, 0.97, 0.961, 0.769, 0.318, 0.65)

    local title = exportFrame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOPLEFT", 14, -12)
    title:SetText(COLOR_GOLD .. "Azeroth Meta Export" .. COLOR_RESET)

    local closeTop = CreateCompactButton(exportFrame, 20, 20, "X")
    closeTop:SetPoint("TOPRIGHT", -10, -10)
    closeTop:SetScript("OnClick", function()
      exportFrame:Hide()
    end)

    local hint = exportFrame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    hint:SetPoint("TOPLEFT", 14, -30)
    hint:SetText(COLOR_MUTED .. "Press Ctrl+C to copy, then paste at azerothmeta.com/addon" .. COLOR_RESET)
    exportFrame.hintText = hint

    local boxWrap = CreateFrame("Frame", nil, exportFrame, BACKDROP_TEMPLATE)
    boxWrap:SetPoint("TOPLEFT", 14, -48)
    boxWrap:SetPoint("BOTTOMRIGHT", -14, 44)
    boxWrap:EnableMouse(true)
    ApplyBackdrop(boxWrap, 0.03, 0.035, 0.05, 0.98, 0.28, 0.3, 0.36, 0.85)

    local scrollTemplate = "UIPanelScrollFrameTemplate"
    local okScroll, scroll = pcall(CreateFrame, "ScrollFrame", "AzerothMetaTrackerExportScroll", boxWrap, scrollTemplate)
    if not okScroll or not scroll then
      scroll = CreateFrame("ScrollFrame", "AzerothMetaTrackerExportScroll", boxWrap)
    end
    scroll:SetPoint("TOPLEFT", 6, -6)
    scroll:SetPoint("BOTTOMRIGHT", -24, 6)

    exportEditBox = CreateFrame("EditBox", nil, scroll)
    exportEditBox:SetMultiLine(true)
    exportEditBox:SetAutoFocus(false)
    exportEditBox:SetMaxLetters(0)
    exportEditBox:SetFontObject(ChatFontNormal or GameFontHighlightSmall)
    exportEditBox:SetWidth(394)
    exportEditBox:SetHeight(160)
    local function FocusAndHighlightExport()
      if not exportEditBox or not exportFrame or (type(exportFrame.IsShown) == "function" and not exportFrame:IsShown()) then
        return
      end
      exportEditBox:SetFocus()
      exportEditBox:HighlightText(0)
    end
    exportFrame.FocusAndHighlight = FocusAndHighlightExport

    boxWrap:SetScript("OnMouseDown", function()
      FocusAndHighlightExport()
    end)
    exportEditBox:SetScript("OnEscapePressed", function()
      exportFrame:Hide()
    end)
    exportEditBox:SetScript("OnEditFocusGained", function(self)
      self:HighlightText(0)
    end)
    exportEditBox:SetScript("OnKeyUp", function(_, key)
      if key == "C" and type(IsControlKeyDown) == "function" and IsControlKeyDown() then
        if exportFrame and exportFrame.hintText then
          exportFrame.hintText:SetText(COLOR_GREEN .. "Copied! Paste at azerothmeta.com/addon (Esc to close)" .. COLOR_RESET)
        end
      end
    end)
    exportEditBox:SetScript("OnTextChanged", function(self, userInput)
      if userInput then
        self:SetText(lastExportText)
        self:HighlightText(0)
      end
      if scroll and scroll.UpdateScrollChildRect then
        scroll:UpdateScrollChildRect()
      end
    end)
    scroll:SetScrollChild(exportEditBox)
    scroll:EnableMouseWheel(true)
    scroll:SetScript("OnMouseWheel", function(self, delta)
      local current = self:GetVerticalScroll() or 0
      local step = 28
      local nextPos = current - (delta * step)
      local maxScroll = self:GetVerticalScrollRange() or 0
      if nextPos < 0 then
        nextPos = 0
      elseif nextPos > maxScroll then
        nextPos = maxScroll
      end
      self:SetVerticalScroll(nextPos)
    end)

    exportStatsText = exportFrame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    exportStatsText:SetPoint("BOTTOMLEFT", 14, 16)
    exportStatsText:SetText("")

    local selectBtn = CreateCompactButton(exportFrame, 84, 22, "Select All")
    selectBtn:SetPoint("BOTTOMRIGHT", -92, 11)
    selectBtn.hoverBorder = { 0.961, 0.769, 0.318 }
    selectBtn:SetScript("OnClick", function()
      FocusAndHighlightExport()
      if exportFrame and exportFrame.hintText then
        exportFrame.hintText:SetText(COLOR_GOLD .. "Selected! Press Ctrl+C now to copy" .. COLOR_RESET)
      end
    end)

    local closeBtn = CreateCompactButton(exportFrame, 72, 22, "Close")
    closeBtn:SetPoint("BOTTOMRIGHT", -14, 11)
    closeBtn:SetScript("OnClick", function()
      exportFrame:Hide()
    end)
  end

  local payload, killCount, dropCount, totalKills, totalDrops = BuildExportString()
  lastExportText = payload
  if exportFrame.hintText then
    exportFrame.hintText:SetText(COLOR_MUTED .. "Press Ctrl+C to copy, then paste at azerothmeta.com/addon" .. COLOR_RESET)
  end
  exportFrame:Show()
  exportEditBox:SetText(payload)
  exportEditBox:SetCursorPosition(0)
  if exportFrame.FocusAndHighlight then
    exportFrame.FocusAndHighlight()
    -- Defer 1 tick so /am export chat-box Enter close cannot steal focus back
    if C_Timer and type(C_Timer.After) == "function" then
      C_Timer.After(0, exportFrame.FocusAndHighlight)
    end
  end
  if exportStatsText then
    local npcText = (totalKills and killCount < totalKills) and (killCount .. "/" .. totalKills) or tostring(killCount)
    local dropText = (totalDrops and dropCount < totalDrops) and (dropCount .. "/" .. totalDrops) or tostring(dropCount)
    exportStatsText:SetText(
      COLOR_MUTED .. npcText .. " NPCs | " .. dropText .. " items | " .. #payload .. " B" .. COLOR_RESET
    )
  end
end

local function UpdateHUD()
  if not hudFrame or not db then
    return
  end
  local s = db.session
  local kills, items, rawCopper, vendorCopper = GetSessionTotals()
  local elapsed = GetElapsedSeconds()
  local instCount, expireMin = PruneInstances()

  -- Subtle active/paused border intensity (only updated on state change)
  if hudFrame._borderActive ~= s.active then
    hudFrame._borderActive = s.active
    if type(hudFrame.SetBackdropBorderColor) == "function" then
      hudFrame:SetBackdropBorderColor(0.961, 0.769, 0.318, s.active and 0.62 or 0.40)
    end
  end

  -- Status dot
  if hudFrame.statusDot then
    if s.active then
      SetSolidColor(hudFrame.statusDot, 0.29, 0.87, 0.5, 1)
    else
      SetSolidColor(hudFrame.statusDot, 0.45, 0.48, 0.55, 1)
    end
  end

  -- Instance badge (always preserves X/5 hr format with countdown at 4/5+)
  if hudFrame.instanceText then
    local badgeColor = COLOR_WHITE
    local suffix = " hr"
    if instCount >= INSTANCE_CAP then
      badgeColor = COLOR_RED
      suffix = " hr " .. expireMin .. "m"
    elseif instCount == INSTANCE_CAP - 1 then
      badgeColor = COLOR_AMBER
      suffix = " hr " .. expireMin .. "m"
    end
    hudFrame.instanceText:SetText(badgeColor .. instCount .. "/" .. INSTANCE_CAP .. suffix .. COLOR_RESET)
  end

  -- Metrics row
  hudFrame.killsVal:SetText(tostring(kills))
  hudFrame.itemsVal:SetText(tostring(items))
  local totalCopper = rawCopper + vendorCopper
  if elapsed >= MIN_GPH_SECONDS then
    local gphCopper = (totalCopper / elapsed) * 3600
    hudFrame.gphVal:SetText(COLOR_GOLD .. FormatGoldShort(gphCopper) .. COLOR_RESET)
  else
    hudFrame.gphVal:SetText(COLOR_MUTED .. "--" .. COLOR_RESET)
  end

  -- Start/Pause button state (only swap backdrop on state transition to preserve hover & avoid GC)
  local spBtn = hudFrame.startPauseBtn
  local spKey = s.active and "active" or "idle"
  if spBtn._styleKey ~= spKey then
    spBtn._styleKey = spKey
    if s.active then
      spBtn.label:SetText(COLOR_AMBER .. "Pause" .. COLOR_RESET)
      spBtn.hoverBorder = { 0.984, 0.749, 0.141 }
      spBtn.applyRestStyle = StyleStartPauseActive
    else
      spBtn.label:SetText(COLOR_GREEN .. "Start" .. COLOR_RESET)
      spBtn.hoverBorder = { 0.29, 0.87, 0.5 }
      spBtn.applyRestStyle = StyleStartPauseIdle
    end
    if not spBtn._hovered then
      spBtn:applyRestStyle()
    end
  end

  -- Reset button state (inline double-click confirm)
  local rBtn = hudFrame.resetBtn
  local rKey = (resetConfirmUntil > MonoNow()) and "confirm" or "idle"
  if rBtn._styleKey ~= rKey then
    rBtn._styleKey = rKey
    rBtn.hoverBorder = { 0.973, 0.443, 0.443 }
    if rKey == "confirm" then
      rBtn.label:SetText(COLOR_RED .. "Sure?" .. COLOR_RESET)
      rBtn.applyRestStyle = StyleResetConfirm
    else
      rBtn.label:SetText(COLOR_WHITE .. "Reset" .. COLOR_RESET)
      rBtn.applyRestStyle = StyleResetIdle
    end
    if not rBtn._hovered then
      rBtn:applyRestStyle()
    end
  end

  hudDirty = false
end

local function SaveHUDPosition()
  if not hudFrame or not db or type(hudFrame.GetPoint) ~= "function" then
    return
  end
  local point, _, relativePoint, x, y = hudFrame:GetPoint(1)
  if VALID_ANCHOR_POINTS[point] and VALID_ANCHOR_POINTS[relativePoint] and IsFinite(x) and IsFinite(y) then
    db.pos = {
      point = point,
      relativePoint = relativePoint,
      x = math.floor(x + 0.5),
      y = math.floor(y + 0.5),
    }
  end
end

local function ShowHUDTooltip(self)
  if not GameTooltip or type(GameTooltip.SetOwner) ~= "function" or not db then
    return
  end
  local s = db.session
  local kills, items, rawCopper, vendorCopper = GetSessionTotals()
  local elapsed = GetElapsedSeconds()
  local instCount, expireMin = PruneInstances()
  local zoneText = TruncateDisplay((type(s.zone) == "string" and s.zone ~= "") and s.zone or SafeZoneName(), 32, "Unknown Zone")

  GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
  GameTooltip:AddLine(COLOR_GOLD .. "Azeroth Meta Tracker" .. COLOR_RESET .. " v" .. ADDON_VERSION)
  GameTooltip:AddDoubleLine("Status", s.active and (COLOR_GREEN .. "Recording" .. COLOR_RESET) or (COLOR_MUTED .. "Paused" .. COLOR_RESET))
  GameTooltip:AddDoubleLine("Elapsed", FormatDuration(elapsed))
  GameTooltip:AddDoubleLine("Zone", zoneText)
  GameTooltip:AddDoubleLine("Raw Gold", FormatGoldExact(rawCopper))
  GameTooltip:AddDoubleLine("Vendor Value", FormatGoldExact(vendorCopper))
  GameTooltip:AddDoubleLine("Kills / Items", kills .. " / " .. items)
  if instCount > 0 then
    GameTooltip:AddDoubleLine("Instances (60m)", instCount .. "/" .. INSTANCE_CAP .. " (next in " .. expireMin .. "m)")
  else
    GameTooltip:AddDoubleLine("Instances (60m)", "0/" .. INSTANCE_CAP)
  end

  local topMobs = {}
  if type(s.killsByNpc) == "table" then
    for npcId, entry in pairs(s.killsByNpc) do
      if type(entry) == "table" and IsFinite(entry.count) and entry.count > 0 then
        local c = math.floor(entry.count)
        if c > 0 then
          topMobs[#topMobs + 1] = {
            id = tonumber(npcId) or 0,
            name = entry.name,
            count = c,
          }
        end
      end
    end
  end
  if #topMobs > 0 then
    table.sort(topMobs, function(a, b)
      if a.count ~= b.count then
        return a.count > b.count
      end
      return a.id < b.id
    end)
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine(COLOR_GOLD .. "Top Mobs" .. COLOR_RESET)
    local mobLimit = math.min(#topMobs, MAX_TOOLTIP_MOBS)
    for i = 1, mobLimit do
      local m = topMobs[i]
      local label = TruncateDisplay(m.name, MAX_TOOLTIP_NAME_LEN, "Unknown NPC " .. tostring(m.id))
      local countText = (m.count == 1) and "1 kill" or (m.count .. " kills")
      GameTooltip:AddDoubleLine(label, COLOR_MUTED .. countText .. COLOR_RESET)
    end
  end

  local topDrops = {}
  if type(s.dropsByItem) == "table" then
    for itemId, entry in pairs(s.dropsByItem) do
      if type(entry) == "table" and IsFinite(entry.count) and entry.count > 0 then
        local c = math.floor(entry.count)
        if c > 0 then
          topDrops[#topDrops + 1] = {
            id = tonumber(itemId) or 0,
            name = entry.name,
            count = c,
          }
        end
      end
    end
  end
  if #topDrops > 0 then
    table.sort(topDrops, function(a, b)
      if a.count ~= b.count then
        return a.count > b.count
      end
      return a.id < b.id
    end)
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine(COLOR_GOLD .. "Top Drops" .. COLOR_RESET)
    local dropLimit = math.min(#topDrops, MAX_TOOLTIP_DROPS)
    for i = 1, dropLimit do
      local d = topDrops[i]
      local name = TruncateDisplay(d.name, MAX_TOOLTIP_NAME_LEN, "Item " .. tostring(d.id))
      if kills > 0 then
        local pct = (d.count / kills) * 100
        GameTooltip:AddDoubleLine(name .. " x" .. d.count, COLOR_MUTED .. string.format("(%.1f%%)", pct) .. COLOR_RESET)
      else
        GameTooltip:AddDoubleLine(name, COLOR_MUTED .. "x" .. d.count .. COLOR_RESET)
      end
    end
  end

  GameTooltip:AddLine(" ")
  GameTooltip:AddLine(COLOR_MUTED .. (db.locked and "Locked (/am lock to move)" or "Drag to move | /am help") .. COLOR_RESET)
  GameTooltip:Show()
end

local function CreateHUD()
  if hudFrame then
    return
  end
  EnsureDB()

  hudFrame = CreateFrame("Frame", "AzerothMetaTrackerHUD", UIParent, BACKDROP_TEMPLATE)
  hudFrame:SetSize(HUD_WIDTH, HUD_HEIGHT)
  hudFrame:SetFrameStrata("MEDIUM")
  hudFrame:SetClampedToScreen(true)
  hudFrame:EnableMouse(true)
  hudFrame:SetMovable(true)
  hudFrame:RegisterForDrag("LeftButton")

  local pos = db.pos or {}
  local point = VALID_ANCHOR_POINTS[pos.point] and pos.point or "CENTER"
  local relPoint = VALID_ANCHOR_POINTS[pos.relativePoint] and pos.relativePoint or "CENTER"
  local x = IsFinite(pos.x) and pos.x or 0
  local y = IsFinite(pos.y) and pos.y or 180
  hudFrame:SetPoint(point, UIParent, relPoint, x, y)

  ApplyBackdrop(hudFrame, 0.055, 0.063, 0.086, 0.92, 0.961, 0.769, 0.318, 0.40)

  hudFrame:SetScript("OnDragStart", function(self)
    if db and not db.locked and not IsInCombat() then
      self:StartMoving()
    end
  end)
  hudFrame:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    SaveHUDPosition()
  end)
  hudFrame:SetScript("OnEnter", ShowHUDTooltip)
  hudFrame:SetScript("OnLeave", function()
    if GameTooltip and type(GameTooltip.Hide) == "function" then
      GameTooltip:Hide()
    end
  end)

  -- Top row: status dot + title + instance cap badge (vertically centered at y = -12)
  local dot = hudFrame:CreateTexture(nil, "ARTWORK")
  dot:SetSize(6, 6)
  dot:SetPoint("TOPLEFT", 9, -9)
  SetSolidColor(dot, 0.45, 0.48, 0.55, 1)
  hudFrame.statusDot = dot

  local title = hudFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  title:SetPoint("LEFT", dot, "RIGHT", 5, 0)
  title:SetText(COLOR_GOLD .. "Azeroth Meta" .. COLOR_RESET)

  local instText = hudFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  instText:SetPoint("RIGHT", hudFrame, "TOPRIGHT", -8, -12)
  instText:SetText("0/5 hr")
  hudFrame.instanceText = instText

  -- Subtle hairline divider under header
  local divider = hudFrame:CreateTexture(nil, "ARTWORK")
  divider:SetHeight(1)
  divider:SetPoint("TOPLEFT", 8, -21)
  divider:SetPoint("TOPRIGHT", -8, -21)
  SetSolidColor(divider, 1, 1, 1, 0.08)

  -- Middle row: 3 metric columns (Kills | Items | G/hr)
  local colWidth = (HUD_WIDTH - 16) / 3

  local function AddStatCol(index, labelText)
    local xOffset = 8 + (index - 1) * colWidth
    local val = hudFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    val:SetPoint("TOP", hudFrame, "TOPLEFT", xOffset + (colWidth / 2), -25)
    val:SetText("0")

    local lbl = hudFrame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    lbl:SetPoint("TOP", val, "BOTTOM", 0, -1)
    lbl:SetText(COLOR_MUTED .. labelText .. COLOR_RESET)
    return val
  end

  local function AddColDivider(xPos)
    local sep = hudFrame:CreateTexture(nil, "ARTWORK")
    sep:SetSize(1, 18)
    sep:SetPoint("TOPLEFT", xPos, -26)
    SetSolidColor(sep, 1, 1, 1, 0.06)
  end

  hudFrame.killsVal = AddStatCol(1, "Kills")
  AddColDivider(8 + colWidth)
  hudFrame.itemsVal = AddStatCol(2, "Items")
  AddColDivider(8 + colWidth * 2)
  hudFrame.gphVal = AddStatCol(3, "G/hr")

  -- Bottom row: 3 compact buttons (Start/Pause | Export | Reset)
  local btnW = 64
  local btnH = 20
  local startPauseBtn = CreateCompactButton(hudFrame, btnW, btnH, "Start")
  startPauseBtn:SetPoint("BOTTOMLEFT", 8, 6)
  startPauseBtn:SetScript("OnClick", function()
    if db and db.session and db.session.active then
      PauseSession()
    else
      StartSession()
    end
    UpdateHUD()
  end)
  hudFrame.startPauseBtn = startPauseBtn

  local exportBtn = CreateCompactButton(hudFrame, btnW, btnH, "Export")
  exportBtn:SetPoint("BOTTOM", 0, 6)
  exportBtn.hoverBorder = { 0.961, 0.769, 0.318 }
  exportBtn.applyRestStyle = function(self)
    ApplyBackdrop(self, 0.14, 0.12, 0.07, 0.95, 0.961, 0.769, 0.318, 0.55)
  end
  exportBtn:applyRestStyle()
  exportBtn:SetScript("OnClick", function()
    ShowExportWindow()
  end)
  hudFrame.exportBtn = exportBtn

  local resetBtn = CreateCompactButton(hudFrame, btnW, btnH, "Reset")
  resetBtn:SetPoint("BOTTOMRIGHT", -8, 6)
  resetBtn:SetScript("OnClick", function()
    local nowMono = MonoNow()
    if resetConfirmUntil > nowMono then
      ResetSession()
    else
      resetConfirmUntil = nowMono + RESET_CONFIRM_SEC
      hudDirty = true
    end
    UpdateHUD()
  end)
  hudFrame.resetBtn = resetBtn

  -- Throttled OnUpdate (zero work when idle)
  local acc = 0
  hudFrame:SetScript("OnUpdate", function(_, elapsed)
    acc = acc + (elapsed or 0)
    if acc < HUD_REFRESH_INTERVAL then
      return
    end
    acc = 0
    if not db then
      return
    end
    local nowMono = MonoNow()
    if resetConfirmUntil > 0 and nowMono >= resetConfirmUntil then
      resetConfirmUntil = 0
      hudDirty = true
    end
    if nowMono < lastInstanceTick or (nowMono - lastInstanceTick) >= INSTANCE_TICK_INTERVAL then
      lastInstanceTick = nowMono
      hudDirty = true
    end
    if hudDirty or (db.session and db.session.active) then
      UpdateHUD()
    end
  end)

  if db.hidden then
    hudFrame:Hide()
  else
    hudFrame:Show()
  end
  UpdateHUD()
end

local function FormatHistoryDuration(sec)
  if not IsFinite(sec) or sec < 0 then
    sec = 0
  end
  sec = math.floor(sec)
  if sec < 60 then
    return sec .. "s"
  end
  return math.floor(sec / 60) .. "m"
end

local function PrintHistory()
  EnsureDB()
  if type(db.history) ~= "table" or #db.history == 0 then
    Print("No archived runs yet. Reset a non-empty session to archive it.")
    return
  end
  local shown = math.min(#db.history, HISTORY_DISPLAY_LIMIT)
  Print("Recent runs (" .. shown .. " of " .. #db.history .. "):")
  for i = 1, shown do
    local run = db.history[i]
    if type(run) == "table" then
      local zone = TruncateDisplay(run.zone, 32, "Unknown Zone")
      local dur = (IsFinite(run.dur) and run.dur >= 0) and math.floor(run.dur) or 0
      local kills = (IsFinite(run.kills) and run.kills > 0) and math.floor(run.kills) or 0
      local rawCopper = (IsFinite(run.rawCopper) and run.rawCopper > 0) and run.rawCopper or 0
      local vendorCopper = (IsFinite(run.vendorCopper) and run.vendorCopper > 0) and run.vendorCopper or 0
      local killText = (kills == 1) and "1 kill" or (kills .. " kills")
      local rateText = "--"
      if dur >= MIN_GPH_SECONDS then
        rateText = FormatGoldShort(((rawCopper + vendorCopper) / dur) * 3600) .. "/hr"
      end
      Print("  " .. i .. ". " .. zone .. " | " .. FormatHistoryDuration(dur) .. " | " .. killText .. " | " .. rateText)
    end
  end
end

-- Slash commands
local function PrintHelp()
  Print("Commands:")
  Print("  /am - Toggle HUD visibility")
  Print("  /am start - Start or resume tracking")
  Print("  /am pause - Pause tracking")
  Print("  /am stop - Stop tracking (data preserved for export)")
  Print("  /am export - Open copy-paste AMT1 JSON export modal")
  Print("  /am history - Show last 5 archived runs")
  Print("  /am reset - Reset current farm session")
  Print("  /am lock - Toggle HUD drag lock")
  Print("  /am help - Show this help")
end

local function HandleSlashCommand(rawMsg)
  EnsureDB()
  local cmd = Trim(string.lower(rawMsg or ""))
  if cmd == "" then
    ToggleHUD()
  elseif cmd == "start" then
    StartSession()
    if hudFrame and not db.hidden then
      UpdateHUD()
    end
  elseif cmd == "pause" or cmd == "stop" then
    PauseSession()
    if hudFrame and not db.hidden then
      UpdateHUD()
    end
  elseif cmd == "export" then
    ShowExportWindow()
  elseif cmd == "history" then
    PrintHistory()
  elseif cmd == "reset" then
    ResetSession()
    if hudFrame and not db.hidden then
      UpdateHUD()
    end
  elseif cmd == "lock" then
    ToggleLock()
  else
    PrintHelp()
  end
end

SLASH_AZEROTHMETATRACKER1 = "/am"
if type(SlashCmdList) == "table" then
  SlashCmdList["AZEROTHMETATRACKER"] = HandleSlashCommand
end

-- Main event frame
local eventFrame = CreateFrame("Frame")
local function SafeRegisterEvent(eventName)
  if eventFrame and type(eventFrame.RegisterEvent) == "function" then
    pcall(eventFrame.RegisterEvent, eventFrame, eventName)
  end
end

SafeRegisterEvent("ADDON_LOADED")
SafeRegisterEvent("PLAYER_LOGIN")
SafeRegisterEvent("PLAYER_ENTERING_WORLD")
SafeRegisterEvent("PLAYER_LOGOUT")
SafeRegisterEvent("ZONE_CHANGED_NEW_AREA")
SafeRegisterEvent("PLAYER_TARGET_CHANGED")
SafeRegisterEvent("UPDATE_MOUSEOVER_UNIT")
SafeRegisterEvent("UNIT_HEALTH")
SafeRegisterEvent("UNIT_FLAGS")
SafeRegisterEvent("LOOT_READY")
SafeRegisterEvent("LOOT_OPENED")
SafeRegisterEvent("CHAT_MSG_COMBAT_XP_GAIN")
SafeRegisterEvent("CHAT_MSG_LOOT")
SafeRegisterEvent("CHAT_MSG_MONEY")
SafeRegisterEvent("GET_ITEM_INFO_RECEIVED")

eventFrame:SetScript("OnEvent", function(_, event, arg1, arg2)
  if event == "ADDON_LOADED" then
    if arg1 == ADDON_NAME or arg1 == "AzerothMetaTracker" then
      InitLootPrefixes()
      EnsureDB()
    end
  elseif event == "PLAYER_LOGIN" then
    EnsureDB()
    if db.session and db.session.active then
      -- Unclean disconnect/crash without PLAYER_LOGOUT: pause without adding offline time
      db.session.active = false
      db.session.startedAt = nil
      Print(COLOR_AMBER .. "Previous session paused" .. COLOR_RESET .. " after unclean logout (" .. FormatDuration(db.session.elapsedSec) .. ").")
    end
    RefreshSessionMeta()
    PruneInstances()
    CreateHUD()
    Print("Loaded v" .. ADDON_VERSION .. ". Click Start or run /am start. Type /am help for commands.")
  elseif event == "PLAYER_ENTERING_WORLD" then
    EnsureDB()
    RefreshSessionMeta()
    CheckInstanceEntry(arg1, arg2)
    if hudFrame then
      UpdateHUD()
    end
  elseif event == "ZONE_CHANGED_NEW_AREA" then
    EnsureDB()
    RefreshSessionMeta()
    CheckInstanceEntry(false, false)
    if hudFrame then
      UpdateHUD()
    end
  elseif event == "PLAYER_TARGET_CHANGED" then
    InspectUnit("target", false)
  elseif event == "UPDATE_MOUSEOVER_UNIT" then
    InspectUnit("mouseover", false)
  elseif event == "UNIT_HEALTH" or event == "UNIT_FLAGS" then
    if arg1 == "target" then
      InspectUnit("target", true)
    end
  elseif event == "LOOT_READY" or event == "LOOT_OPENED" then
    OnLootSourcesReady()
  elseif event == "CHAT_MSG_COMBAT_XP_GAIN" then
    OnCombatXpGain(arg1)
  elseif event == "CHAT_MSG_LOOT" then
    OnLootMessage(arg1)
  elseif event == "CHAT_MSG_MONEY" then
    OnMoneyMessage(arg1)
  elseif event == "GET_ITEM_INFO_RECEIVED" then
    OnItemInfoReceived(arg1, arg2)
  elseif event == "PLAYER_LOGOUT" then
    if db then
      if db.session and db.session.active then
        PauseSession("quiet")
      end
      SaveHUDPosition()
    end
  end
end)
