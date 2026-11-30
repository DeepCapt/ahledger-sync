--[[
  Talents (0.16.0; option talents, needs Contribute scans on; Forever only).

  Notes the talents your own character has taken: at login, and when you spend or reset a point.
  AHledger sync sends them, and the build library on ahledger.com lists the builds players run,
  with how many run each, so nobody has to save one by hand. Only talents, class and level go; no
  character name is kept or sent, and nothing about anyone else. Turning the switch off deletes
  what the addon noted and stops the sending.

  The client is asked two ways, since which one a Forever build answers is its own business: the
  trait tables (C_ClassTalents and C_Traits), and the older tab calls (GetTalentInfo). A read is
  all or nothing: one call that fails, or one value the client keeps secret, and nothing is
  written, so a build with a talent missing is never sent as the build. The record says which
  way answered:

    AHledgerDB.talents[<GUID>] = { c = "PRIEST", l = 60, t = <when the talents last changed>,
                                   h = "traits" | "tabs", v = "<picks>", region = "us", r = "pvp" }
    h = "traits":  v is "<node>:<spell>:<rank>" joined by commas
    h = "tabs":    v is "<tab>:<tier>:<column>:<rank>" joined by commas, counted from 1

  Reads only; no talent is ever learned, reset or changed by the addon.
]]
local _, NS = ...

local MAX_CHARACTERS = 30
local MAX_PICKS = 80
local READ_DELAY_S = 3
local CLASSES = { WARRIOR = true, PALADIN = true, HUNTER = true, ROGUE = true, PRIEST = true, SHAMAN = true, MAGE = true, WARLOCK = true, DRUID = true }

-- True for a value the client keeps secret, or when the client cannot be asked.
local function secret(v)
  if not issecretvalue then return false end
  local ok, s = pcall(issecretvalue, v)
  return not ok or s and true or false
end

-- A value the client keeps secret is no value.
local function clear(v)
  if secret(v) then return nil end
  return v
end

-- A plain whole number within [lo, hi] from the client, or nil.
local function int(v, lo, hi)
  v = clear(v)
  if type(v) ~= "number" or v ~= v or v < lo or v > hi then return nil end
  return math.floor(v)
end

-- The ranks bought in a node: the first of the client's three counts that is a number. Nil when
-- a count is secret or none is a number: the read cannot be trusted then.
local function ranksBought(n)
  for _, k in ipairs({ "ranksPurchased", "currentRank", "activeRank" }) do
    local v = n[k]
    if secret(v) then return nil end
    if type(v) == "number" then return int(v, 0, 9) end
  end
  return nil
end

local function talentsOn()
  if NS.IsForeverClient and not NS.IsForeverClient() then return false end
  return NS.Setting("contribute") and NS.Setting("talents") and true or false
end

-- The talents from the trait tables: "<node>:<spell>:<rank>" for each node with a rank bought,
-- "" when every node was read and none has one. Nil when this client does not keep talents
-- there, is not ready to say, or any part of the read failed.
local function readTraits()
  if type(C_ClassTalents) ~= "table" or type(C_Traits) ~= "table" then return nil end
  if not C_ClassTalents.GetActiveConfigID or not C_Traits.GetConfigInfo or not C_Traits.GetTreeNodes or not C_Traits.GetNodeInfo then return nil end
  local ok, config = pcall(C_ClassTalents.GetActiveConfigID)
  config = ok and int(config, 1, 2147483647) or nil
  if not config then return nil end
  -- Points placed and not yet applied are not the character's talents.
  if C_Traits.ConfigHasStagedChanges then
    local okStaged, staged = pcall(C_Traits.ConfigHasStagedChanges, config)
    if not okStaged or secret(staged) or staged then return nil end
  end
  local okInfo, info = pcall(C_Traits.GetConfigInfo, config)
  if not okInfo or type(info) ~= "table" or type(info.treeIDs) ~= "table" then return nil end
  local parts, seen, read = {}, {}, 0
  for _, tree in ipairs(info.treeIDs) do
    tree = int(tree, 1, 2147483647)
    if not tree then return nil end
    local okNodes, nodes = pcall(C_Traits.GetTreeNodes, tree)
    if not okNodes or type(nodes) ~= "table" then return nil end
    for _, node in ipairs(nodes) do
      node = int(node, 1, 999999999)
      if not node then return nil end
      if not seen[node] then
        seen[node] = true
        local okNode, n = pcall(C_Traits.GetNodeInfo, config, node)
        if not okNode or type(n) ~= "table" then return nil end
        -- Ranks bought, not ranks granted: a rank the game hands out is not a choice.
        local rank = ranksBought(n)
        if not rank then return nil end
        read = read + 1
        if rank > 0 then
          local entry = type(n.activeEntry) == "table" and int(n.activeEntry.entryID, 1, 2147483647) or nil
          if not entry and type(n.entryIDs) == "table" then entry = int(n.entryIDs[1], 1, 2147483647) end
          local spell = 0
          if entry and C_Traits.GetEntryInfo and C_Traits.GetDefinitionInfo then
            local okEntry, e = pcall(C_Traits.GetEntryInfo, config, entry)
            local def = okEntry and type(e) == "table" and int(e.definitionID, 1, 2147483647) or nil
            if def then
              local okDef, d = pcall(C_Traits.GetDefinitionInfo, def)
              if okDef and type(d) == "table" then spell = int(d.spellID, 1, 999999999) or 0 end
            end
          end
          parts[#parts + 1] = { node, spell, rank }
        end
      end
    end
  end
  if read == 0 or #parts > MAX_PICKS then return nil end
  table.sort(parts, function(a, b) return a[1] < b[1] end)
  local out = {}
  for i, p in ipairs(parts) do out[i] = p[1] .. ":" .. p[2] .. ":" .. p[3] end
  return table.concat(out, ",")
end

-- The talents from the tab calls: "<tab>:<tier>:<column>:<rank>" for each talent with a point,
-- "" when every talent was read and none has one. Nil when this client does not answer them or
-- any part of the read failed.
local function readTabs()
  if not GetNumTalentTabs or not GetNumTalents or not GetTalentInfo then return nil end
  local okTabs, tabs = pcall(GetNumTalentTabs)
  tabs = okTabs and int(tabs, 1, 9) or nil
  if not tabs then return nil end
  local out, read = {}, 0
  for tab = 1, tabs do
    local okN, count = pcall(GetNumTalents, tab)
    count = okN and int(count, 0, 60) or nil
    if not count then return nil end
    for i = 1, count do
      local ok, _, _, tier, column, rank = pcall(GetTalentInfo, tab, i)
      if not ok then return nil end
      tier, column, rank = int(tier, 1, 20), int(column, 1, 20), int(rank, 0, 9)
      if not tier or not column or not rank then return nil end
      read = read + 1
      if rank > 0 then out[#out + 1] = string.format("%d:%d:%d:%d", tab, tier, column, rank) end
    end
  end
  if read == 0 or #out > MAX_PICKS then return nil end
  table.sort(out)
  return table.concat(out, ",")
end

-- What the client says this character's talents are: the kind of answer and the picks ("" for
-- a whole read with no point spent), or nil when it says nothing that can be trusted.
function NS.TalentsRead()
  local traits = readTraits()
  if traits and traits ~= "" then return "traits", traits end
  local tabs = readTabs()
  if tabs and tabs ~= "" then return "tabs", tabs end
  if traits == "" then return "traits", "" end
  if tabs == "" then return "tabs", "" end
  return nil
end

local function store()
  local db = NS.Db()
  if type(db.talents) ~= "table" then db.talents = {} end
  return db.talents
end

local function playerGuid()
  local guid = UnitGUID and clear(UnitGUID("player")) or nil
  if type(guid) == "string" and guid:match("^Player%-%d+%-%x+$") and #guid <= 40 then return guid end
  return nil
end

-- Notes this character's talents when they differ from what is held. Returns the record when it
-- was written or changed, nil otherwise. Pure apart from the saved table and the client calls;
-- the harness drives it.
function NS.TalentsNote(now)
  if not talentsOn() then return nil end
  local guid = playerGuid()
  if not guid then return nil end
  local token
  if UnitClass then
    local _, t = UnitClass("player")
    token = clear(t)
  end
  if type(token) ~= "string" or not CLASSES[token] then return nil end
  local how, picks = NS.TalentsRead()
  if not how then return nil end
  local db = NS.Db()
  local e = type(db.talents) == "table" and db.talents[guid] or nil
  if type(e) ~= "table" then e = nil end
  -- Once the trait tables have answered for a character, the tab calls are not taken for it:
  -- a client that answers both must not flip the record between the two.
  if e and e.h == "traits" and how == "tabs" then return nil end
  if picks == "" then
    -- No point spent. Worth noting only as a reset of a build on record, and then only when
    -- the client agrees there are points to spend (where it can say).
    if not e or e.v == "" then return nil end
    if UnitCharacterPoints then
      local ok, unspent = pcall(UnitCharacterPoints, "player")
      unspent = ok and int(unspent, 0, 100) or nil
      if not unspent or unspent == 0 then return nil end
    end
  end
  local level = UnitLevel and int(UnitLevel("player"), 1, 80) or nil
  local info = NS.ClientInfo and NS.ClientInfo() or {}
  local region = type(info.region) == "string" and info.region or nil
  local ruleset = NS.ClientRuleset and (NS.ClientRuleset()) or nil
  if e and e.v == picks and e.c == token and e.l == level then
    -- Nothing moved; the way it was read and the realm's kind are filled in quietly.
    e.h = how
    if region and e.region ~= region then e.region = region end
    if ruleset and e.r ~= ruleset then e.r = ruleset end
    return nil
  end
  now = now or NS.Now()
  if not e then
    local t = store()
    local n, oldest, oldestAt = 0, nil, math.huge
    for k, v in pairs(t) do
      n = n + 1
      local at = type(v) == "table" and tonumber(v.t) or 0
      if at < oldestAt then oldest, oldestAt = k, at end
    end
    if n >= MAX_CHARACTERS and oldest then t[oldest] = nil end
    e = {}
    t[guid] = e
  end
  e.c, e.l, e.t, e.h, e.v = token, level, now, how, picks
  e.region = region or e.region
  e.r = ruleset or e.r
  return e
end

-- "/ahl talents": what was read on this character, so a player can see what is sent.
function NS.TalentsStatus()
  if NS.IsForeverClient and not NS.IsForeverClient() then
    NS.Print("talents are read on WoW Forever only.")
    return
  end
  if not talentsOn() then
    NS.Print("talents are not noted: " .. (NS.Setting("contribute") and "the Contribute your talents switch is off (/ahl options)." or "Contribute scans is off (/ahl options)."))
    return
  end
  pcall(NS.TalentsNote)
  local guid = playerGuid()
  local t = NS.Db().talents
  local e = guid and type(t) == "table" and t[guid] or nil
  if type(e) ~= "table" then
    NS.Print("talents: nothing read on this character yet. Characters below level 10 have none; otherwise the game did not answer, and nothing is sent.")
    return
  end
  local count, points = 0, 0
  for part in tostring(e.v):gmatch("[^,]+") do
    count = count + 1
    points = points + (tonumber(part:match(":(%d+)$")) or 0)
  end
  NS.Print(string.format("talents: %d point%s in %d talent%s noted for this character (read from the game's %s). AHledger sync sends them for the build library on ahledger.com; no character name goes with them.", points, points == 1 and "" or "s", count, count == 1 and "" or "s", e.h == "traits" and "trait tables" or "talent tabs"))
end

-- The switch going off deletes what was noted, so nothing older is sent later.
function NS.TalentsSettingChanged(key)
  if (key == "talents" or key == "contribute") and not talentsOn() then
    NS.Db().talents = nil
  end
end

local pending = false
local function readSoon()
  if pending then return end
  local function run()
    pending = false
    local ok, err = pcall(NS.TalentsNote)
    if not ok and NS.NoteError then NS.NoteError("talents", err) end
  end
  if C_Timer and C_Timer.After then
    pending = true
    C_Timer.After(READ_DELAY_S, run)
  else
    run()
  end
end

local frame = CreateFrame("Frame", "AHledgerTalentsFrame")
for _, e in ipairs({ "PLAYER_ENTERING_WORLD", "TRAIT_CONFIG_LIST_UPDATED", "TRAIT_CONFIG_UPDATED", "TRAIT_TREE_CHANGED", "CHARACTER_POINTS_CHANGED", "PLAYER_TALENT_UPDATE", "ACTIVE_TALENT_GROUP_CHANGED", "PLAYER_LEVEL_UP" }) do
  pcall(frame.RegisterEvent, frame, e)
end
frame:SetScript("OnEvent", function()
  if not talentsOn() then return end
  readSoon()
end)
