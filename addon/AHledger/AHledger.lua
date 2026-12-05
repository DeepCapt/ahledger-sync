--[[
  AHledger. Core: shared helpers, settings, market detection, the auction house scanner,
  and slash commands. Prices.lua, Tooltip.lua, Crafting.lua, Watchlist.lua, and Options.lua add
  to the NS table this file creates.

  What the scanner does: when you open the auction house it asks the server for the full listing
  (C_AuctionHouse.ReplicateItems, the same call Auctionator and TSM use), packs every listing into
  a compact string, and stores it in SavedVariables (WTF/Account/<account>/SavedVariables/AHledger.lua).
  AHledger sync reads that file and, when contribution is on, sends it to ahledger.com.

  What it never does: no network access (addons cannot), no buying, bidding, cancelling, or any
  other gameplay action, no memory reading, and nothing behind a paywall. Blizzard throttles
  ReplicateItems to roughly one full scan every 15 minutes; the addon respects that, and
  the scan button says so while it applies.

  Slash commands: /ahl (window) | scan | upload | status | import | watch | bar | auto on|off | clear
]]

local ADDON_NAME, NS = ...
NS.VERSION = "0.16.3"

local MAX_SCANS_PER_MARKET = 3 -- newest scans kept per realm+faction (about 1 MB each at 50k listings)
local MAX_SCANS_TOTAL = 12 -- hard ceiling on the SavedVariables file across every realm and faction
local AUTO_SCAN_MIN_INTERVAL = 15 * 60 -- seconds; matches the server throttle
local REGION_NAMES = { [1] = "us", [2] = "kr", [3] = "eu", [4] = "tw", [5] = "cn" }

local AHledger = CreateFrame("Frame", "AHledgerFrame")

-- When the game blocks this addon from a protected call it shows a popup naming the addon but
-- not the call. This listener keeps the name, prints it once, and shows it in /ahl status, so
-- a report can say which one. A blocked CVar call also turns the CVar mirror off for the
-- session, since every later mirror write would be blocked the same way.
NS.Forbidden = nil
do
  local guard = CreateFrame("Frame", "AHledgerGuardFrame")
  guard:RegisterEvent("ADDON_ACTION_FORBIDDEN")
  guard:RegisterEvent("ADDON_ACTION_BLOCKED")
  guard:SetScript("OnEvent", function(_, event, addonName, func)
    if addonName ~= ADDON_NAME then return end
    local name = tostring(func or "?")
    if name:find("CVar") then NS.CVarBlocked = true end
    if not NS.Forbidden then
      NS.Forbidden = { fn = name, at = GetServerTime and GetServerTime() or time(), event = event, version = NS.VERSION }
      if AHledgerDB and type(AHledgerDB) == "table" then AHledgerDB.forbidden = NS.Forbidden end
      NS.Print(string.format("the game blocked a call to %s. Nothing is lost; please send that name through ahledger.com/contact so it can be fixed.", name))
    end
  end)
end
local scanning = false
local requestPending = false
local requestGeneration = 0
local queuedAt = nil
local scanRequestedAt = nil
local scanButton = nil

function NS.Print(msg)
  DEFAULT_CHAT_FRAME:AddMessage("|cffff9d2fAHledger|r " .. tostring(msg))
end
local print_ = NS.Print

function NS.Now()
  return GetServerTime and GetServerTime() or time()
end
local now = NS.Now

-- ---------------------------------------------------------------------------------------------
-- Frame slices (0.13.3)
--
-- Long jobs (packing a scan, reading it into the prices, finding its deals) do a slice of work
-- per frame and yield. A slice used to be a row count, 4,000, which on a live house of 150,000
-- listings held the client near 3 frames a second for half a minute after every scan (a player
-- measured it with the client's script profiling). A slice is now time: a job works until its
-- budget is spent, reading the clock every SLICE_CHECK rows.
--
-- The budget adapts to the frame (NS.NextSlice). A frame is measured from one frame's first slice
-- to the next frame's. One longer than SLICE_FRAME_MS cuts the budget to what that frame left
-- (its length less AHledger's work, taken from SLICE_FRAME_MS) and remembers a ceiling just
-- under the budget that overran; one inside it grows the budget by SLICE_GROW_MS, up to the
-- ceiling or SLICE_MAX_MS. Growing slowly and remembering the ceiling matters with vsync: frames
-- come in steps of 16.7 ms, a slice one millisecond too long doubles the frame, and reacting to
-- each frame on its own swung between 60 and 30 frames a second. The ceiling rises again after
-- SLICE_RELAX_FRAMES good frames, in case the game was only busy for a moment. Under a frame cap
-- (or a slow PC) every frame is long and the budget stays at SLICE_MIN_MS.
--
-- The budget is per frame, not per job: after a scan the prices and the deals are read at the
-- same time, and they share it (GetTime is the same all through a frame, which tells the jobs
-- they are in one). Without debugprofilestop (the harness unless it supplies a clock) a slice is
-- the job's fixed row count, as before.
-- ---------------------------------------------------------------------------------------------
local SLICE_FRAME_MS = 25 -- the frame time aimed for while a job runs: 40 frames a second
local SLICE_MIN_MS = 5 -- at 30 frames a second, 5 ms more is barely felt, and a save still ends
local SLICE_MAX_MS = 12
local SLICE_FIRST_MS = 6 -- before there is a frame to measure, or after a pause
local SLICE_GROW_MS = 0.5 -- added per frame inside the target
local SLICE_RELAX_FRAMES = 120 -- good frames before a ceiling rises by a millisecond
local SLICE_GAP_MS = 250 -- a longer gap since the last slice is a pause, not a frame
local SLICE_CHECK = 20 -- rows between clock reads
NS.SLICE_FRAME_MS, NS.SLICE_MIN_MS, NS.SLICE_MAX_MS, NS.SLICE_CHECK = SLICE_FRAME_MS, SLICE_MIN_MS, SLICE_MAX_MS, SLICE_CHECK

-- The next frame's slice from the last one's: `prev` { budget, ceiling, good }, the last frame's
-- length and AHledger's work in it, in ms. Returns a new { budget, ceiling, good }. Pure.
function NS.NextSlice(prev, intervalMs, workedMs)
  local budget = prev and prev.budget or SLICE_FIRST_MS
  local ceiling, good = prev and prev.ceiling or nil, prev and prev.good or 0
  local worked = workedMs or 0
  if intervalMs > SLICE_FRAME_MS then
    if worked > 0 then
      ceiling = math.max(SLICE_MIN_MS, math.min(ceiling or SLICE_MAX_MS, budget - 1))
    end
    budget = math.max(SLICE_MIN_MS, math.min(budget, SLICE_FRAME_MS - (intervalMs - worked)))
    good = 0
  else
    good = good + 1
    if ceiling and good >= SLICE_RELAX_FRAMES then
      ceiling, good = ceiling + 1, 0
      if ceiling >= SLICE_MAX_MS then ceiling = nil end
    end
    budget = math.min(SLICE_MAX_MS, ceiling or SLICE_MAX_MS, budget + SLICE_GROW_MS)
  end
  return { budget = budget, ceiling = ceiling, good = good }
end

-- The clock in milliseconds, or nil. Read at each use so the harness can supply one.
local function sliceClock()
  local f = NS.SliceClock or debugprofilestop
  if not f then return nil end
  local ok, t = pcall(f)
  return ok and tonumber(t) or nil
end

-- The frame the slices are in: when its first slice began, its deadline, what the jobs did, and
-- the controller's state for the next frame.
local sliceFrame = { id = nil, began = nil, deadline = nil, worked = 0, state = nil }

local function frameId()
  local ok, t = pcall(function() return GetTime and GetTime() end)
  return ok and t or nil
end

-- One job's slicer: s:Begin(fallbackRows, every) at the top of a frame's work, s:More() before
-- each row (false once the frame's budget is spent), s:End() when the job stops for the frame.
-- `every` is how many rows go between clock reads (SLICE_CHECK unless a row is heavy).
local Slicer = {}
Slicer.__index = Slicer
function NS.NewSlicer()
  return setmetatable({ rows = 0 }, Slicer)
end
function Slicer:Begin(fallbackRows, every)
  self.rows = 0
  self.fallback = fallbackRows
  self.every = every or SLICE_CHECK
  local t = sliceClock()
  self.began = t
  if not t then
    self.deadline = nil
    return
  end
  local id = frameId()
  local f = sliceFrame
  if not (id and f.id == id and f.deadline) then
    -- A new frame: the last one's length and AHledger's work in it set this one's budget.
    if f.began and t - f.began <= SLICE_GAP_MS then
      f.state = NS.NextSlice(f.state, t - f.began, f.worked)
    else
      f.state = { budget = SLICE_FIRST_MS, ceiling = f.state and f.state.ceiling or nil, good = 0 }
    end
    f.id, f.began, f.worked = id, t, 0
    f.deadline = t + f.state.budget
  end
  self.deadline = f.deadline
end
function Slicer:More()
  local rows = self.rows
  self.rows = rows + 1
  if not self.deadline then return rows < (self.fallback or 4000) end
  if rows == 0 or rows % (self.every or SLICE_CHECK) ~= 0 then return true end
  local t = sliceClock()
  return not t or t < self.deadline
end
function Slicer:End()
  local t = sliceClock()
  if t and self.began then sliceFrame.worked = (sliceFrame.worked or 0) + (t - self.began) end
end

-- Settings, with defaults. Every option lives in AHledgerDB.settings so the sync app can read
-- the contribution switch from the same file it uploads from.
local DEFAULTS = {
  autoScan = true,
  scanButton = true,
  contribute = true,
  observe = true,
  tooltip = true,
  tooltipShift = false,
  tooltipMin = true,
  tooltipLeadLowest = true, -- on from 0.16.3; NS.Db turns it on once in older saved files
  tooltipChange = true,
  tooltipQuantity = true,
  tooltipVendor = true,
  tooltipDisenchant = true,
  crafting = true,
  market = "", -- empty: detect from realm and faction
  alertSound = true,
  tooltipBags = true,
  postingHelper = true,
  ahColumn = true,
  minimap = true,
  minimapAngle = 200,
  dealsPercent = 30,
  dealsMinValue = 100,
  -- The ledger bar (Bar.lua) and the at-a-glance features added in 0.8.0.
  bar = true,
  barLocked = false,
  barTicker = true,
  barX = 0,
  barY = -4,
  tooltipCompact = false,
  questRewards = true,
  mailSummary = true,
  scanSummary = true,
  vendorFlips = true,
  -- Sell pace (0.9.0): the estimated units sold a day from the price table.
  tooltipPace = true,
  barPace = true,
  dealsSelling = false,
  -- Links to ahledger.com (0.9.2): window footers, the weekly report line, the launch message.
  siteLinks = true,
  -- Profit dots in the profession window's recipe list and the Crafting tab's margin filter (0.9.5).
  craftDots = true,
  craftFilter = false,
  craftFilterPct = 0,
  -- 0.9.10: the Save and upload button after a scan, and the line on opening the auction house
  -- when nobody has scanned this market lately.
  reloadPrompt = true,
  scanNudge = true,
  -- 0.10.0: reload on leaving the auction house after a scan (off until the player says so),
  -- the watchlist kept in step with the account on ahledger.com, craft-or-buy and other-market
  -- lines in tooltips, Shift for the full tooltip block, bag slot dots, the market pulse at
  -- login, and the posting plan.
  autoUpload = false,
  watchSync = true,
  tooltipCraft = true,
  tooltipMarkets = true,
  tooltipShiftMore = true,
  bagDots = true,
  pulse = true,
  postingPlan = true,
  -- 0.11.0: the ledger of posts, sales and purchases, and the undercut check.
  ledger = true,
  undercutCheck = true,
  ledgerDays = 7,
  -- 0.12.0: the players you see, by name, for the PvP ladder on ahledger.com.
  sightings = true,
  -- 0.13.0: a player's PvP rank and kills on their tooltip, and your own Rank Points for the site.
  tooltipPvp = true,
  pvpPoints = true,
  -- 0.14.3: scanner only, for players who see AHledger's prices through another addon. On, it
  -- turns AHledger's own interface switches off and leaves scanning and uploading as they are.
  scannerOnly = false,
  -- The interface switches the player already had off when scanner only went on, dot-separated:
  -- the ones to leave off when it goes off again. A setting, so the CVar backup keeps it.
  scannerKeptOff = "",
  -- 0.15.0: bags and bank on every character for the Bags tab and the net worth page on
  -- ahledger.com, and shopping lists from the site.
  inventorySync = true,
  listsPanel = true,
  -- 0.16.0: your own character's talents, for the build library on ahledger.com.
  talents = true,
  tooltipLists = true,
}
-- Settings written while something is dragged: not worth a "last change" note each frame.
local SILENT = { minimapAngle = true, barX = true, barY = true }

-- 0.16.3: the lowest buyout leads the tooltip. Up to 0.16.2 the switch was off unless a player
-- turned it on, and every saved file carries that "off" whether or not anyone chose it. So it
-- is turned on once per saved file, said once at login (NS.LeadLowestLine), and from then on the
-- switch is the player's: turning it off again sticks. Returns true when it changed the switch.
function NS.LeadLowestMove(db)
  if type(db) ~= "table" or type(db.settings) ~= "table" or db.leadLowestMoved == true then return false end
  db.leadLowestMoved = true
  if db.settings.tooltipLeadLowest ~= false then return false end
  -- A player who took the lowest buyout off the tooltip (it is on by default) chose not to see
  -- it; leading with it would undo that.
  if db.settings.tooltipMin == false then return false end
  db.settings.tooltipLeadLowest = true
  db.leadLowestNote = true
  return true
end

-- The one line that says so, the first login after the switch was turned on. Where no tooltip
-- price shows (scanner only, or tooltips off) it waits for a login where one does.
function NS.LeadLowestLine(db)
  if type(db) ~= "table" or db.leadLowestNote ~= true then return nil end
  local s = type(db.settings) == "table" and db.settings or {}
  -- Turned off again before it was ever said: nothing to say.
  if s.tooltipLeadLowest ~= true then db.leadLowestNote = nil return nil end
  -- Kept for the login after tooltip prices are back.
  if s.scannerOnly == true or s.tooltip == false then return nil end
  db.leadLowestNote = nil
  return "item tooltips now lead with the lowest buyout, the price you would pay, then the median. To put the median first again: /ahl options, then turn off \"Tooltip: lead with the lowest buyout\"."
end

function NS.Db()
  if type(AHledgerDB) ~= "table" then
    AHledgerDB = {}
    NS.DbCreated = true -- nothing came from disk this session
  end
  AHledgerDB.version = 2
  -- The addon that last wrote this file, so AHledger sync can say when it is out of date
  -- (0.15.2; before that only a scan carried the version).
  AHledgerDB.addon = NS.VERSION
  if type(AHledgerDB.settings) ~= "table" then AHledgerDB.settings = {} end
  for k, v in pairs(DEFAULTS) do
    if AHledgerDB.settings[k] == nil then AHledgerDB.settings[k] = v end
  end
  NS.LeadLowestMove(AHledgerDB)
  if type(AHledgerDB.scans) ~= "table" then AHledgerDB.scans = {} end
  if type(AHledgerDB.watch) ~= "table" then AHledgerDB.watch = {} end
  if type(AHledgerDB.tables) ~= "table" then AHledgerDB.tables = {} end
  if type(AHledgerDB.observations) ~= "table" then AHledgerDB.observations = {} end
  -- The client language, so the site keeps names only from English clients (sync 0.2.17 sends it).
  if GetLocale then AHledgerDB.locale = GetLocale() end
  return AHledgerDB
end
local ensureDb = NS.Db

-- Diagnostics: snapshot the settings at load and report any value that drifts from the snapshot
-- without going through NS.SetSetting. Printed at login and by /ahl status.
local snapshot = nil
function NS.Snapshot()
  snapshot = {}
  for k in pairs(DEFAULTS) do snapshot[k] = ensureDb().settings[k] end
end
function NS.Drift(stage)
  if not snapshot then return end
  local db = ensureDb()
  for k in pairs(DEFAULTS) do
    if db.settings[k] ~= snapshot[k] then
      NS.Print(string.format("settings drift at %s: %s was %s, now %s", stage, k, tostring(snapshot[k]), tostring(db.settings[k])))
      snapshot[k] = db.settings[k]
    end
  end
end
function NS.DiagLine()
  return NS.PersistStatus and NS.PersistStatus() or (NS.DbCreated and "saved data: none loaded" or "saved data: loaded from disk")
end

function NS.Setting(key)
  return ensureDb().settings[key]
end

-- What a switch is on a fresh install (scanner only falls back to these when its note of the
-- player's own choices is gone).
function NS.DefaultSetting(key)
  return DEFAULTS[key]
end

-- Writes one setting and tells the modules. NS.SetSetting below is the way in for everything
-- else; scanner only (ScannerOnly.lua) writes its batch of switches through this directly.
local function writeSetting(key, value)
  local db = ensureDb()
  if db.settings[key] ~= value and not SILENT[key] then
    -- Remember the last change and where it came from, for /ahl status and bug reports.
    local from = debugstack and debugstack(2, 1, 0) or ""
    from = (from:match("([^\n]*)") or ""):gsub("^%s+", "")
    db.lastChange = { key = key, value = tostring(value), at = date("%H:%M:%S"), from = from }
  end
  db.settings[key] = value
  if NS.OnSettingChanged then NS.OnSettingChanged(key, value) end
  if NS.PersistSave then NS.PersistSave() end
end
NS.WriteSetting = writeSetting

function NS.SetSetting(key, value)
  -- Scanner only is a preset: switching it turns a set of other switches off, or back.
  if key == "scannerOnly" and NS.ApplyScannerOnly then
    NS.ApplyScannerOnly(value and true or false)
    return
  end
  writeSetting(key, value)
end

-- Test and PTR clients report a region id outside the retail set; fall back to the login portal.
local function detectRegion()
  local id = GetCurrentRegion and GetCurrentRegion() or nil
  if id and REGION_NAMES[id] then return REGION_NAMES[id] end
  local portal = GetCVar and GetCVar("portal") or nil
  if type(portal) == "string" and #portal > 0 then
    portal = portal:lower()
    if portal == "us" or portal == "eu" or portal == "kr" or portal == "tw" or portal == "cn" then
      return portal
    end
  end
  return "unknown"
end

-- True on the Forever client (1.16 and up; Classic Era is 1.13 to 1.15). The pre-launch realm
-- rule and the US price fallback below only make sense there: Classic Era has realms in every region.
function NS.IsForeverClient()
  local version = GetBuildInfo and GetBuildInfo() or nil
  local minor = tonumber(tostring(version or ""):match("^1%.(%d+)%."))
  return minor ~= nil and minor >= 16
end

-- World of Warcraft: Forever launches at 3 pm Pacific on 4 November 2026 (23:00 UTC); the China
-- servers open an hour earlier by the clock, 6 am China time on 5 November (22:00 UTC).
NS.LAUNCH_AT = 1793833200
NS.LAUNCH_AT_CN = 1793829600
function NS.LaunchAt(region)
  if region == "cn" then return NS.LAUNCH_AT_CN end
  return NS.LAUNCH_AT
end

-- Client build 1.60.1.71037 (20 November 2026) stopped telling addons the realm: GetRealmName
-- and GetNormalizedRealmName answer "" there, and the realm id is 0. A scan saved with no realm
-- cannot be placed on a market, and the ruleset (which megaserver's auction house this is) used
-- to be read from the realm name. What the client still gives is the server number inside the
-- character's GUID ("Player-6928-00A1AEB0"). So (0.15.1): a realm name the client does give is
-- remembered under that number; when it gives none, the name is taken from that memory, or from
-- what this character's saved records said before the update; and when nothing names it, the
-- player says once which kind of realm the character is on (/ahl realm), kept per server number.
local rulesetFromRealm
local function nonEmpty(v)
  if type(v) ~= "string" then return nil end
  v = v:gsub("^%s+", ""):gsub("%s+$", "")
  if v == "" then return nil end
  return v
end

-- The server number in the player's GUID, or nil before the client knows the character.
function NS.ServerId()
  local guid = UnitGUID and UnitGUID("player") or nil
  local id = type(guid) == "string" and guid:match("^Player%-(%d+)%-") or nil
  id = tonumber(id)
  if id and id > 0 then return id end
  return nil
end

-- The site's realm table (0.15.2): server number -> region and kind of realm, settled on the
-- site from the scans of several players that named their realm, and written into the data file
-- by AHledger sync 0.2.33 as AHledgerData.servers.list[number] = "region:ruleset". With it a
-- character is not asked /ahl realm, and a wrong answer is put right. Every value is checked
-- here: a row that is not exactly a known region and a known kind of realm is no row.
local TABLE_REGIONS = { us = true, eu = true, kr = true, tw = true, cn = true }
local TABLE_RULESETS = { normal = true, pvp = true, rp = true, rppvp = true, hardcore = true }
local function serverRowRaw(server)
  if type(server) ~= "number" then return nil, nil end
  local data = rawget(_G, "AHledgerData")
  local servers = type(data) == "table" and data.servers or nil
  local list = type(servers) == "table" and servers.list or nil
  local v = type(list) == "table" and list[server] or nil
  if type(v) ~= "string" then return nil, nil end
  local region, ruleset = v:match("^(%l%l):(%l+)$")
  if not region or not TABLE_REGIONS[region] or not TABLE_RULESETS[ruleset] then return nil, nil end
  return region, ruleset
end

-- Korea and Taiwan are the one pair of regions a client can be taken for the other of.
local function sameRegionFamily(a, b)
  if a == b then return true end
  return (a == "kr" or a == "tw") and (b == "kr" or b == "tw")
end

-- The row for this character's server number, and only when it is a row of the region the
-- client is in: nothing says a number means the same realm in two regions, so a row of another
-- region is not this character's.
local function serverRow(server)
  local region, ruleset = serverRowRaw(server)
  if not region then return nil, nil end
  if not sameRegionFamily(region, detectRegion()) then return nil, nil end
  return region, ruleset
end
NS.ServerRow = serverRow

-- Korea or Taiwan, from a realm name that says so ("CAMWOW KR ...", "CAMWOW TW4 Realm 2 PvP"),
-- or nil. The site reads names the same way.
local function regionFromRealm(realm)
  if type(realm) ~= "string" or realm == "" then return nil end
  -- The classes are spelled out: %w follows the C locale, and a byte of a Korean or Chinese
  -- character must never count as a letter beside the token.
  if realm:find("%f[A-Za-z0-9]TW%d*%f[^A-Za-z0-9]") then return "tw" end
  if realm:find("%f[A-Za-z0-9]KR%d*%f[^A-Za-z0-9]") then return "kr" end
  return nil
end
NS.RegionFromRealm = regionFromRealm

-- AHledgerDB.realms: `server` is server number -> realm name (given by the client, or named by
-- a character's records), `ruleset` is server number -> the ruleset the player chose with
-- /ahl realm, `conflict` marks a number the client named two realms for (its name is then not
-- trusted), `forgot` a number whose records the player told the addon to disregard, `told` a
-- number whose remembered name the player has been shown once.
local function realmMemory()
  local db = AHledgerDB
  if type(db) ~= "table" then return nil end
  if type(db.realms) ~= "table" then db.realms = {} end
  local m = db.realms
  for _, k in ipairs({ "server", "ruleset", "conflict", "forgot", "told", "asked" }) do
    if type(m[k]) ~= "table" then m[k] = {} end
  end
  return m
end

-- The one realm this character's saved records name, or nil when they name none or disagree
-- (the same name on two realms). The records are the bags and bank counts (0.15.0), keyed
-- "Name-Realm" with the realm and faction, and the server number since 0.15.1; a record of the
-- other faction or of another server number is someone else. Without the faction nothing is
-- taken: a namesake on the other side would pass for this character. Noted vendor prices are
-- keyed by name and realm too, but carry no faction, so they are not evidence.
local function realmFromRecords(name, faction, server)
  local db = AHledgerDB
  if type(db) ~= "table" or not name or type(faction) ~= "string" then return nil end
  faction = faction:lower()
  if faction ~= "alliance" and faction ~= "horde" then return nil end
  local found
  if type(db.inventory) == "table" then
    for _, r in pairs(db.inventory) do
      -- u is the first name, kept beside the full name since 0.15.2.
      if type(r) == "table" and (r.u or r.n) == name and r.f == faction and (r.s == nil or server == nil or r.s == server) then
        local realm = nonEmpty(r.r)
        if realm then
          if found and found ~= realm then return nil end
          found = realm
        end
      end
    end
  end
  return found
end
NS.RealmFromRecords = realmFromRecords

-- A value the client may hand over as a "secret" in combat is not compared or matched.
local function plainValue(v)
  if NS.ObserveClear then return NS.ObserveClear(v) end
  return v
end

-- A Forever character has a first name and a surname, and only the two together are one
-- character: "Sneedling Herba" and "Sneedling Herbb" are two. UnitName("player") answers with
-- the first name alone, and until 0.15.2 everything kept per character was kept under that, so
-- two characters sharing a first name overwrote each other. The surname comes in the second
-- value, where other clients give a realm: always from UnitFullName for the player, and from
-- UnitName for every other unit. Each is asked in turn, and an answer is taken only when it
-- can be nothing but a surname: letters alone (a realm name here has a digit, a space or a
-- mark) and not the realm as the client names it. Nil on Classic Era, where there are none.
local surnameKnown
local surnameAskedAt
local function asSurname(v)
  v = nonEmpty(plainValue(v))
  if not v or #v > 40 then return nil end
  -- Bytes spelled out, not classes: what counts as a letter must not follow the client's locale,
  -- and the bytes of an accented letter are all above 127.
  if v:find("[%z\1-\64\91-\96\123-\127]") then return nil end
  return v
end

function NS.PlayerSurname()
  if surnameKnown then return surnameKnown end
  if not NS.IsForeverClient() then return nil end
  -- A client that gives none is asked again a few seconds on, not on every tooltip.
  local now = NS.Now and NS.Now() or 0
  if surnameAskedAt and now - surnameAskedAt < 5 and now >= surnameAskedAt then return nil end
  surnameAskedAt = now
  local realm = nonEmpty(plainValue(GetRealmName and GetRealmName() or nil))
  local normalized = nonEmpty(plainValue(GetNormalizedRealmName and GetNormalizedRealmName() or nil))
  -- The realm name the addon remembers for this character, as written and run together: a realm
  -- written without ASCII letters would otherwise pass for a surname.
  local info = NS.ClientInfo and NS.ClientInfo() or nil
  local remembered = info and nonEmpty(info.realm) or nil
  local squeezed = remembered and (remembered:gsub("%s+", "")) or nil
  for _, fname in ipairs({ "UnitFullName", "UnitName", "UnitNameUnmodified" }) do
    local fn = rawget(_G, fname)
    if type(fn) == "function" then
      local ok, _, second = pcall(fn, "player")
      local s = ok and asSurname(second) or nil
      if s and s ~= realm and s ~= normalized and s ~= remembered and s ~= squeezed then
        surnameKnown = s
        return s
      end
    end
  end
  return nil
end

-- The character's name as the game shows it, then the first name and the surname apart:
-- "Sneedling Herba", "Sneedling", "Herba". With no surname to be had (Classic Era, or a client
-- that will not say) the first name stands for all of it. Nil until the client knows who it is.
function NS.PlayerName()
  local first = nonEmpty(plainValue(UnitName and UnitName("player") or nil))
  if not first or first == UNKNOWNOBJECT then return nil end
  local surname = NS.PlayerSurname()
  if surname and not first:find(" ", 1, true) then return first .. " " .. surname, first, surname end
  return first, first, nil
end
-- A session has one character; the harness plays several.
NS.PlayerNameTestHooks = { forget = function() surnameKnown, surnameAskedAt = nil, nil end }

-- The realm name: the client's own when it gives one, else the remembered one, else "".
-- The second value says where it came from: "client", "server" (this server number was seen
-- with that name), "records" (this character's saved records), or nil; the third is the server
-- number. A character cannot change inside one session, so once the client knows who it is and
-- the saved data has loaded the answer is kept, and the client is not asked again.
local realmCache
local function resolveRealm()
  if realmCache then return realmCache.realm, realmCache.source, realmCache.server end
  -- Only the name as shown: the normalized one has no spaces, and the ruleset words are read
  -- as words ("RPPvP" would read as PvP).
  local given = nonEmpty(plainValue(GetRealmName and GetRealmName() or nil))
  local server = NS.ServerId()
  local name = nonEmpty(plainValue(UnitName and UnitName("player") or nil))
  -- Until the client knows the character it answers "Unknown" and no faction; nothing is
  -- looked up, remembered or kept on that.
  if name == UNKNOWNOBJECT then name = nil end
  local faction = UnitFactionGroup and UnitFactionGroup("player") or nil
  if faction ~= "Alliance" and faction ~= "Horde" then faction = nil end
  local memory = realmMemory()
  local realm, source = given, given and "client" or nil
  if memory and server then
    if given then
      -- Two names for one number mean the number is not one realm: stop trusting it.
      local had = nonEmpty(memory.server[server])
      if had and had ~= given then memory.conflict[server] = true end
      memory.server[server] = given
    elseif not memory.conflict[server] and nonEmpty(memory.server[server]) then
      realm, source = nonEmpty(memory.server[server]), "server"
    end
  end
  if not realm and memory and name and faction and not (server and memory.forgot[server]) then
    realm = realmFromRecords(name, faction, server)
    source = realm and "records" or nil
    if realm and server and not memory.conflict[server] then memory.server[server] = realm end
  end
  -- What the player said outranks a remembered name that says otherwise.
  if realm and source ~= "client" and memory and server then
    -- The realm table first, then the player's own answer: a remembered name that says
    -- another kind of realm than either is a wrong memory, and is not used.
    local _, listed = serverRow(server)
    local says = listed or memory.ruleset[server]
    if says and rulesetFromRealm(realm) ~= says then realm, source = nil, nil end
  end
  if server and name and faction and memory then
    realmCache = { realm = realm or "", source = source, server = server }
  end
  return realm or "", source, server
end
function NS.ResetRealmCache() realmCache = nil end

function NS.ClientInfo()
  local version, build = GetBuildInfo()
  local region = detectRegion()
  local faction = UnitFactionGroup("player") or "unknown"
  local realm, realmSource, server = resolveRealm()
  -- Before launch, Forever ran one set of test realms, hosted in the US, and every region's
  -- players were routed to them, but a European account still reported Europe. Scans and prices
  -- for such a realm belong to the US market; up to 0.8.5 they were tagged EU, refused by the
  -- site, and the tooltips looked for an EU price table that does not exist. The English name is
  -- one rule; a Chinese client names those realms in Chinese, so the clock is the other: before
  -- a region's servers open, every Forever realm is a pre-launch realm (0.9.6).
  if NS.IsForeverClient() and (realm:lower():find("^classic beta") or NS.Now() < NS.LaunchAt(region)) then
    region = "us"
  end
  -- Taiwan and Korea are separate regions with their own auction houses, and the site has had
  -- TW markets since 23 November 2026 (0.15.2; from 0.14.4 to 0.15.1 a Taiwanese client was
  -- filed as Korean, which was wrong). The two are told apart by what is surest: the realm name
  -- when there is one, else the region the client reports. The site's realm table can only
  -- move a client that says Korea to Taiwan, the one doubtful case; a client that says Taiwan
  -- is never made Korean by a row, because rows learned from older scans may carry the old
  -- relabelling.
  if NS.IsForeverClient() and (region == "kr" or region == "tw") then
    local named = regionFromRealm(realm)
    local listed = serverRow(server)
    if named then
      region = named
    elseif listed == "tw" then
      region = "tw"
    end
  end
  return {
    build = string.format("%s (%s)", tostring(version), tostring(build)),
    region = region,
    faction = faction,
    realm = realm,
    realmSource = realmSource,
    server = server,
  }
end
local clientInfo = NS.ClientInfo

-- Forever is realmless: the realm name carries the ruleset ("... PvE", "... PvP", "... RP",
-- "... RP PvP", "... Hardcore"). Each ruleset is its own megaserver with its own auction house,
-- RP PvP included (0.9.9). European clients use their own words: JcJ (French, Spanish) and JxJ
-- (Portuguese) for PvP, JdR (French), GdR (Italian) and Rol (Spanish) for RP. The site reads
-- realm names the same way.
local function word(r, w) return r:find("%f[%a]" .. w .. "%f[%A]") ~= nil end
rulesetFromRealm = function(realm)
  local r = (realm or ""):lower()
  if r:find("hardcore", 1, true) then return "hardcore" end
  local pvp = r:find("pvp", 1, true) or word(r, "jcj") or word(r, "jxj")
  local rp = word(r, "rp") or word(r, "jdr") or word(r, "gdr") or word(r, "rol")
  if rp and pvp then return "rppvp" end
  if pvp then return "pvp" end
  if rp then return "rp" end
  return "normal"
end
NS.RulesetFromRealm = rulesetFromRealm

local RULESETS = { normal = true, pvp = true, rp = true, rppvp = true, hardcore = true }

-- The ruleset in a market key ("forever/pvp/horde/us" -> "pvp"), or nil.
local function rulesetOfMarket(market)
  local r = type(market) == "string" and market:match("^[^/]+/([^/]+)/[^/]+/[^/]+$") or nil
  if r and RULESETS[r] then return r end
  return nil
end
NS.RulesetOfMarket = rulesetOfMarket

-- The ruleset this character plays on, and how it is known: "realm" (the realm name says),
-- "listed" (no realm name, and the site's realm table knows the server number) or "chosen" (the
-- player said with /ahl realm), or nil when nothing says. The table comes before the player's
-- answer: it is what several players' named scans agree on, and an answer can be a slip.
-- Never a guess: a caller that needs some market falls back itself and can say it is unsure.
-- The pinned market is not asked: it is one setting for every character on the account, and
-- an alt on another kind of realm would have its scans filed on the pinned one.
function NS.ClientRuleset()
  local info = clientInfo()
  if info.realm ~= "" then return rulesetFromRealm(info.realm), "realm" end
  local _, listed = serverRow(info.server)
  if listed then return listed, "listed" end
  local memory = realmMemory()
  local chosen = memory and info.server and memory.ruleset[info.server] or nil
  if chosen and RULESETS[chosen] then return chosen, "chosen" end
  return nil, nil
end

-- Marks the scans saved on this server number with no realm name: with the ruleset the player
-- gave, or with none when the answer is withdrawn. Every one of them, whatever it was marked
-- before, so an answer put right also puts right the scans taken under the wrong one (the saved
-- file only reaches sync on a reload). A scan from before 0.15.1 has no server number and is
-- left alone: nothing says which character took it.
local function markScans(server, ruleset)
  local db = AHledgerDB
  local marked = 0
  if type(db) ~= "table" or type(db.scans) ~= "table" then return 0 end
  for _, sc in pairs(db.scans) do
    if type(sc) == "table" and sc.realm == "" and sc.server == server and sc.ruleset ~= ruleset then
      sc.ruleset = ruleset
      marked = marked + 1
    end
  end
  return marked
end

-- The player says which kind of realm this character is on (/ahl realm pvp). Kept under the
-- server number, so every character there has it. Returns ok, and the scans marked.
function NS.SetRealmRuleset(ruleset)
  if not RULESETS[ruleset] then return false, 0 end
  local memory = realmMemory()
  local server = NS.ServerId()
  if not memory or not server then return false, 0 end
  memory.ruleset[server] = ruleset
  NS.ResetRealmCache()
  return true, markScans(server, ruleset)
end

-- Puts saved scans right by the realm table and by the region this character is now known to
-- be in (0.15.2). Only scans with no realm name and a server number: a named scan is placed by
-- its name on the site. Returns how many scans changed, and a line for the player when the
-- table replaced this character's own /ahl realm answer, said once.
--  - Kind of realm: every saved scan whose server number the table lists is marked with the
--    table's answer, whatever it was marked before.
--  - Region: Korea and Taiwan only, the one pair a client could be filed under wrongly. A scan
--    of a listed number moves to the table's region; with no row, a scan of this character's
--    own number saved as Korean moves to Taiwan when the client says Taiwan.
function NS.ApplyRealmTable()
  local db = AHledgerDB
  if type(db) ~= "table" or type(db.scans) ~= "table" then return 0, nil end
  local info = clientInfo()
  local changed = 0
  for _, sc in pairs(db.scans) do
    if type(sc) == "table" and sc.realm == "" and type(sc.server) == "number" then
      -- The scan's own region decides whether a row is about it, not this character's.
      local region, ruleset = serverRowRaw(sc.server)
      if region and not sameRegionFamily(region, sc.region) then region, ruleset = nil, nil end
      local touched = false
      if ruleset and sc.ruleset ~= ruleset then
        sc.ruleset = ruleset
        touched = true
      end
      if sc.region == "kr" or sc.region == "tw" then
        -- Only ever Korea to Taiwan, by a row or by this client: see ClientInfo.
        local to = region == "tw" and "tw" or nil
        -- With no row, only Korea to Taiwan, and only for this character's own number: a scan
        -- saved as Korean may be one 0.15.1 relabelled, and this client says Taiwan. A scan
        -- saved as Taiwanese was placed there on evidence, and is not moved back on the
        -- client's word alone.
        if not to and sc.server == info.server and sc.region == "kr" and info.region == "tw" then to = "tw" end
        if to and sc.region ~= to then
          sc.region = to
          touched = true
        end
      end
      if touched then changed = changed + 1 end
    end
  end
  local line
  local memory = realmMemory()
  local _, listed = serverRow(info.server)
  local chosen = memory and info.server and memory.ruleset[info.server] or nil
  if listed and chosen and chosen ~= listed then
    -- The answer is dropped, not rewritten: what is kept there is only ever the player's own
    -- word, so this is said once, and if the row is ever withdrawn the player is asked again.
    memory.ruleset[info.server] = nil
    line = string.format("AHledger now knows this realm from other players' scans: it is %s, not %s as it was set with /ahl realm.%s",
      NS.RULESET_LABEL[listed] or tostring(listed), NS.RULESET_LABEL[chosen] or tostring(chosen),
      changed > 0 and " Saved scans are marked to match; type /reload and AHledger sync 0.2.33 or newer sends them again" or " Nothing else needs doing")
  end
  if changed > 0 or line then NS.ResetRealmCache() end
  return changed, line
end

-- Drops what the addon remembers about this server number: the realm name, the choice, and its
-- trust in this character's older records. For a memory that turned out wrong. Scans marked by
-- the choice lose the mark, and wait for a new answer.
function NS.ForgetRealm()
  local memory = realmMemory()
  local server = NS.ServerId()
  if not memory or not server then return false end
  memory.server[server] = nil
  memory.ruleset[server] = nil
  memory.conflict[server] = nil
  memory.told[server] = nil
  memory.asked[server] = nil
  memory.forgot[server] = true
  NS.ResetRealmCache()
  markScans(server, nil)
  -- A realm the table lists keeps its marks: forgetting drops only what this addon remembered.
  NS.ApplyRealmTable()
  return true
end

-- Once per server number: the line that says a realm name is a remembered one, and how to undo
-- it. A name taken from older records is the one thing here the player did not say and the game
-- did not say, so the player is shown it.
function NS.RememberedRealmText()
  local info = clientInfo()
  local memory = realmMemory()
  if info.realm == "" or info.realmSource == "client" or not info.realmSource or not memory or not info.server then return nil end
  if memory.told[info.server] then return nil end
  memory.told[info.server] = true
  return string.format("the game no longer tells addons your realm. AHledger takes this character to be on %s, from what it saved before. If that is wrong, type /ahl realm forget", info.realm)
end

-- The market key this character's prices belong to: game/ruleset/faction/region, matching the
-- site's market slugs. The options panel can override it.
function NS.Market()
  local override = NS.Setting("market")
  if type(override) == "string" and override ~= "" then return override end
  return (NS.ClientMarket())
end

-- The market of the realm and faction the client is on, whatever the options pin: the one a scan
-- taken here belongs to. With no realm name and no answer from the player the ruleset is unknown and
-- this answers the Normal market, as it always has for a name with no ruleset word; the second
-- value is false then, so the caller can say so.
function NS.ClientMarket()
  local info = clientInfo()
  local region = info.region ~= "unknown" and info.region or "us"
  local ruleset = NS.ClientRuleset()
  -- Each region is its own economy (Forever opens its EU servers with the US ones), so an EU
  -- character prices on the EU market even before it has prices; showing US prices instead would
  -- be wrong numbers presented as right. Pre-launch realms are US realms (ClientInfo).
  return string.format("forever/%s/%s/%s", ruleset or "normal", (info.faction or "unknown"):lower(), region), ruleset ~= nil
end

-- What to tell a player whose market cannot be told, or nil when it can (or when the client
-- does not know the character yet). No ruleset is offered as the default: a line copied as
-- printed must not be a wrong answer.
function NS.MarketUnknownText()
  if NS.ClientRuleset() then return nil end
  if not NS.ServerId() then return nil end
  return "the game no longer tells addons your realm, so AHledger cannot tell which auction house this character uses. Tell it once by typing the one that fits your realm: /ahl realm normal (a PvE realm), /ahl realm pvp, /ahl realm rp, /ahl realm rppvp or /ahl realm hardcore. Until then scans are kept but not sent, and prices are the Normal realm's unless you pinned a market"
end

-- The realm for a chat line: its name, or what stands in for one when the client gives none.
function NS.RealmText(info, ruleset)
  info = info or clientInfo()
  if info.realm ~= "" then return info.realm end
  ruleset = ruleset or (NS.ClientRuleset())
  if ruleset then return "the " .. (NS.RULESET_LABEL[ruleset] or ruleset) .. " auction house" end
  return "a realm the game did not name"
end

-- True when a stored scan was taken where this character is: the same realm and faction, or,
-- with no realm name, the same server number and faction. Two realms with no name are not
-- the same place, so a scan with neither a name nor a number matches nothing.
function NS.ScanIsHere(sc, info)
  info = info or clientInfo()
  if type(sc) ~= "table" or sc.faction ~= info.faction then return false end
  if info.realm ~= "" then return sc.realm == info.realm end
  return sc.realm == "" and sc.server ~= nil and sc.server == info.server
end

-- "forever/pvp/horde/us" -> "PvP Horde (US)", the way the site names markets.
local RULESET_LABEL = { normal = "Normal", pvp = "PvP", rp = "RP", rppvp = "RP PvP", hardcore = "Hardcore" }
NS.RULESET_LABEL = RULESET_LABEL
function NS.MarketLabel(market)
  market = market or NS.Market()
  local _, ruleset, faction, region = market:match("^([^/]+)/([^/]+)/([^/]+)/([^/]+)$")
  if not ruleset then return market end
  return string.format("%s %s (%s)", RULESET_LABEL[ruleset] or ruleset, faction:gsub("^%l", string.upper), region:upper())
end

-- Gold formatting: 184g 20s 5c, dropping copper above 10g and silver above 1,000g.
function NS.Gold(copper)
  copper = tonumber(copper)
  if not copper then return "-" end
  local neg = copper < 0
  copper = math.abs(math.floor(copper + 0.5))
  local g = math.floor(copper / 10000)
  local s = math.floor((copper % 10000) / 100)
  local c = copper % 100
  local out
  if g >= 1000 then
    out = string.format("%s|cffffd700g|r", tostring(g):reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", ""))
  elseif g >= 10 then
    out = s > 0 and string.format("%d|cffffd700g|r %d|cffc7c7cfs|r", g, s) or string.format("%d|cffffd700g|r", g)
  elseif g > 0 then
    local parts = { string.format("%d|cffffd700g|r", g) }
    if s > 0 then parts[#parts + 1] = string.format("%d|cffc7c7cfs|r", s) end
    if c > 0 then parts[#parts + 1] = string.format("%d|cffeda55fc|r", c) end
    out = table.concat(parts, " ")
  elseif s > 0 then
    out = c > 0 and string.format("%d|cffc7c7cfs|r %d|cffeda55fc|r", s, c) or string.format("%d|cffc7c7cfs|r", s)
  else
    out = string.format("%d|cffeda55fc|r", c)
  end
  return (neg and "-" or "") .. out
end

function NS.ItemIdFromLink(link)
  if type(link) ~= "string" then return nil end
  local id = link:match("item:(%d+)")
  return id and tonumber(id) or nil
end

-- ---------------------------------------------------------------------------------------------
-- Scanner
--
-- A scan has three phases, and only one of them can show real progress.
--
-- Waiting: ReplicateItems is one request, and the server says nothing until the whole listing
-- is ready, then fires REPLICATE_ITEM_LIST_UPDATE once. There is no "40% done" to show, so the
-- button shows the one true number, the seconds elapsed, and keeps waiting. There is no cutoff:
-- the old 45 second limit discarded listings that arrived at 46, having already spent the
-- server's once-per-15-minutes allowance. A request the server drops fires
-- AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED, which ends the wait; closing the house ends it too.
--
-- Saving: packing 50,000 rows in one loop froze the client for a moment, so it runs in slices
-- across frames (by time since 0.13.3, see Frame slices), and here the count is real:
-- "Saving 31,000 / 53,074".
--
-- Saved: "saved" means saved in memory. The client writes SavedVariables only at logout and
-- /reload, and AHledger sync reads the disk, so a scan made this session is not sent until one
-- of those happens. The result stays on the button, and everything that reports the scan says
-- to reload until it is.
-- ---------------------------------------------------------------------------------------------

local PACK_CHUNK = 4000 -- listings packed per frame while saving, when there is no clock
local LONG_WAIT_NOTE = 90 -- seconds before chat says once that a wait is long but not dead
local NO_REPLY_S = 180 -- seconds after which the request has almost certainly been dropped
local noReplyNoted = false
local packing = nil -- { index, count, pieces, n, skipped, slicer, all } while a listing is being packed
local ticker = nil
local refusedAt = nil -- when the server last dropped a request
local longWaitNoted = false
  noReplyNoted = false
local finishScan -- defined below packStep, which calls it

-- "53,074". UI.lua has the same, but it loads after this file.
local function comma(n)
  local s = tostring(math.floor(tonumber(n) or 0))
  return (s:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", ""))
end

-- The wall clock when this file loaded. A scan newer than this has not been through a logout
-- or /reload, so it is not on disk yet and sync cannot have uploaded it.
NS.SessionStart = now()

-- The newest scan for this realm and faction. Should the client start a session without its
-- saved variables (the pre-launch client did, after every reload), the time and size of the last
-- scan are mirrored into CVars by Persist.lua and read from there, which keeps the throttle
-- countdown honest across a reload rather than inviting a request the server will refuse.
local function lastScan()
  local db = ensureDb()
  local info = clientInfo()
  for i = #db.scans, 1, -1 do
    local s = db.scans[i]
    if NS.ScanIsHere(s, info) then return s end
  end
  -- The mirror strips punctuation and spaces from names (Persist.lua), so compare that way.
  -- With no realm name the mirror cannot say where the scan was taken; the server number
  -- saved beside it can.
  local function plain(v) return (tostring(v or ""):gsub("[^%w%./%-]", "")) end
  local sameRealm = plain(db.lastScanRealm) == plain(info.realm)
  if info.realm == "" then sameRealm = sameRealm and db.lastScanServer ~= nil and db.lastScanServer == info.server end
  if db.lastScanAt and sameRealm and plain(db.lastScanFaction) == plain(info.faction) then
    return { ts = db.lastScanAt, count = db.lastScanCount or 0, realm = info.realm, faction = info.faction, mirrored = true }
  end
  return nil
end
NS.LastScan = lastScan

-- Seconds until the server is likely to accept another full listing, or 0. The last scan on
-- record explains a refusal while its interval is still running, so the wait counts from it. A
-- refusal after that interval means somebody else spent the allowance (another addon makes the
-- same request), and the full interval from the refusal is the only honest guess.
local function nextScanIn()
  local last = lastScan()
  if last and last.ts then
    local wait = last.ts + AUTO_SCAN_MIN_INTERVAL - now()
    if wait > 0 then return wait end
  end
  if refusedAt then return math.max(0, refusedAt + AUTO_SCAN_MIN_INTERVAL - now()) end
  return 0
end

local function canAutoScan()
  local db = ensureDb()
  if not db.settings.autoScan then return false end
  return nextScanIn() <= 0
end

-- Everything a button or a tooltip needs to describe the scanner, in one place.
--   phase: "idle" | "queued" | "waiting" | "saving" | "blocked"
function NS.ScanState()
  local state = { phase = "idle" }
  if scanning and packing then
    state.phase = "saving"
    state.packed = packing.index
    state.total = packing.count
  elseif scanning then
    state.phase = requestPending and "queued" or "waiting"
    state.elapsed = now() - (scanRequestedAt or now())
  else
    local wait = nextScanIn()
    if wait > 0 then
      state.phase = "blocked"
      state.nextIn = wait
      local last = lastScan()
      state.refused = refusedAt ~= nil and (not last or refusedAt >= (last.ts or 0))
    end
  end
  local last = lastScan()
  if last then
    state.last = last
    state.unsent = (last.ts or 0) >= NS.SessionStart and not last.mirrored
    state.contribute = ensureDb().settings.contribute and true or false
  end
  return state
end

local function minutes(seconds)
  return math.max(1, math.ceil(seconds / 60))
end

-- The text for a scan button in the current state. Pure, so the harness can check it.
function NS.ScanButtonText(state)
  if state.phase == "queued" then return string.format("Queued... %ds", state.elapsed or 0) end
  if state.phase == "waiting" then
    -- A listing lands within about ninety seconds. Past three minutes the server has almost
    -- certainly dropped the request without saying so; the wait goes on, since a late listing
    -- is still worth saving, but the button stops pretending it is coming.
    if (state.elapsed or 0) >= NO_REPLY_S then return string.format("No reply %ds", state.elapsed or 0) end
    return string.format("Scanning... %ds", state.elapsed or 0)
  end
  if state.phase == "saving" then return string.format("Saving %s / %s", comma(state.packed or 0), comma(state.total or 0)) end
  if state.phase == "blocked" then
    -- A saved scan reaches the site only after the client writes it to disk, which a reload does.
    -- That matters more than the countdown, which the tooltip and footer still show.
    if state.unsent and state.contribute then return "/reload to send" end
    return string.format("Next scan: %d min", minutes(state.nextIn))
  end
  return "AHledger scan"
end

-- The lines under a scan button or on the minimap tooltip.
function NS.ScanStatusLines(tt, state)
  state = state or NS.ScanState()
  if state.phase == "queued" then
    tt:AddLine("Waiting for the auction house request channel. The full listing has not been requested yet.", 1, 1, 1, true)
  elseif state.phase == "waiting" then
    if (state.elapsed or 0) >= NO_REPLY_S then
      tt:AddLine("No reply from the server after three minutes: it has probably dropped the request. Close the auction house and open it again to try once the countdown allows.", 1, 1, 1, true)
    else
      tt:AddLine("Waiting for the server's full listing. Large houses take a while; closing the auction house cancels.", 1, 1, 1, true)
    end
  elseif state.phase == "saving" then
    tt:AddLine("Packing the listing.", 1, 1, 1, true)
  elseif state.phase == "blocked" then
    if state.refused then
      tt:AddLine("The server refused the last request. It allows about one full listing every 15 minutes.", 1, 1, 1, true)
    else
      tt:AddLine("The server allows about one full listing every 15 minutes. /ahl scan tries anyway.", 1, 1, 1, true)
    end
  end
  local last = state.last
  if last then
    tt:AddLine(string.format("Last scan: %s listings, %s", comma(last.count or 0), (NS.UI and NS.UI.AgoText(now() - (last.ts or now()))) or ""), 1, 1, 1)
    if state.unsent then
      if ensureDb().settings.contribute then
        tt:AddLine("Not sent yet: type /reload so AHledger sync can upload it.", 1, 0.82, 0.2, true)
      else
        tt:AddLine("Contribution is off; it stays on this machine.", 0.7, 0.7, 0.72, true)
      end
    end
  else
    tt:AddLine("No scan for this realm and faction yet.", 0.7, 0.7, 0.72)
  end
end

-- ---------------------------------------------------------------------------------------------
-- Save and upload (0.9.10)
--
-- The client writes SavedVariables only at logout and /reload, so a scan made this session sits
-- unseen by AHledger sync until one of those happens. ReloadUI() is that write, one click away.
-- It is never called on its own: a player presses the button or types /ahl upload, and never in
-- combat, where the game would refuse it anyway.
-- ---------------------------------------------------------------------------------------------

-- Reloads the interface so the saved file is written. Returns true when it did, false with a
-- chat line when it could not.
function NS.UploadNow()
  if InCombatLockdown and InCombatLockdown() then
    print_("cannot reload in combat; type /reload (or press Save and upload) once the fight is over")
    return false
  end
  if not ReloadUI then
    print_("this client has no ReloadUI; type /reload so AHledger sync can send the scan")
    return false
  end
  print_("saving the scan to disk so AHledger sync can send it...")
  ReloadUI()
  return true
end

-- True while the Save and upload button has a job: a scan from this session is not on disk,
-- contribution is on, and the player has not turned the button off.
function NS.UploadButtonWanted(state)
  state = state or NS.ScanState()
  if not NS.Setting("reloadPrompt") then return false end
  if state.phase ~= "blocked" then return false end
  return state.unsent == true and state.contribute == true
end

-- ---------------------------------------------------------------------------------------------
-- Reload on leaving the house (0.10.0)
--
-- The option autoUpload, off by default: when the auction house closes with a scan from this
-- session still unsent, the interface reloads a moment later, which writes the scan for sync.
-- The player turned it on knowing what it does; it still never runs in combat, and it says so
-- in chat first. Pure apart from the setting, for the harness.
-- ---------------------------------------------------------------------------------------------

local AUTO_UPLOAD_DELAY = 1.5 -- seconds after the house closes, so its frame is gone first

function NS.AutoUploadWanted(state)
  state = state or NS.ScanState()
  if not NS.Setting("autoUpload") then return false end
  if state.phase == "queued" or state.phase == "waiting" or state.phase == "saving" then return false end
  return state.unsent == true and state.contribute == true
end

-- Called when the house closes. Returns true when a reload was scheduled.
function NS.AutoUploadOnClose()
  if not NS.AutoUploadWanted() then return false end
  if InCombatLockdown and InCombatLockdown() then
    print_("the scan will be saved for sync when you next reload; not reloading in combat")
    return false
  end
  print_("reloading in a moment to save the scan for AHledger sync (/ahl set autoUpload off stops this)")
  if C_Timer and C_Timer.After then
    C_Timer.After(AUTO_UPLOAD_DELAY, function()
      if NS.AutoUploadWanted() then NS.UploadNow() end
    end)
  else
    NS.UploadNow()
  end
  return true
end

local buttons = {}
local uploadButton = nil
local startTicker -- defined below; the clock runs whenever a button shows something that moves

local function applyButton(b, state)
  b:SetText(NS.ScanButtonText(state))
  if state.phase == "idle" then b:Enable() else b:Disable() end
end

-- The Save and upload button stands where the scan button does, while that one would only say
-- "/reload to send": one slot, no overlap with the house's own search bar.
local function placeUploadButton(state)
  if not uploadButton or not scanButton then return end
  if NS.UploadButtonWanted(state) and NS.Setting("scanButton") then
    scanButton:Hide()
    uploadButton:Show()
  else
    uploadButton:Hide()
  end
end

local function setButtonState()
  local state = NS.ScanState()
  for _, b in ipairs(buttons) do
    if b == scanButton and not NS.Setting("scanButton") then
      b:Hide()
    else
      b:Show()
      applyButton(b, state)
    end
  end
  placeUploadButton(state)
  if NS.RefreshScanFooter then NS.RefreshScanFooter() end
  if state.phase ~= "idle" then startTicker() end
end
NS.RefreshScanButton = setButtonState

-- Any button that starts a scan registers here so every one of them shows the same state.
function NS.RegisterScanButton(b)
  buttons[#buttons + 1] = b
  b:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    NS.ScanStatusLines(GameTooltip)
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)
  applyButton(b, NS.ScanState())
end

-- One clock while anything on the button is counting: seconds up while waiting, minutes down
-- while blocked. Stops on its own when there is nothing to count.
startTicker = function()
  if ticker or not (C_Timer and C_Timer.NewTicker) then return end
  ticker = C_Timer.NewTicker(1, function()
    local state = NS.ScanState()
    if state.phase == "waiting" and state.elapsed >= LONG_WAIT_NOTE and not longWaitNoted then
      longWaitNoted = true
      print_(string.format("still waiting after %ds. The server sends the listing all at once when it is ready; closing the auction house cancels", LONG_WAIT_NOTE))
    end
    if state.phase == "waiting" and state.elapsed >= NO_REPLY_S and not noReplyNoted then
      noReplyNoted = true
      print_("no reply from the server after three minutes; it has probably dropped the request. Close the auction house and open it again to try once the countdown allows")
    end
    setButtonState()
    if state.phase == "idle" then
      ticker:Cancel()
      ticker = nil
    end
  end)
end

local function endScan()
  scanning = false
  requestPending = false
  requestGeneration = requestGeneration + 1
  queuedAt = nil
  packing = nil
  setButtonState()
end

-- Packs one slice of listings, then yields a frame, until the whole list is packed. The
-- replicate list stays readable until the next request or the house closes; once the house
-- closes (`all`) the rest is packed at once rather than lost. Each slice's rows are joined into
-- one piece as it ends, so the save at the end joins one piece per frame instead of every row.
local function packStep()
  local p = packing
  if not p then return end
  local ok, err = pcall(function()
    local getInfo, getTimeLeft = C_AuctionHouse.GetReplicateItemInfo, C_AuctionHouse.GetReplicateItemTimeLeft
    local slicer, all = p.slicer, p.all
    if not all then
      -- Saving now spans many frames. A listing replaced meanwhile (another addon's scan once the
      -- server allows it) would mix two listings in one scan: start again on the new one. One
      -- cleared is a scan lost, and is said so rather than saved short.
      local live = C_AuctionHouse.GetNumReplicateItems and C_AuctionHouse.GetNumReplicateItems()
      if live and live ~= p.count then
        if live <= 0 then
          p.cleared = true
          return
        end
        p.index, p.count, p.pieces, p.n, p.skipped = 0, live, {}, 0, 0
      end
      slicer:Begin(PACK_CHUNK)
    end
    local parts, k = {}, 0
    local index, count = p.index, p.count
    while index < count and (all or slicer:More()) do
      local _, _, stack, _, _, _, _, _, _, buyout, bid, _, _, _, _, _, itemID = getInfo(index)
      if itemID and itemID > 0 and stack and stack > 0 then
        local timeLeft = getTimeLeft(index) or 0
        k = k + 1
        -- Prices are written with %.0f, not %d: the client's %d is a 32-bit integer, and one
        -- listing at 99,999,999,999,999 copper (somebody's joke, or a mistake) threw "integer
        -- overflow" and took the whole scan with it. A number that large is still a number;
        -- what to do with it is decided at upload, where anything past the copper cap is dropped.
        parts[k] = string.format("%d:%d:%.0f:%.0f:%d", itemID, stack, tonumber(buyout) or 0, tonumber(bid) or 0, timeLeft)
      else
        p.skipped = p.skipped + 1
      end
      index = index + 1
    end
    if k > 0 then
      p.pieces[#p.pieces + 1] = table.concat(parts, ";")
      p.n = p.n + k
    end
    p.index = index
    if not all then slicer:End() end
  end)
  if not ok then
    endScan()
    print_("the listing could not be read (" .. tostring(err) .. "); scan discarded")
    return
  end
  if p.cleared then
    endScan()
    print_("the listing was cleared before it was saved; scan discarded. Try /ahl scan again once the countdown allows")
    return
  end
  setButtonState()
  if p.index >= p.count then
    finishScan()
  elseif C_Timer and C_Timer.After then
    C_Timer.After(0, packStep)
  else
    packStep()
  end
end

finishScan = function()
  local p = packing
  local data, n, skipped = table.concat(p.pieces, ";"), p.n, p.skipped
  if n == 0 then
    -- Saving it would record the house as empty and start the countdown for nothing.
    endScan()
    print_("the listing arrived empty; nothing saved. If the house is not actually empty, try /ahl scan again")
    return
  end
  local db = ensureDb()
  local info = clientInfo()
  local scan = {
    realm = info.realm,
    faction = info.faction,
    region = info.region,
    ts = now(),
    build = info.build,
    addon = NS.VERSION,
    full = true,
    count = n,
    data = data,
    -- The server number from the character's GUID, and the ruleset when the realm name does
    -- not say it (0.15.1): build 71037 gives no realm name, and a scan with neither a realm
    -- nor a ruleset cannot be placed on a market.
    server = info.server,
  }
  if info.realm == "" then scan.ruleset = (NS.ClientRuleset()) end
  -- A name the game did not give this session is marked as remembered.
  if info.realm ~= "" and info.realmSource ~= "client" then scan.realmBy = info.realmSource end
  table.insert(db.scans, scan)
  local perMarket = 0
  for i = #db.scans, 1, -1 do
    local s = db.scans[i]
    if s.realm == scan.realm and s.faction == scan.faction and s.ruleset == scan.ruleset then
      perMarket = perMarket + 1
      if perMarket > MAX_SCANS_PER_MARKET then table.remove(db.scans, i) end
    end
  end
  while #db.scans > MAX_SCANS_TOTAL do table.remove(db.scans, 1) end
  db.lastScanAt = scan.ts
  db.lastScanCount = n
  db.lastScanRealm = scan.realm
  db.lastScanServer = scan.server
  db.lastScanFaction = scan.faction
  refusedAt = nil
  endScan()
  if NS.PersistSave then NS.PersistSave(true) end
  -- Tooltips take their lowest prices and listed counts from this scan as soon as it is read
  -- (0.13.1), without waiting for the reload that sends it and the table built from it.
  local used = NS.UseOwnScan and NS.UseOwnScan(scan) or false
  local tail = " Contribution is off; it stays on this machine."
  if db.settings.contribute then
    tail = db.settings.reloadPrompt
      and " Type /reload (or press Save and upload) so sync can send it."
      or " Type /reload so AHledger sync can upload it."
  end
  local unsendable = info.realm == "" and not scan.ruleset
  -- A scan nothing can place is not one a reload sends, so the reload line is left off.
  if unsendable and db.settings.contribute then tail = "" end
  print_(string.format("scan saved: %s listings on %s (%s)%s.%s%s",
    comma(n), NS.RealmText(info, scan.ruleset), info.faction, skipped > 0 and string.format(", %d without item ids skipped", skipped) or "",
    used and " Your prices use it now." or "", tail))
  if unsendable then
    print_("this scan cannot be sent yet: " .. (NS.MarketUnknownText() or "type /ahl realm to say which kind of realm this is") .. ".")
    -- The same question as a dialog (RealmAsk.lua): the chat line is easy to miss.
    if NS.AskRealm then pcall(NS.AskRealm, "scan") end
  end
  -- What the scan found, right here in chat, so the scan button pays off without opening anything.
  if db.settings.scanSummary and NS.DealSummary and NS.ScanSummaryText then
    local function say()
      local ok, text = pcall(function() return NS.ScanSummaryText(NS.DealSummary()) end)
      if ok and text then print_(text) end
      -- Once per weekly report, the line to read it (Site.lua; off with siteLinks).
      local nudge = NS.ReportNudge and NS.ReportNudge(db, time and time() or nil)
      if nudge then print_(nudge) end
    end
    -- The deals need the scan read through (Deals.lua), which takes a few frames on a full house.
    if NS.WithScanMinima then NS.WithScanMinima(scan, say) else say() end
  end
  if NS.RefreshBar then NS.RefreshBar() end
end

-- The player's own scan has been read into the prices (Prices.lua): redraw what shows them, and
-- let the watchlist see the fresh lowest prices.
function NS.OnPricesChanged()
  if NS.RefreshWindow then NS.RefreshWindow() end
  if NS.RefreshBar then NS.RefreshBar() end
  if NS.RefreshBroker then NS.RefreshBroker() end
  if NS.CheckAlerts then NS.CheckAlerts() end
end

local function beginPacking()
  -- Another addon can deliver a listing while our request is still queued. Use it
  -- and invalidate the pending send before packing yields to another frame.
  requestPending = false
  requestGeneration = requestGeneration + 1
  queuedAt = nil
  local count = C_AuctionHouse.GetNumReplicateItems() or 0
  packing = { index = 0, count = count, pieces = {}, n = 0, skipped = 0, slicer = NS.NewSlicer() }
  setButtonState()
  packStep()
end

-- The opening browse request can still hold the throttle channel when the house opens.
-- ReplicateItems can then return without a listing ever arriving. Wait before sending;
-- polling checks readiness only and never retries a request that has been sent.
local function trySendScanRequest(generation)
  if generation ~= requestGeneration or not scanning or not requestPending then return end
  local house = AuctionHouseFrame or AuctionFrame
  if house and house.IsShown and not house:IsShown() then endScan(); return end
  local api = C_AuctionHouse
  if api.IsThrottledMessageSystemReady and not api.IsThrottledMessageSystemReady() then
    if now() - (queuedAt or now()) >= 30 then
      endScan()
      print_("the auction house request channel stayed busy for 30 seconds; no scan requested. Try again once the search finishes")
      return
    end
    if C_Timer and C_Timer.After then
      C_Timer.After(0.1, function() trySendScanRequest(generation) end)
    end
    return
  end
  requestPending = false -- latch before the native call: events can be synchronous
  scanRequestedAt = now()
  setButtonState()
  api.ReplicateItems()
end

local function startScan(manual)
  if scanning then
    if manual then print_("a scan is already running") end
    return
  end
  if not C_AuctionHouse or not C_AuctionHouse.ReplicateItems then
    print_("this client does not expose C_AuctionHouse.ReplicateItems; scanning is unavailable")
    return
  end
  if not AuctionHouseFrame and not AuctionFrame then
    print_("open the auction house first")
    return
  end
  local wait = nextScanIn()
  if wait > 0 and manual then
    -- A typed command is a decision; the buttons are disabled while this is true.
    print_(string.format("trying, but the server allows about one full listing every 15 minutes and the last was %d min ago", minutes(AUTO_SCAN_MIN_INTERVAL - wait)))
  end
  scanning = true
  requestPending = true
  requestGeneration = requestGeneration + 1
  queuedAt = now()
  packing = nil
  longWaitNoted = false
  noReplyNoted = false
  scanRequestedAt = now()
  setButtonState()
  startTicker()
  if manual then print_("preparing to request the full listing from the server...") end
  trySendScanRequest(requestGeneration)
end
NS.StartScan = startScan

local function ensureButton()
  if scanButton then
    setButtonState()
    return
  end
  local parent = AuctionHouseFrame or AuctionFrame
  if not parent then return end
  -- On the modern house the button joins the search bar, in the gap between the search box
  -- and the Filter button, as a child of the bar so it is drawn with the bar's own buttons.
  -- Right of Search there is no room: that button already touches the frame's edge. In the
  -- title bar the Forever client drew its border over the button: present and invisible.
  local bar = AuctionHouseFrame and AuctionHouseFrame.SearchBar
  if type(bar) ~= "table" then bar = nil end
  local home = bar or parent
  scanButton = CreateFrame("Button", "AHledgerScanButton", home, "UIPanelButtonTemplate")
  scanButton:SetSize(120, 22)
  if bar then
    local filter = type(bar.FilterButton) == "table" and bar.FilterButton or nil
    local search = type(bar.SearchButton) == "table" and bar.SearchButton or nil
    if filter then
      scanButton:SetPoint("RIGHT", filter, "LEFT", -12, 0)
      -- The search box stretches towards the Filter button, so it would run on under the
      -- scan button. Whatever anchor gives the box its right edge is re-pointed at the scan
      -- button, with the same gap the bar keeps between its own buttons; a box with no
      -- right anchor gets one.
      local box = type(bar.SearchBox) == "table" and bar.SearchBox or nil
      if box and box.GetNumPoints and box.GetPoint and box.ClearAllPoints then
        local points, hasRight = {}, false
        for i = 1, box:GetNumPoints() do
          local point, rel, relPoint, x, y = box:GetPoint(i)
          if point then
            if point:find("RIGHT") then
              hasRight = true
              points[#points + 1] = { point, scanButton, (point:gsub("RIGHT", "LEFT")), -12, 0 }
            else
              points[#points + 1] = { point, rel, relPoint, x, y }
            end
          end
        end
        if #points > 0 then
          box:ClearAllPoints()
          for _, p in ipairs(points) do box:SetPoint(p[1], p[2], p[3], p[4], p[5]) end
          if not hasRight then box:SetPoint("RIGHT", scanButton, "LEFT", -12, 0) end
        end
      end
    elseif search then
      scanButton:SetPoint("RIGHT", search, "LEFT", -8, 0)
    else
      scanButton:SetPoint("RIGHT", bar, "RIGHT", -8, 0)
    end
  else
    scanButton:SetPoint("TOPLEFT", parent, "TOPLEFT", 70, -12)
  end
  local level = home.GetFrameLevel and home:GetFrameLevel()
  if level then scanButton:SetFrameLevel(level + 5) end
  scanButton:SetScript("OnClick", function() startScan(true) end)
  NS.RegisterScanButton(scanButton)
  -- Save and upload: the same slot, shown in place of the scan button while a scan from this
  -- session waits for a reload (UI.lua loads after this file, so its helper is looked up here).
  if NS.UI and NS.UI.Button then
    uploadButton = NS.UI.Button(home, "Save and upload", 120, NS.UploadNow)
  else
    uploadButton = CreateFrame("Button", nil, home, "UIPanelButtonTemplate")
    uploadButton:SetSize(120, 22)
    uploadButton:SetText("Save and upload")
    uploadButton:SetScript("OnClick", NS.UploadNow)
  end
  _G.AHledgerUploadButton = uploadButton
  uploadButton:SetAllPoints(scanButton)
  if level then uploadButton:SetFrameLevel(level + 5) end
  uploadButton:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:AddLine("Save and upload", 1, 1, 1)
    GameTooltip:AddLine("Reloads the interface, which writes the scan to disk so AHledger sync can send it to ahledger.com. The same as typing /reload.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  uploadButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
  uploadButton:Hide()
  setButtonState()
end

-- ---------------------------------------------------------------------------------------------
-- Nudges (0.9.10): one line when the auction house opens and nobody has scanned this market
-- lately, and one line, ever, inviting a contributor to put a name on their scans.
-- ---------------------------------------------------------------------------------------------

local STALE_TABLE = 6 * 3600 -- seconds; past this the market counts as unscanned
local nudgedMarkets = {} -- markets already nudged this session

-- The line for a market whose prices are missing or old, or nil. Pure, for the harness: `age`
-- is the table's age in seconds, nil when there is no live table (none, or the starting prices).
function NS.ScanNudgeText(market, age, own)
  local label = NS.MarketLabel(market)
  -- 0.16.2: prices that are the player's own business to refresh. `own` is the starting
  -- prices' label, or true for a table sync stopped renewing or one that was pasted: other
  -- players may well have scanned the house since, so "nobody has scanned" would be false.
  if type(own) == "string" then
    return string.format("%s is on %s. Scan now and your tooltips use your scan straight away.", label, own)
  end
  if age == nil then
    return string.format("%s has no scan since launch yet. Scan now and your prices are the ones everyone sees.", label)
  end
  if age < STALE_TABLE then return nil end
  if own then
    local old = age >= 2 * 86400 and string.format("%d days", math.floor(age / 86400)) or string.format("%d hours", math.floor(age / 3600))
    return string.format("Your prices for %s are %s old. Scan now and your tooltips use your scan straight away.", label, old)
  end
  return string.format("Nobody has scanned %s in %d hours. Scan now and your prices are the ones everyone sees.", label, math.floor(age / 3600))
end

-- Once per session per market, when the house opens. Returns the line printed, or nil.
function NS.ScanNudge(market)
  market = market or NS.Market()
  if not NS.Setting("scanNudge") or nudgedMarkets[market] then return nil end
  if not NS.TableFor then return nil end -- Prices.lua not loaded: nothing to judge
  local t = NS.TableFor(market)
  local age, own = nil, nil
  local forever = not NS.IsForeverClient or NS.IsForeverClient()
  -- A scan prices the house the character is at, never a market pinned elsewhere.
  local here = market == NS.ClientMarket()
  if t and t.seed then
    if not forever or not here then return nil end
    if NS.OwnScanInUse(market) then
      -- Their scan prices the market: its age is what matters, and under six hours nothing does.
      age = NS.TableAge(market)
      if age == nil then return nil end
      own = true
    else
      own = NS.SeedLabel(market)
    end
  elseif t then
    age = NS.TableAge and NS.TableAge(market) or nil
    if age == nil then return nil end -- a table with no date is not one to call stale
    if forever and (t.imported or (NS.SyncStaleAge and NS.SyncStaleAge())) then
      if not here then return nil end
      own = true
    end
  end
  local line = NS.ScanNudgeText(market, age, own)
  if not line then return nil end
  nudgedMarkets[market] = true
  print_(line)
  return line
end

-- The invitation to the contributor leaderboard, once the first contribution with a scan in it
-- is seen (sync writes the numbers into AHledger_Data.lua). Marks db.optInNudge and returns the
-- line, or nil. Pure apart from the flag, for the harness.
function NS.OptInNudge(db, c)
  if db.optInNudge then return nil end
  if type(c) ~= "table" or (tonumber(c.scans) or 0) < 1 then return nil end
  db.optInNudge = true
  local lead = ""
  local rank, total = tonumber(c.rank), tonumber(c.contributors)
  if rank and rank > 0 and total and total > 0 then
    lead = string.format("You rank %d of %d contributors this week. ", rank, total)
  end
  return lead .. "Your scans are on ahledger.com. Put a name on them: choose one under Contributor leaderboard on your account page (ahledger.com/account)."
end

-- Events the scanner answers; the frame's handler below routes them here.
function NS.ScanEvent(event)
  if event == "AUCTION_HOUSE_SHOW" then
    ensureButton()
    -- Why the scan matters, before the auto scan runs: the market is unscanned or going stale.
    pcall(NS.ScanNudge)
    if canAutoScan() then startScan(false) end
    startTicker()
  elseif event == "AUCTION_HOUSE_CLOSED" then
    if scanning and packing then
      -- The listing is already here; finish packing it in one go rather than lose it.
      packing.all = true
      packStep()
      if scanning then
        endScan()
        print_("auction house closed while the listing was being saved; scan discarded")
      end
    elseif scanning then
      endScan()
      print_("auction house closed before the listing arrived; scan discarded")
    end
    -- With autoUpload on, a scan from this session goes to disk now rather than at logout.
    pcall(NS.AutoUploadOnClose)
  elseif event == "REPLICATE_ITEM_LIST_UPDATE" then
    if scanning and not packing then
      beginPacking()
    elseif not scanning and (AuctionHouseFrame or AuctionFrame) then
      -- Nobody here asked, or the wait was ended by a refusal that turned out to be for some
      -- other request. Either way the full listing is on the client now, and another addon's
      -- scan is as good as ours. One saved a moment ago is the same listing; skip that.
      local last = lastScan()
      if not last or (now() - (last.ts or 0)) >= 60 then
        print_("a full listing arrived without being asked for here; saving it")
        scanning = true
        scanRequestedAt = now()
        beginPacking()
      end
    end
  elseif event == "AUCTION_HOUSE_THROTTLED_SYSTEM_READY" then
    if requestPending then trySendScanRequest(requestGeneration) end
  elseif event == "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED" then
    -- While queued, no full-scan request exists yet: a dropped message is another query.
    if scanning and not packing and not requestPending then
      refusedAt = now()
      endScan()
      print_(string.format("the server refused the request; it allows about one full listing every 15 minutes. Next scan in %d min", minutes(nextScanIn())))
      startTicker()
    end
  end
end

-- ---------------------------------------------------------------------------------------------
-- Merchants
-- ---------------------------------------------------------------------------------------------

-- price, stack size, number available and whether it costs something other than money, for one
-- merchant row, from C_MerchantFrame.GetItemInfo where the client has it (a table) and the old
-- GetMerchantItemInfo global otherwise. nil when neither answers. A client without the global
-- raised "attempt to call a nil value" at every vendor up to 0.8.8.
function NS.MerchantItem(index)
  if C_MerchantFrame and C_MerchantFrame.GetItemInfo then
    local ok, info = pcall(C_MerchantFrame.GetItemInfo, index)
    if ok and type(info) == "table" then
      return info.price, info.stackCount, info.numAvailable, info.hasExtendedCost
    end
  end
  if GetMerchantItemInfo then
    local _, _, price, quantity, available, _, _, extendedCost = GetMerchantItemInfo(index)
    return price, quantity, available, extendedCost
  end
  return nil
end

-- The first error a guarded handler caught this session, for /ahl status and support: what
-- failed and the message, never shown as a popup. A note from another version is dropped.
NS.LastError = nil
function NS.NoteError(what, err)
  if NS.LastError then return end
  local msg = tostring(err or "unknown"):gsub("^.-AddOns[\\/]", ""):sub(1, 200)
  NS.LastError = { what = what, msg = msg, at = GetServerTime and GetServerTime() or time(), version = NS.VERSION }
  if type(AHledgerDB) == "table" then AHledgerDB.lastError = NS.LastError end
end

function NS.Status()
  local db = ensureDb()
  local info = clientInfo()
  local last = lastScan()
  local market = NS.Market()
  local blocked = NS.Forbidden or db.forbidden
  if blocked and blocked.fn and blocked.version ~= NS.VERSION then
    -- A block an earlier version ran into is not this version's problem; stop asking for it.
    blocked = nil
    db.forbidden = nil
  end
  if blocked and blocked.fn then
    print_(string.format("blocked call: %s (%s). Send this line through ahledger.com/contact.", blocked.fn, blocked.at and date("%Y-%m-%d %H:%M", blocked.at) or "time unknown"))
  end
  local caught = NS.LastError or db.lastError
  if caught and caught.version ~= NS.VERSION then
    caught = nil
    db.lastError = nil
  end
  if caught and caught.msg then
    print_(string.format("caught error in %s: %s. Send this line through ahledger.com/contact.", caught.what or "?", caught.msg))
  end
  -- The name the bags, bank and gold are kept under (0.15.2), so a player can see it is read whole.
  if NS.IsForeverClient() then
    local full, _, surname = NS.PlayerName()
    if full then
      print_("character: " .. full .. (surname and "" or " (the game gave no surname; characters are still kept apart in game)"))
    end
  end
  print_(string.format("v%s%s | %s %s %s | market %s | auto-scan %s | contribute %s | %d scan(s) stored | %d source line(s) | %d quest(s)",
    NS.VERSION, db.settings.scannerOnly and " (scanner only)" or "", NS.RealmText(info), info.faction, info.region, market,
    db.settings.autoScan and "on" or "off", db.settings.contribute and "on" or "off", #db.scans,
    NS.ObservationCount and NS.ObservationCount() or 0, NS.QuestCount and NS.QuestCount() or 0))
  local changed = {}
  for k, d in pairs(DEFAULTS) do
    if db.settings[k] ~= d then changed[#changed + 1] = k .. "=" .. tostring(db.settings[k]) end
  end
  table.sort(changed)
  print_("options changed from default: " .. (#changed > 0 and table.concat(changed, ", ") or "none"))
  print_(NS.DiagLine())
  local t = NS.TableFor(market)
  -- Where the prices come from, and whether sync has written to this game folder (0.16.2).
  for _, l in ipairs(NS.PriceSourceLines(market)) do print_(l) end
  if NS.OwnScanInUse and NS.OwnScanInUse(market) then
    print_(string.format("lowest prices, medians and listed counts come from your scan %s until a newer price table loads", NS.UI.AgoText(NS.TableAge(market) or 0)))
  end
  if last then
    local age = now() - (last.ts or 0)
    print_(string.format("last scan here: %d listings, %d min ago", last.count or 0, math.floor(age / 60)))
  else
    print_(string.format("no scan stored on this PC for %s %s yet%s; open the auction house and /ahl scan", NS.RealmText(info), info.faction, t and " (the price table above is from other players' scans)" or ""))
  end
  local c = NS.ContributionText and NS.ContributionText(NS.Contribution and NS.Contribution())
  if c then print_(c) end
  if NS.ObserveFullness then
    local f = NS.ObserveFullness()
    if f >= 0.5 then
      print_(string.format("item source table %d%% full; the saved file is written at logout or /reload, which is when sync can send it", math.floor(f * 100)))
    end
  end
end

SLASH_AHLEDGER1 = "/ahledger"
SLASH_AHLEDGER2 = "/ahl"
SlashCmdList["AHLEDGER"] = function(msg)
  local cmd, arg = msg:match("^(%S*)%s*(.-)$")
  cmd = (cmd or ""):lower()
  local db = ensureDb()
  if cmd == "scan" then
    startScan(true)
  elseif cmd == "upload" then
    NS.UploadNow()
  elseif cmd == "status" then
    NS.Status()
  elseif cmd == "import" then
    if NS.ShowImport then NS.ShowImport() end
  elseif cmd == "watch" then
    if NS.WatchCommand then NS.WatchCommand(arg) end
  elseif cmd == "bar" then
    if NS.BarCommand then NS.BarCommand(arg) end
  elseif cmd == "set" then
    local key, value = (arg or ""):match("^(%S+)%s*(%S*)$")
    if key and DEFAULTS[key] ~= nil and type(DEFAULTS[key]) == "boolean" then
      value = (value or ""):lower()
      local v = value == "on" or value == "true" or value == "1"
      if value == "" then v = not db.settings[key] end
      if key == "scannerOnly" and NS.ScannerOnlyCommand then
        -- The preset, which says what it changed, or that nothing needed to.
        NS.ScannerOnlyCommand(v and "on" or "off")
      else
        NS.SetSetting(key, v)
        print_(key .. ": " .. (v and "on" or "off"))
      end
    else
      local keys = {}
      for k, d in pairs(DEFAULTS) do if type(d) == "boolean" then keys[#keys + 1] = k end end
      table.sort(keys)
      print_("usage: /ahl set <" .. table.concat(keys, "|") .. "> on|off")
    end
  elseif cmd == "market" then
    local v = ((arg or ""):lower():gsub("^%s+", ""):gsub("%s+$", ""))
    -- A bare ruleset word is the answer to "which kind of realm", not a market to pin; a pin
    -- already set is left as it is.
    if v == "pve" or (not v:find("/", 1, true) and NS.RulesetOfMarket("forever/" .. v .. "/horde/us")) then
      SlashCmdList["AHLEDGER"]("realm " .. v)
      return
    end
    if v == "" or v == "detect" then NS.SetSetting("market", "") else NS.SetSetting("market", v) end
    local pinned = NS.Setting("market") ~= ""
    local _, known = NS.ClientMarket()
    print_("market: " .. NS.MarketLabel(NS.Market()) .. (pinned and " (pinned)" or (known and " (detected)" or " (a guess: the game gave no realm)")))
    local unknown = NS.MarketUnknownText()
    if unknown then print_(unknown) end
  elseif cmd == "realm" then
    local v = ((arg or ""):lower():gsub("%s+", ""))
    -- Realm names say PvE; the market is called Normal.
    if v == "pve" then v = "normal" end
    local info = clientInfo()
    if v == "forget" then
      print_(NS.ForgetRealm() and "forgot what was remembered about this realm." or "the game has not named this character yet; try again in a moment.")
    elseif v ~= "" then
      local _, listed = NS.ServerRow(info.server)
      if info.realmSource == "client" then
        print_("the game names this realm (" .. info.realm .. "), so there is nothing to set.")
      elseif listed then
        print_(string.format("AHledger knows this realm from other players' scans: it is %s, so there is nothing to set. If that is wrong, tell us through the contact page on ahledger.com.", NS.RULESET_LABEL[listed] or listed))
      elseif not NS.RulesetOfMarket("forever/" .. v .. "/horde/us") then
        print_("usage: /ahl realm normal|pvp|rp|rppvp|hardcore (normal is a PvE realm), or /ahl realm forget")
      else
        local ok, marked = NS.SetRealmRuleset(v)
        if NS.RealmAskRefresh then pcall(NS.RealmAskRefresh) end
        if not ok then
          print_("the game has not named this character yet; try again in a moment.")
        else
          print_(string.format("this character's realm is set to %s.%s%s", NS.RULESET_LABEL[v] or v,
            NS.Setting("market") ~= "" and " Prices still follow your pinned market; /ahl market detect goes back to this realm's." or "",
            marked > 0 and string.format(" %d saved scan(s) are marked to match: type /reload and AHledger sync 0.2.33 or newer sends them.", marked) or ""))
        end
      end
    end
    if v == "" or v == "forget" then
      info = clientInfo()
      local ruleset, how = NS.ClientRuleset()
      if info.realm ~= "" then
        print_(string.format("realm: %s (%s)", info.realm, info.realmSource == "client" and "named by the game" or "remembered from before the game stopped naming it; /ahl realm forget if that is wrong"))
      elseif ruleset and how == "listed" then
        print_(string.format("realm: %s, known from other players' scans of this realm", NS.RULESET_LABEL[ruleset] or ruleset))
      elseif ruleset then
        print_(string.format("realm: %s, as you set it with /ahl realm", NS.RULESET_LABEL[ruleset] or ruleset))
      else
        print_(NS.MarketUnknownText() or "realm: the game has not named this character yet.")
      end
    end
  elseif cmd == "auto" then
    arg = (arg or ""):lower()
    if arg == "on" then db.settings.autoScan = true
    elseif arg == "off" then db.settings.autoScan = false end
    print_("auto-scan " .. (db.settings.autoScan and "on" or "off"))
  elseif cmd == "clear" then
    db.scans = {}
    if NS.ForgetOwnScan then NS.ForgetOwnScan() end
    print_("stored scans cleared")
  elseif cmd == "" then
    if NS.ToggleWindow then NS.ToggleWindow() else NS.Status() end
  elseif cmd == "deals" or cmd == "bags" or cmd == "craft" or cmd == "crafting" or cmd == "ledger" then
    if NS.OpenWindow then NS.OpenWindow(cmd == "crafting" and "craft" or cmd) end
  elseif cmd == "scanner" or cmd == "scanneronly" then
    if NS.ScannerOnlyCommand then NS.ScannerOnlyCommand(arg) end
  elseif cmd == "options" or cmd == "config" then
    if NS.OpenOptions then NS.OpenOptions() else NS.Status() end
  elseif cmd == "link" then
    if NS.LinkCommand then NS.LinkCommand(arg) end
  elseif cmd == "pace" then
    for _, line in ipairs(NS.PaceHelp and NS.PaceHelp() or {}) do print_(line) end
  elseif cmd == "list" or cmd == "lists" then
    if NS.ListCommand then NS.ListCommand(arg) end
  elseif cmd == "talents" or cmd == "talent" then
    if NS.TalentsStatus then NS.TalentsStatus() end
  elseif cmd == "alts" or cmd == "bank" then
    if NS.AltsCommand then NS.AltsCommand(cmd, arg) end
  elseif cmd == "pulse" then
    if NS.MarketPulse then
      if not NS.MarketPulse(true) then print_("nothing has moved since the last price table, or there is no earlier table to compare with yet") end
    end
  else
    print_("commands: /ahl (window) | deals | bags | bank | alts [forget <name>] | list [import|remove <name>] | craft | ledger | options | scan | upload | scanner [on|off] | status | pace | pulse | link [item] | import | watch add|remove|alert | bar [lock|unlock|reset] | set <option> on|off | market <key|detect> | auto on|off | clear")
  end
end

AHledger:RegisterEvent("ADDON_LOADED")
AHledger:RegisterEvent("PLAYER_LOGIN")
AHledger:RegisterEvent("PLAYER_LOGOUT")
AHledger:RegisterEvent("AUCTION_HOUSE_SHOW")
AHledger:RegisterEvent("AUCTION_HOUSE_CLOSED")
AHledger:RegisterEvent("REPLICATE_ITEM_LIST_UPDATE")
AHledger:RegisterEvent("AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED")
AHledger:RegisterEvent("AUCTION_HOUSE_THROTTLED_SYSTEM_READY")

AHledger:SetScript("OnEvent", function(_, event, arg1)
  if event == "ADDON_LOADED" then
    if arg1 == ADDON_NAME then
      ensureDb()
      -- A call blocked while the files were loading was noted before saved data existed.
      if NS.Forbidden and not AHledgerDB.forbidden then AHledgerDB.forbidden = NS.Forbidden end
      if NS.PersistRestore then NS.PersistRestore() end
      if NS.Init then NS.Init() end
    elseif arg1 == "Blizzard_AuctionUI" or arg1 == "Blizzard_AuctionHouseUI" then
      ensureButton()
    elseif arg1 == "Blizzard_TradeSkillUI" or arg1 == "Blizzard_CraftUI" or arg1 == "Blizzard_Professions" then
      if NS.HookCrafting then NS.HookCrafting() end
    end
  elseif event == "PLAYER_LOGIN" then
    local market = NS.Market()
    if NS.NoteSync then NS.NoteSync() end
    local prices = NS.LoginPrices and NS.LoginPrices(market, NS.LatestLocalScan and NS.LatestLocalScan())
    if prices then
      -- What the prices are, whose scan they are about to take up, and once a week what to do
      -- about old ones (0.16.2).
      print_(string.format("v%s loaded. %s /ahl for options.", NS.VERSION, prices))
    else
      print_(string.format("v%s loaded. No price table for %s yet: run AHledger sync, or paste one with /ahl import. /ahl for options.", NS.VERSION, NS.MarketLabel(market)))
    end
    if NS.ScannerOnlyLoginLine then
      local line = NS.ScannerOnlyLoginLine()
      if line then print_(line) end
    end
    local leadLine = NS.LeadLowestLine(ensureDb())
    if leadLine then print_(leadLine) end
    -- Build 71037 names no realm: when neither this character's saved records nor the player
    -- say which auction house this is, say so rather than show Normal prices as fact.
    -- The realm table sync brought down: saved scans are put right by it before anything reads
    -- them, and a /ahl realm answer it replaces is said once.
    local okTable, _, tableLine = pcall(NS.ApplyRealmTable)
    if okTable and tableLine then print_(tableLine .. ".") end
    -- Once: a Taiwanese character whose prices are pinned to a Korea market, as was right up
    -- to 0.15.1. The pin is the player's and is not changed; they are told how to move.
    local pin = NS.Setting("market")
    local dbNow = ensureDb()
    if NS.IsForeverClient() and clientInfo().region == "tw" and type(pin) == "string" and pin:find("/kr$") and not dbNow.twPinTold then
      dbNow.twPinTold = true
      print_("this character is on a Taiwanese realm, and AHledger now has Taiwan markets of their own. Your prices are pinned to a Korea market; /ahl market detect switches to this realm's market.")
    end
    local unknown = NS.MarketUnknownText()
    if unknown then print_(unknown) end
    local remembered = NS.RememberedRealmText()
    if remembered then print_(remembered) end
    if NS.DbCreated and NS.PersistState == "restored" then
      print_("your saved options and watchlist were not loaded by the game this time; AHledger restored them from its backup.")
    end
    -- Once ever: the first time sync reports a scan of this player's on the site (Bar.lua reads
    -- the numbers from the data file).
    local invite = NS.OptInNudge(ensureDb(), NS.Contribution and NS.Contribution() or nil)
    if invite then print_(invite) end
    -- The account watchlist sync wrote into the data file, and what moved since the last table.
    if NS.CrossMarketReset then NS.CrossMarketReset() end
    -- A scan of the player's newer than the table that loaded (sent by the last reload, not yet
    -- in a table sync has brought down): the prices use it, read over the next frames.
    if NS.UseOwnScan and NS.LatestLocalScan then pcall(NS.UseOwnScan, NS.LatestLocalScan()) end
    if NS.WatchSyncFromData then pcall(NS.WatchSyncFromData) end
    if NS.MarketPulse then pcall(NS.MarketPulse) end
    -- Safety net: mirror every minute in case a change slipped past the explicit saves.
    if NS.PersistSave and C_Timer and C_Timer.After then
      local function tick()
        NS.PersistSave(true)
        C_Timer.After(60, tick)
      end
      C_Timer.After(60, tick)
    end
    if NS.OnLogin then NS.OnLogin() end
  elseif event == "PLAYER_LOGOUT" then
    -- When this file was last written (logout and /reload both come through here), so sync and
    -- the site know which watchlist changes the saved file already carries (Watchlist.lua).
    ensureDb().savedAt = now()
    if NS.PersistSave then NS.PersistSave(true) end
  else
    NS.ScanEvent(event)
  end
end)
