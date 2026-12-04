--[[
  Price tables. A table is one market's prices as a compact string, either written into
  AHledger_Data.lua by the sync app or pasted in game as an import string. Both use the same
  text format the API serves at /v1/pricetable/<market>:

    AHL1|<market>|<updated unix seconds>|<rows>
    <item id>:<median>:<min buyout>:<quantity>:<median 7d>:<median 30d>:<low 30d>:<high 30d>:<sold a day x10>

  Prices are copper; an empty field is unknown. The ninth field (from 0.9.0) is the estimated
  units sold a day times ten, which the sell pace reads; a table without it has no pace, and from
  0.14.5 the tooltip says so (NS.MarketPaced). The string is parsed into a lookup on first use
  and cached, so loading costs nothing until a tooltip asks for a price.
]]
local ADDON_NAME, NS = ...

local FORMAT = "AHL1"
local cache = {} -- market -> { updated = n, count = n, items = { [id] = row } }

-- Returns the rows read and how many carry a sales estimate.
local function parseRows(text, into)
  local n, paced = 0, 0
  for line in text:gmatch("[^\n;]+") do
    local id, median, min, qty, m7, m30, lo, hi, sold = line:match("^(%d+):(%d*):(%d*):(%d*):(%d*):(%d*):(%d*):(%d*):?(%d*)")
    if id then
      id = tonumber(id)
      sold = tonumber(sold)
      -- Over ten million a day is not a market, and a pasted figure can overflow to infinity.
      if sold and not (sold >= 0 and sold <= 100000000) then sold = nil end
      into[id] = {
        median = tonumber(median),
        min = tonumber(min),
        qty = tonumber(qty) or 0,
        m7 = tonumber(m7),
        m30 = tonumber(m30),
        lo = tonumber(lo),
        hi = tonumber(hi),
        -- Estimated units sold a day; nil when the table has no estimate for it.
        perDay = sold and sold / 10 or nil,
      }
      n = n + 1
      if sold then paced = paced + 1 end
    end
  end
  return n, paced
end

-- Parses a full table (header and rows). Returns market, updated, items, count or nil, error.
function NS.ParseTable(text)
  if type(text) ~= "string" then return nil, "empty" end
  text = text:gsub("^%s+", "")
  -- The header ends at a line break or, like the rows, at a semicolon.
  local header, rest = text:match("^([^\n;]+)[\n;]?(.*)$")
  if not header then return nil, "empty" end
  -- The client escapes every pipe typed or pasted into an edit box as "||" (a lone pipe starts
  -- a colour or link code), so a table pasted with /ahl import arrives with a doubled header.
  -- Rows hold digits and colons only, so only the header needs putting back.
  header = header:gsub("||", "|")
  local fmt, market, updated, declared = header:match("^(%w+)|([%w/%-]+)|(%d+)|(%d+)")
  if fmt ~= FORMAT then return nil, "not an AHledger price table" end
  local items = {}
  local n = parseRows(rest or "", items)
  if n == 0 then return nil, "no rows" end
  return market, tonumber(updated), items, n
end

-- Newest available source for a market: the sync app's data file, an in-game import, or the
-- seed that ships with the release. The seed only stands in when it is strictly newer than the
-- others, which in practice means when there are no others.
local function sourceFor(market)
  local fromFile = AHledgerData and AHledgerData[market]
  local db = NS.Db()
  local fromImport = db.tables and db.tables[market]
  local fromSeed = AHledgerSeed and AHledgerSeed[market]
  local best = nil
  if fromFile and fromFile.text then best = fromFile end
  if fromImport and fromImport.text and (not best or (fromImport.updated or 0) > (best.updated or 0)) then
    best = fromImport
  end
  if fromSeed and fromSeed.text and (not best or (fromSeed.updated or 0) > (best.updated or 0)) then
    best = fromSeed
  end
  return best
end

function NS.TableFor(market)
  local c = cache[market]
  local src = sourceFor(market)
  if not src then return nil end
  if c and c.updated == src.updated then return c end
  local items = {}
  local n, paced = parseRows(src.text, items)
  -- A pasted table, for /ahl pace: like the snapshot, it cannot gain speeds by itself.
  local db = NS.Db()
  local imported = db.tables ~= nil and db.tables[market] == src
  c = { updated = src.updated or 0, count = n, paced = paced, items = items, market = market, seed = src.seed and true or false, imported = imported }
  cache[market] = c
  return c
end

-- ---------------------------------------------------------------------------------------------
-- The player's own scan, folded into the prices (0.13.1). A table's prices are as old as the
-- newest scan anybody uploaded, and the game reads a new table only at login or /reload, so a
-- player who had just scanned kept seeing "2 h old" until two reloads later (one to send the
-- scan, one to load the table built from it). The scan is already here, so the lowest buyout,
-- the median and the number listed come from it as soon as it is read; the 7 and 30 day
-- figures and the sell pace stay the table's. Only the market the scan was taken on, only
-- while the scan is newer than the table: once a table built after it is loaded, the table
-- (which then holds the scan) is used again.
-- ---------------------------------------------------------------------------------------------

-- The same rules the site applies to an upload (packages/shared/src/addon.ts and the upload
-- validator), so the numbers match the table that will be built from this scan.
local MAX_COPPER = 10000000000000 -- a listing above this is garbage and is dropped whole
local MAX_QUANTITY = 10000
local UNIT_CEILING = 250000 * 10000 -- no unit kept above 250,000 gold
local NO_HISTORY_CEILING = 50000 * 10000 -- nor above 50,000 gold without a 30 day median
local OUTLIER_MULTIPLE = 20 -- nor beyond 20x either side of the 30 day median
local ENTRIES_PER_STEP = 4000
local ITEMS_PER_STEP = 500

local overlay = nil -- { market, ts, items = { [id] = { median, min, qty } }, merged = {} }
local building = nil -- the scan being read, between frames

-- Lowest buyout, quantity-weighted median and units listed for one item, from { [unit] = qty }.
local function summarize(units)
  local prices, total = {}, 0
  for unit, qty in pairs(units) do
    prices[#prices + 1] = unit
    total = total + qty
  end
  if total <= 0 then return nil end
  table.sort(prices)
  local target, cumulative, median = math.max(1, math.ceil(total * 0.5)), 0, prices[#prices]
  for _, unit in ipairs(prices) do
    cumulative = cumulative + units[unit]
    if cumulative >= target then median = unit break end
  end
  return { median = median, min = prices[1], qty = total }
end

-- One listing into the per-item buckets, or nothing when the site would drop it.
local function addListing(byItem, history, id, stack, buyout, bid)
  id, stack, buyout, bid = tonumber(id), tonumber(stack), tonumber(buyout), tonumber(bid)
  if not id or id <= 0 or not stack or stack <= 0 or stack > MAX_QUANTITY then return end
  if not buyout or buyout <= 0 or buyout > MAX_COPPER or (bid or 0) > MAX_COPPER then return end
  local unit = math.max(1, math.floor(buyout / stack + 0.5))
  if unit > UNIT_CEILING then return end
  local row = history and history[id]
  local m30 = row and row.m30
  if m30 and m30 > 0 then
    if unit > m30 * OUTLIER_MULTIPLE or unit < m30 / OUTLIER_MULTIPLE then return end
  elseif unit > NO_HISTORY_CEILING then
    return
  end
  local units = byItem[id]
  if not units then units = {} byItem[id] = units end
  units[unit] = (units[unit] or 0) + stack
end

local LISTING = "(%d+):(%d+):(%d+):(%d+):%d+"

-- Every item's lowest buyout, median and units listed from a scan's data string, in one go.
-- `history` is the market's table items (for the 30 day medians the outlier rule needs), or
-- nil. Pure, for the harness; the game reads a scan a few thousand listings a frame instead.
function NS.SummarizeScan(data, history)
  local byItem, items = {}, {}
  if type(data) ~= "string" then return items end
  for id, stack, buyout, bid in data:gmatch(LISTING) do addListing(byItem, history, id, stack, buyout, bid) end
  for id, units in pairs(byItem) do items[id] = summarize(units) end
  return items
end

-- The market the client itself is on, whatever the options pin. A scan always belongs to it.
local function scanMarket()
  return NS.ClientMarket and NS.ClientMarket() or NS.Market()
end

local function overlayActive(market)
  if not overlay or overlay.market ~= market then return false end
  local t = NS.TableFor(market)
  -- A table stamped at or after the scan was built from it (or from something newer).
  return not t or t.seed or (t.updated or 0) < overlay.ts
end

local function overlayDone(scan, market, items)
  building = nil
  overlay = { market = market, ts = scan.ts, items = items, merged = {}, count = scan.count }
  if NS.CrossMarketReset then NS.CrossMarketReset() end
  if NS.OnPricesChanged then pcall(NS.OnPricesChanged) end
end

-- Reads a scan into the prices: right after the scanner saves one, and at login for a scan
-- newer than the table that loaded. Spread over frames so a full house does not stall the game;
-- `sync` reads it at once (the harness, or a client without C_Timer). Returns true when started.
function NS.UseOwnScan(scan, sync)
  if type(scan) ~= "table" or type(scan.data) ~= "string" or not scan.ts or scan.full == false then return false end
  local market = scanMarket()
  local t = NS.TableFor(market)
  if t and not t.seed and (t.updated or 0) >= scan.ts then return false end -- the table already has it
  if overlay and overlay.market == market and overlay.ts >= scan.ts then return false end
  local history = t and t.items or nil
  if sync or not (C_Timer and C_Timer.After) then
    overlayDone(scan, market, NS.SummarizeScan(scan.data, history))
    return true
  end
  -- Sliced by time (NS.NewSlicer, 0.13.3): the fixed counts are only for a client without a clock.
  local job = { scan = scan, market = market, history = history, byItem = {}, next = scan.data:gmatch(LISTING), slicer = NS.NewSlicer() }
  building = job
  local function step()
    if building ~= job then return end -- a newer scan took over
    local ok, err = pcall(function()
      local slicer = job.slicer
      if job.next then
        slicer:Begin(ENTRIES_PER_STEP)
        while slicer:More() do
          local id, stack, buyout, bid = job.next()
          if not id then
            job.next = nil
            job.ids, job.items, job.i = {}, {}, 0
            for k in pairs(job.byItem) do job.ids[#job.ids + 1] = k end
            break
          end
          addListing(job.byItem, job.history, id, stack, buyout, bid)
        end
        slicer:End()
      else
        -- A row here sorts one item's prices, heavier than a listing: read the clock every item.
        slicer:Begin(ITEMS_PER_STEP, 1)
        local i, total = job.i, #job.ids
        while i < total and slicer:More() do
          i = i + 1
          local id = job.ids[i]
          job.items[id] = summarize(job.byItem[id])
          job.byItem[id] = nil
        end
        job.i = i
        slicer:End()
        if i >= total then overlayDone(job.scan, job.market, job.items) return end
      end
      C_Timer.After(0, step)
    end)
    if not ok then
      building = nil
      if NS.NoteError then NS.NoteError("own scan prices", err) end
    end
  end
  step()
  return true
end

-- Forgets the scan overlay; the harness and /ahl clear use it.
function NS.ForgetOwnScan()
  overlay, building = nil, nil
end

-- When the market's prices were seen and whether they come from the player's own scan:
-- ts (unix seconds) and true for the scan, the table's stamp and false, or nil.
function NS.PricesSeen(market)
  market = market or NS.Market()
  if overlayActive(market) then return overlay.ts, true end
  local t = NS.TableFor(market)
  if not t or not t.updated or t.updated == 0 then return nil, false end
  return t.updated, false
end

-- True while the market's lowest prices and listed counts come from the player's own scan.
function NS.OwnScanInUse(market)
  return overlayActive(market or NS.Market())
end

-- The row a tooltip reads: the table's, with the scan's lowest, median and listed laid over it.
-- An item the table prices but the scan did not see is listed by nobody now: no lowest, none
-- listed, the table's median kept as the last one known.
local function mergedRow(id, base)
  local hit = overlay.merged[id]
  if hit ~= nil then return hit or nil end
  local s = overlay.items[id]
  local row = false
  if s or base then
    row = {}
    if base then for k, v in pairs(base) do row[k] = v end end
    if s then
      row.median, row.min, row.qty = s.median, s.min, s.qty
    else
      row.min, row.qty = nil, 0
    end
    row.ownScan = true
  end
  overlay.merged[id] = row
  return row or nil
end

-- The table's own row, without the player's scan: for comparing that scan against the table.
function NS.TablePrice(itemID, market)
  local t = NS.TableFor(market or NS.Market())
  return t and t.items[itemID] or nil, t
end

function NS.Price(itemID, market)
  market = market or NS.Market()
  local t = NS.TableFor(market)
  if overlayActive(market) then return mergedRow(itemID, t and t.items[itemID] or nil), t end
  if not t then return nil, t end
  return t.items[itemID], t
end

-- Every market with a table loaded, for the options dropdown.
function NS.KnownMarkets()
  local seen, list = {}, {}
  local db = NS.Db()
  for k, v in pairs(AHledgerData or {}) do
    if type(v) == "table" and v.text then seen[k] = true end
  end
  for k, v in pairs(AHledgerSeed or {}) do
    if type(v) == "table" and v.text then seen[k] = true end
  end
  for k, v in pairs(db.tables or {}) do
    if type(v) == "table" and v.text then seen[k] = true end
  end
  for k in pairs(seen) do list[#list + 1] = k end
  table.sort(list)
  return list
end

-- Stores a pasted import string. Returns market, count or nil, error.
function NS.ImportTable(text)
  local market, updated, _, n = NS.ParseTable(text)
  if not market then return nil, updated end
  local db = NS.Db()
  db.tables = db.tables or {}
  local _, body = text:gsub("^%s+", ""):match("^([^\n;]+)[\n;]?(.*)$")
  db.tables[market] = { updated = updated or NS.Now(), count = n, text = body }
  cache[market] = nil
  if NS.CrossMarketReset then NS.CrossMarketReset() end
  return market, n
end

-- A paste caught one character at a time (0.16.1). A market's table is some 300,000 characters
-- on 7,000 lines, and an edit box that has to lay all of that out hangs or closes the game. So the
-- import box keeps only a little text, and its OnChar handler hands every character of the paste
-- here instead: the client sends them all in the frame the paste lands in, whether or not the box
-- had room for them. `now` is GetTime(), which holds still within a frame, so a new value means a
-- new paste (or a key typed by hand, a burst of one).
function NS.NewPaste()
  local buf, n, stamp = {}, 0, nil
  local paste = {}
  -- Takes one character; true when it is the first of a new burst.
  function paste.Char(c, now)
    local fresh = stamp ~= now
    if fresh then buf, n, stamp = {}, 0, now end
    n = n + 1
    buf[n] = c
    return fresh
  end
  -- The burst as one string with the number of characters caught, and forgets it. Line ends
  -- come out as a line feed whichever way the client sent them: CR LF, or a CR by itself.
  function paste.Take()
    local text, count = table.concat(buf), n
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    buf, n, stamp = {}, 0, nil
    return text, count
  end
  return paste
end

-- What the import window says about a paste it caught, and whether it is a table to import.
-- A table that arrived short is still offered, with the count, so the player can paste again.
function NS.PasteNote(text)
  local kb = math.max(1, math.floor(#text / 1024 + 0.5))
  local market, why, _, n = NS.ParseTable(text)
  local head = text:sub(1, 200):gsub("||", "|")
  local declared = tonumber(head:match("^%s*%w+|[%w/%-]+|%d+|(%d+)"))
  if not market then
    if #text > 2000 and head:find("^%s*" .. FORMAT .. "|") and not text:find("[\n;]") then
      return string.format("%d KB arrived without its line breaks and cannot be read. Use AHledger sync, and tell us at ahledger.com/contact.", kb), false
    end
    return string.format("%d KB received, but %s.", kb, why == "no rows" and "it holds no prices" or "it is not an AHledger price table"), false
  end
  local label = NS.MarketLabel and NS.MarketLabel(market) or market
  if declared and n < declared then
    return string.format("Only %d of %d prices for %s arrived. Press Import to use them, or paste again.", n, declared, label), true
  end
  return string.format("%d KB received: %d %s for %s. Press Import.", kb, n, n == 1 and "price" or "prices", label), true
end

-- Why an import was refused, in words for the window: ParseTable answers in two or three.
function NS.ImportWhy(reason)
  if reason == nil or reason == "empty" then return "there is nothing to import. Paste a price table first." end
  if reason == "no rows" then return "the table holds no prices." end
  if reason == "not an AHledger price table" then return "that is not an AHledger price table." end
  return tostring(reason)
end

-- True while the market is priced from the seed that ships with the addon.
function NS.TableIsSeed(market)
  local t = NS.TableFor(market or NS.Market())
  return t ~= nil and t.seed == true
end

-- "Oct 1" for the table in use, for the starting prices labels.
function NS.TableDate(market)
  local t = NS.TableFor(market or NS.Market())
  if not t or not t.updated or t.updated == 0 then return nil end
  return date and date("%b %d", t.updated):gsub(" 0", " ") or tostring(t.updated)
end

-- ---------------------------------------------------------------------------------------------
-- Starting prices (0.16.2). The tables that ship with a release were called "the Nov 28
-- snapshot", which a player read as the normal date of the data and waited on for days while
-- AHledger sync wrote somewhere the game did not read. They are named for what they are, with
-- their age once that is a day or more, and a notice says what to do. The addon cannot tell a
-- player without sync from one whose sync writes to another folder, so the notice speaks to
-- both; it can tell when the file sync writes held data at this login, and how new that was.
-- ---------------------------------------------------------------------------------------------

NS.SEED_OLD = 86400 -- seconds; from here prices say they are old
local AGE_RED = 3 * 86400
local NOTICE_REST = 7 * 86400 -- the full login notice, and a closed window notice, come back after this

local function days(age)
  local d = math.floor(age / 86400)
  return d == 1 and "1 day" or string.format("%d days", d)
end
NS.DaysText = days

-- For a sentence: "starting prices from Nov 28", and " (5 days old)" from a day on. Pure.
-- `dateText` may be nil.
function NS.StartingText(dateText, age, capital)
  local s = (capital and "Starting prices" or "starting prices") .. (dateText and (" from " .. dateText) or "")
  if age and age >= NS.SEED_OLD then s = s .. " (" .. days(age) .. " old)" end
  return s
end

-- For a label, where room is short: "starting prices from Nov 28" under a day, then the age
-- in place of the date: "starting prices, 5 days old". Pure.
function NS.StartingShort(dateText, age, capital)
  local s = capital and "Starting prices" or "starting prices"
  if age and age >= NS.SEED_OLD then return s .. ", " .. days(age) .. " old" end
  return s .. (dateText and (" from " .. dateText) or "")
end

-- Seconds since the newest scan in the starting prices, or nil when the market is not on them
-- (or they carry no date).
function NS.SeedAge(market)
  local t = NS.TableFor(market or NS.Market())
  if not t or not t.seed or not t.updated or t.updated == 0 then return nil end
  return math.max(0, NS.Now() - t.updated)
end

-- The starting prices of a market as a label: the tooltip, the window header, the broker.
function NS.SeedLabel(market, capital)
  return NS.StartingShort(NS.TableDate(market), NS.SeedAge(market), capital)
end

-- The same inside a sentence, with both the date and the age.
function NS.SeedPhrase(market)
  return NS.StartingText(NS.TableDate(market), NS.SeedAge(market))
end

-- The colour for the age of prices on a tooltip, where most are fine and need no colour: grey
-- under a day, amber under three, red from there. Pure.
function NS.PriceAgeColour(seconds)
  if not seconds or seconds < NS.SEED_OLD then return "|cff9d9d9d" end
  return seconds < AGE_RED and "|cffffd23f" or "|cffff4d4d"
end

-- The colour where old prices are named as a warning: amber, red from three days. Pure.
function NS.SeedColour(seconds)
  return seconds and seconds >= AGE_RED and "|cffff4d4d" or "|cffffd23f"
end

-- True while the file AHledger sync writes held anything at this login. Everything in
-- AHledgerData comes from sync; the file that ships with the addon is empty.
function NS.SyncFile()
  return type(AHledgerData) == "table" and next(AHledgerData) ~= nil
end

-- The game reads sync's file at login and on /reload only, so what the file says about sync
-- is true of that moment. Kept so a session left open for a day does not read as sync stopping.
local fileReadAt = nil

-- An addon update replaces sync's file with the empty one, so a sighting is kept in the saved
-- settings. Called at login.
function NS.NoteSync()
  fileReadAt = NS.Now()
  if NS.SyncFile() then NS.Db().syncSeen = fileReadAt end
end

-- "now" while sync's file held something at this login, "before" when it has only been seen
-- at an earlier one, nil when never. The sighting is kept from 0.16.2 on; the leaderboard
-- invitation (optInNudge) is older proof, set only from numbers sync wrote.
function NS.SyncSeen()
  if NS.SyncFile() then return "now" end
  local db = NS.Db()
  return (db.syncSeen or db.optInNudge) and "before" or nil
end

-- True when sync's file is empty now but held data within the last two weeks: an addon update
-- emptied it, and sync is very likely still in use. Older than that says little.
local SYNC_RECENT = 14 * 86400
function NS.SyncRecent()
  if NS.SyncFile() then return false end
  local at = tonumber(NS.Db().syncSeen)
  return at ~= nil and (NS.Now() - at) < SYNC_RECENT
end

-- When sync last brought anything, as near as the file tells: the newest of the scan times in
-- its price tables and of the server times it stamps on what else it writes. The stamps keep a
-- day when the site took in no scans from reading as a sync that stopped. Second return: true
-- when the file holds a price table at all.
local STAMPED = { "contribution", "watch", "lists", "servers" }
function NS.SyncNewest()
  if type(AHledgerData) ~= "table" then return nil, false end
  local newest, tables = nil, false
  local function take(v)
    v = tonumber(v)
    if v and v > 0 and (not newest or v > newest) then newest = v end
  end
  for k, v in pairs(AHledgerData) do
    if type(k) == "string" and k:find("/", 1, true) and type(v) == "table" and v.text then
      tables = true
      take(v.updated)
    end
  end
  for _, k in ipairs(STAMPED) do
    local v = AHledgerData[k]
    if type(v) == "table" then take(v.at) end
  end
  return newest, tables
end

-- Seconds since sync last brought prices, when the file was already a day or more behind as
-- the game read it: sync is not running, or writes somewhere else now. nil while it is
-- working, when the file holds no price table, and on a client that is not Forever.
function NS.SyncStaleAge()
  if NS.IsForeverClient and not NS.IsForeverClient() then return nil end
  local newest, tables = NS.SyncNewest()
  if not newest or not tables then return nil end
  local now = NS.Now()
  if (fileReadAt or now) - newest < NS.SEED_OLD then return nil end
  return math.max(0, now - newest)
end

-- The way out when sync says it wrote and the game shows nothing new: the complaint this
-- release answers. Sync shows the file it writes under its Price tables heading.
local WRONG_FOLDER = 'If the prices still do not change, sync is probably writing to another game folder: it shows the file under Price tables. Press "Detect" (or "Browse" to the AHledger.lua of the game you play), then "Save and start", then type /reload.'

-- What the starting prices are and how to get past them. `own` when the player's own scan is
-- in use over them, so the sentence does not deny it. `full` for the whole advice whatever
-- their age, which /ahl status prints.
function NS.SeedNote(market, own, full)
  market = market or NS.Market()
  local age = NS.SeedAge(market)
  local lead = string.format(own and "Apart from your own scan, prices for %s are the %s" or "Prices for %s are the %s",
    NS.MarketLabel(market), NS.SeedPhrase(market))
  -- These are Forever's markets; another client gets no advice about a sync set up for its own game.
  if NS.IsForeverClient and not NS.IsForeverClient() then return lead .. " that ship with the addon." end
  if NS.SyncFile() then
    return lead .. '. AHledger sync has written to this game folder, but it brought no newer prices for this auction house. In sync, check that Game is set to "World of Warcraft: Forever", press "Update price tables now" and look for an error, then type /reload.'
  end
  if NS.SyncRecent() then
    return lead .. '. An addon update emptied the prices AHledger sync wrote. Open sync, press "Update price tables now", then type /reload. ' .. WRONG_FOLDER
  end
  if full or (age and age >= NS.SEED_OLD) then
    -- A scan prices only the house the player is at, so a pinned market is not offered one.
    local scan = ""
    if market == NS.ClientMarket() then scan = own and ", or scan the auction house again" or ", or scan the auction house yourself" end
    return lead .. " that ship with the addon. No AHledger sync yet? Get it at ahledger.com/download" .. scan
      .. '. Running sync? Press "Update price tables now" in sync, then type /reload. ' .. WRONG_FOLDER
  end
  return lead .. ' that ship with the addon. For live prices, install AHledger sync: ahledger.com/download. Already running sync? Press "Update price tables now" in sync, then type /reload. Still on starting prices after that? Type /ahl status.'
end

-- What to say when sync's prices have stopped arriving, or nil while they arrive.
function NS.StaleNote()
  local age = NS.SyncStaleAge()
  if not age then return nil end
  return string.format('AHledger sync has brought no new prices to this game folder for %s. Sync only brings prices while it is open. Open sync, press "Update price tables now", then type /reload. ', days(age)) .. WRONG_FOLDER
end

-- The notice for a market whose prices need the player to do something, with its colour and a
-- key that changes when the notice does, or nil. `ownAge` is the age of the player's own scan
-- when it is (or is about to be) in use.
--   Never on another client than Forever, whose markets these are.
--   Never while a scan of the player's own under a day old is in use: those are live prices.
--   Starting prices: once they are a day old, or at any age when sync should have replaced
--   them (its file held data at this login, or did within the last two weeks).
--   A table sync wrote: when nothing sync wrote was under a day old at login.
function NS.PriceNoticeFor(market, ownAge)
  market = market or NS.Market()
  if NS.IsForeverClient and not NS.IsForeverClient() then return nil end
  local t = NS.TableFor(market)
  if not t then return nil end
  if ownAge and ownAge < NS.SEED_OLD then return nil end
  if t.seed then
    local age = NS.SeedAge(market)
    if not NS.SyncFile() and not NS.SyncRecent() and not (age and age >= NS.SEED_OLD) then return nil end
    return NS.SeedNote(market, ownAge ~= nil), NS.SeedColour(age), "seed:" .. tostring(t.updated or 0)
  end
  if t.imported then return nil end
  local stale = NS.SyncStaleAge()
  if not stale then return nil end
  -- Keyed by what sync last brought, so a second stop is a new notice.
  return NS.StaleNote(), NS.SeedColour(stale), "stale:" .. tostring((NS.SyncNewest()))
end

-- The notice above the AHledger window, on the hover texts and in /ahl status.
function NS.PriceNotice(market)
  market = market or NS.Market()
  local ownAge = NS.OwnScanInUse and NS.OwnScanInUse(market) and NS.TableAge(market) or nil
  return NS.PriceNoticeFor(market, ownAge)
end

-- The window notice's close button puts it away for a week, or until the notice changes (a new
-- release's starting prices, or sync stopping again). The header and /ahl status still say it.
function NS.NoticeClosed(key)
  local c = NS.Db().noticeClosed
  return type(c) == "table" and c.key == key and (NS.Now() - (tonumber(c.at) or 0)) < NOTICE_REST
end

function NS.CloseNotice(key)
  NS.Db().noticeClosed = { key = key, at = NS.Now() }
end

-- True the first time `key` is said at login and once a week after; it is noted as said, in
-- `slot` of the saved settings. The notice and the hint keep a slot each, so a player who gets
-- one on some logins and the other on others still hears each once a week.
local function sayNow(key, slot)
  local db = NS.Db()
  local said = db[slot]
  local now = NS.Now()
  if type(said) == "table" and said.key == key and (now - (tonumber(said.at) or 0)) < NOTICE_REST then return false end
  db[slot] = { key = key, at = now }
  return true
end

-- The login line about the prices, or nil without a table. `mine` is the player's newest scan
-- of the house they are at, which the prices take up a moment after login. A notice is printed
-- in full when it is new and once a week after; other logins get the short line and where the
-- rest is.
function NS.LoginPrices(market, mine)
  market = market or NS.Market()
  local t = NS.TableFor(market)
  if not t then return nil end
  local now = NS.Now()
  local own = mine and mine.ts and market == NS.ClientMarket() and (t.seed or (t.updated or 0) < mine.ts)
  local ownAge = own and math.max(0, now - mine.ts) or nil
  local short
  if own then
    short = "your scan " .. NS.UI.AgoText(ownAge)
    if t.seed then short = short .. " (7 and 30 day figures: " .. NS.SeedLabel(market) .. ")" end
  elseif t.seed then
    short = NS.SeedLabel(market)
  else
    short = NS.PricesAgeText(market) or "no date"
  end
  local line = string.format("Prices for %s: %s.", NS.MarketLabel(market), short)
  if NS.IsForeverClient and not NS.IsForeverClient() then return line end
  local notice, _, key = NS.PriceNoticeFor(market, ownAge)
  -- New starting prices with nothing to fix yet: the one line that says what they are.
  if t.seed and not own and not notice then return NS.SeedNote(market) end
  if notice then
    if sayNow(key, "noticeSaid") then return notice end
    return line .. " /ahl status says what to do."
  end
  -- A scan of their own over starting prices: nothing is wrong, but a sync user should look.
  if own and t.seed and sayNow("hint:" .. tostring(t.updated or 0), "hintSaid") then
    return line .. " Running AHledger sync? /ahl status says whether it reaches this game folder."
  end
  return line
end

-- Where the prices in use come from, for /ahl status and for support: the table, what is
-- known of AHledger sync in this game folder, and what to do. On starting prices the advice
-- is always there, in full, whatever the notice rules hide elsewhere.
function NS.PriceSourceLines(market)
  market = market or NS.Market()
  local t = NS.TableFor(market)
  local out = {}
  local function items(n) return string.format("%s item%s", NS.UI.Comma(n), n == 1 and "" or "s") end
  if not t then
    out[1] = "prices in use: none for this market yet. Run AHledger sync, or paste a table with /ahl import"
  elseif t.seed then
    out[1] = string.format("prices in use: %s, shipped with the addon, %s", NS.SeedPhrase(market), items(t.count or 0))
  else
    out[1] = string.format("prices in use: a table %s, %s, newest scan in it %s",
      t.imported and "pasted with /ahl import" or "AHledger sync wrote", items(t.count or 0),
      NS.UI.AgoText(math.max(0, NS.Now() - (t.updated or NS.Now()))))
  end
  local db = NS.Db()
  if NS.SyncFile() then
    local newest, tables = NS.SyncNewest()
    local stale = NS.SyncStaleAge()
    out[2] = "sync: its file in this game folder held data at this login"
      .. (not tables and ", but no price tables" or newest and (", the newest of it from " .. NS.UI.AgoText(math.max(0, NS.Now() - newest))) or "")
      .. (stale and string.format(" (no new prices for %s)", days(stale)) or "")
  elseif db.syncSeen or db.optInNudge then
    local at = tonumber(db.syncSeen)
    out[2] = "sync: wrote to this game folder before"
      .. (at and date and (" (last seen " .. date("%b %d", at):gsub(" 0", " ") .. ")") or "")
      .. ", but its file was empty at this login (an addon update empties it until sync writes again)"
  else
    out[2] = "sync: no sign of it in this game folder at this login (an addon update empties its file until sync writes again; the addon keeps track from 0.16.2 on)"
  end
  local notice = NS.PriceNotice(market)
  if not notice and t and t.seed and not (NS.IsForeverClient and not NS.IsForeverClient()) then
    notice = NS.SeedNote(market, NS.OwnScanInUse and NS.OwnScanInUse(market), true)
  end
  -- Likewise a sync that stopped, which the notice leaves out while a fresh scan is in use.
  if not notice and t and not t.seed and not t.imported then notice = NS.StaleNote() end
  if notice then out[3] = notice end
  return out
end

-- " in the starting prices from Oct 1" while the market runs on them, else "". Appended to
-- every sentence that compares against the median, so a deal found against old prices says so.
function NS.SnapshotSuffix(market)
  if not NS.TableIsSeed(market) then return "" end
  return " in the " .. NS.StartingText(NS.TableDate(market))
end

-- Watchlist alerts wait for live prices: a threshold met only against an old snapshot would
-- send the player to the auction house for nothing.
-- The player's own scan is live prices too.
function NS.AlertsPaused(market)
  market = market or NS.Market()
  return NS.TableIsSeed(market) and not overlayActive(market)
end

-- Age of the prices in use, in seconds, or nil when there are none: since the player's own scan
-- while it is in use (0.13.1), else since the newest scan in the table.
function NS.TableAge(market)
  local ts = NS.PricesSeen(market)
  if not ts then return nil end
  return math.max(0, NS.Now() - ts)
end

-- "scanned 2 h ago", "your scan 4 min ago" or "starting prices from Oct 1": what the prices' age means,
-- in the words every surface uses. nil without prices. Pure apart from the tables.
function NS.PricesAgeText(market)
  market = market or NS.Market()
  local ts, own = NS.PricesSeen(market)
  if not ts then return nil end
  if own then return "your scan " .. NS.UI.AgoText(math.max(0, NS.Now() - ts)) end
  if NS.TableIsSeed(market) then return NS.SeedLabel(market) end
  return "scanned " .. NS.UI.AgoText(math.max(0, NS.Now() - ts))
end

-- ---------------------------------------------------------------------------------------------
-- Sell pace: how fast an item sells, from the estimated units sold a day (ahledger.com works it
-- out from consecutive scans of the house) against the units listed now. Pure, for the harness.
-- ---------------------------------------------------------------------------------------------

-- Days of stock at which each pace ends.
NS.PACE_FAST_DAYS = 1
NS.PACE_STEADY_DAYS = 3
NS.PACE_SLOW_DAYS = 14

-- { tier = "fast" | "steady" | "slow" | "barely", perDay, days } or nil without an estimate.
-- days is the units listed over the units sold a day: how long what is listed would last.
function NS.Pace(row)
  if type(row) ~= "table" or type(row.perDay) ~= "number" then return nil end
  local perDay, qty = row.perDay, row.qty or 0
  if qty <= 0 then
    -- Sold out: what sells at a day or more is fast; under that it barely moves.
    return { tier = perDay >= 1 and "fast" or "barely", perDay = perDay, days = nil, soldOut = true }
  end
  local days = perDay > 0 and qty / perDay or nil
  local tier
  if not days or days > NS.PACE_SLOW_DAYS then tier = "barely"
  elseif days < NS.PACE_FAST_DAYS then tier = "fast"
  elseif days <= NS.PACE_STEADY_DAYS then tier = "steady"
  else tier = "slow" end
  return { tier = tier, perDay = perDay, days = days }
end

-- Whether the market's table carries sales estimates (0.14.5): true, false when it has none at
-- all, nil without a table. ahledger.com states them for a house only once it has 6 hours of
-- scan pairs (full scans 20 to 60 minutes apart) in the last week, so a thinly scanned house
-- has no estimate for any item, and the tooltip used to say nothing, which read as a fault.
function NS.MarketPaced(market)
  local t = NS.TableFor(market or NS.Market())
  if not t then return nil end
  return (t.paced or 0) > 0
end

-- What the tooltip and the posting panel say in place of a pace on such a house.
NS.PACE_MISSING = "AH sales: no speed yet, not enough close scans here"
-- On the snapshot that ships with the addon the snapshot is the reason, whatever the house has now.
NS.PACE_MISSING_SEED = "AH sales: no speed in the starting prices"
NS.PACE_MISSING_SHORT = "no sales speed yet"

-- The full line for a house without estimates, by the table in use.
function NS.PaceMissingText(seed)
  return (seed and NS.PACE_MISSING_SEED or NS.PACE_MISSING) .. " (/ahl pace)"
end

-- The words are the same on ahledger.com: say what is measured (auction house sales) and how fast.
local PACE_WORD = { fast = "Sells fast", steady = "Sells steadily", slow = "Sells slowly", barely = "Barely sells" }
-- For a column headed "AH sales".
local PACE_SHORT = { fast = "fast", steady = "steadily", slow = "slowly", barely = "barely" }
local PACE_COLOUR = { fast = "|cff3ddc6a", steady = "|cffededf2", slow = "|cffffd23f", barely = "|cff9d9d9d" }

local PACE_PHRASE = { fast = "sells fast", steady = "sells steadily", slow = "sells slowly", barely = "barely sells" }

function NS.PaceWord(tier) return PACE_WORD[tier] end
-- "sells fast", "barely moves": for a line that already says something else.
function NS.PacePhrase(tier) return PACE_PHRASE[tier] end
function NS.PaceShort(tier) return PACE_SHORT[tier] end
function NS.PaceColour(tier) return PACE_COLOUR[tier] or "|cff9d9d9d" end

-- 36000 -> "36,000", 1437 -> "1,400", 37 -> "37", 0.4 -> "<1": the way the site rounds it, since
-- an estimate printed to the unit claims more than it knows.
function NS.RoughCount(n)
  if not n then return "?" end
  if n > 0 and n < 1 then return "<1" end
  if n < 10 then return tostring(math.floor(n + 0.5)) end
  local step = 10 ^ (math.floor(math.log10 and math.log10(n) or (math.log(n) / math.log(10))) - 1)
  local v = math.floor(n / step + 0.5) * step
  local s = tostring(math.floor(v))
  local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
  return (out:gsub("^,", ""))
end

-- How long what is listed now would last: "listings clear in ~2 days".
local function stockText(days)
  if not days then return nil end
  if days < 1 then return "listings clear in under a day" end
  if days < 1.5 then return "listings clear in about a day" end
  if days > 60 then return "listings would take over two months to clear" end
  return string.format("listings clear in ~%d days", math.floor(days + 0.5))
end

-- "~36,000 sold a day", "under one sold a day", "none sold this week".
function NS.SoldText(perDay)
  if not perDay or perDay <= 0 then return "none sold this week" end
  if perDay < 1 then return "under one sold a day" end
  return "~" .. NS.RoughCount(perDay) .. " sold a day"
end

-- "Sells steadily on the AH: ~200 sold a day, listings clear in ~2 days", without the colour.
-- Pure.
function NS.PaceText(p)
  if not p then return nil end
  if p.perDay <= 0 then return PACE_WORD.barely .. " on the AH: none sold this week" end
  local stock = p.soldOut and "none listed now" or stockText(p.days)
  return PACE_WORD[p.tier] .. " on the AH: " .. NS.SoldText(p.perDay) .. (stock and (", " .. stock) or "")
end

-- What /ahl pace prints: what the line means and where it comes from, and on a house without
-- estimates (0.14.5) why there are none and what brings them.
function NS.PaceHelp(market)
  market = market or NS.Market()
  local out = {
    "Auction house sales speed: how fast an item sells on your auction house, estimated by ahledger.com from players' scans over the last week.",
    "Sells fast: what is listed now clears in under a day. Sells steadily: within 3 days. Sells slowly: within 2 weeks. Barely sells: longer, or none sold this week.",
    "\"~200 sold a day\" is the estimate; it leans low. Switch it off with /ahl set tooltipPace off and /ahl set barPace off.",
  }
  if NS.MarketPaced(market) == false then
    out[#out + 1] = string.format("%s has no sales speeds yet. They are worked out from full scans taken 20 to 60 minutes apart, and most scans here come further apart than that. To help: with AHledger sync running, scan the auction house, then scan again 20 to 60 minutes later. Once the house has about 6 hours of such scans in a week, the speeds show after a /reload.", NS.MarketLabel and NS.MarketLabel(market) or market)
    local t = NS.TableFor(market)
    if t and t.seed then
      out[#out + 1] = "These are the starting prices that ship with the addon, which cannot gain speeds by themselves. AHledger sync brings live prices: ahledger.com/download"
    elseif t and t.imported then
      out[#out + 1] = "These prices are a pasted table, which cannot gain speeds by itself. Paste a fresh one from ahledger.com, or use AHledger sync, to get any speeds the site has now."
    end
  end
  return out
end

-- How long a quantity would take to sell at the auction house's pace, for the posting panel:
-- "at that pace your 120 would sell in about 14 hours". nil without a pace or a quantity.
function NS.ClearText(p, count)
  if not p or not count or count <= 0 then return nil end
  if p.perDay <= 0 then return string.format("none sold this week; your %d may wait", count) end
  local days = count / p.perDay
  local when
  if days < 1 / 24 then when = "would sell within the hour"
  elseif days < 1 then when = string.format("would sell in about %d hours", math.max(1, math.floor(days * 24 + 0.5)))
  elseif days < 1.5 then when = "would sell in about a day"
  elseif days > 60 then when = "would take over two months to sell"
  else when = string.format("would sell in about %d days", math.floor(days + 0.5)) end
  return string.format("at that pace your %d %s", count, when)
end

-- A list cell for the tabs ("Sold/day"): "36,000" in the pace colour, "<1", or a grey dash.
function NS.PaceCell(row)
  local pace = NS.Pace(row)
  if not pace then return "|cff9d9d9d-|r" end
  return NS.PaceColour(pace.tier) .. NS.RoughCount(pace.perDay) .. "|r"
end

-- ---------------------------------------------------------------------------------------------
-- Other markets (0.10.0): the same item on the other faction's house and on the cheapest house
-- in the region. AHledger sync writes every market's table into the data file, so this is a
-- lookup in what is already loaded, never a download. Pure.
-- ---------------------------------------------------------------------------------------------

-- The other faction's market key, or nil when the key names no faction.
function NS.OtherFaction(market)
  local game, ruleset, faction, region = (market or ""):match("^([^/]+)/([^/]+)/([^/]+)/([^/]+)$")
  if not game then return nil end
  local other = faction == "horde" and "alliance" or (faction == "alliance" and "horde") or nil
  if not other then return nil end
  return string.format("%s/%s/%s/%s", game, ruleset, other, region)
end

local regionCache = {} -- market -> its region's other markets
local crossCache = {} -- market .. ":" .. item -> CrossMarket's answer

-- Forgotten whenever a table changes (an import, a login): the lists and answers below are
-- cheap to build once and costly to build per tooltip.
function NS.CrossMarketReset()
  regionCache = {}
  crossCache = {}
end

-- Every market with a table in the same game and region as `market`, other than itself.
function NS.RegionMarkets(market)
  local hit = regionCache[market]
  if hit then return hit end
  local game, _, _, region = (market or ""):match("^([^/]+)/([^/]+)/([^/]+)/([^/]+)$")
  local out = {}
  if not game then return out end
  for _, m in ipairs(NS.KnownMarkets()) do
    if m ~= market and m:sub(1, #game + 1) == game .. "/" and m:sub(-(#region + 1)) == "/" .. region then
      out[#out + 1] = m
    end
  end
  regionCache[market] = out
  return out
end

-- { other = { market, row } or nil, cheapest = { market, row } or nil }: the other faction's row
-- when its table prices the item, and the region market with the lowest median when it is under
-- this market's (or any priced market when the item is not priced here). Shipped snapshots are
-- skipped, since a snapshot price is not one to travel for.
function NS.CrossMarket(itemID, market)
  market = market or NS.Market()
  local key = market .. ":" .. tostring(itemID)
  local hit = crossCache[key]
  if hit then return hit end
  local out = {}
  local other = NS.OtherFaction(market)
  if other then
    local row = NS.Price(itemID, other)
    if row and row.median and not NS.TableIsSeed(other) then out.other = { market = other, row = row } end
  end
  local here = NS.Price(itemID, market)
  local best = nil
  for _, m in ipairs(NS.RegionMarkets(market)) do
    local row = NS.Price(itemID, m)
    if row and row.median and (row.qty or 0) > 0 and not NS.TableIsSeed(m) then
      if not best or row.median < best.row.median then best = { market = m, row = row } end
    end
  end
  if best and (not here or not here.median or best.row.median < here.median) then out.cheapest = best end
  crossCache[key] = out
  return out
end
