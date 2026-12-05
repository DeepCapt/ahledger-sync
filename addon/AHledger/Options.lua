--[[
  Options panel (/ahl) and the disenchant estimate.

  The panel uses the Settings API where the client has it (Classic Era 1.15+ and Forever) and
  falls back to an Interface Options page elsewhere. Every switch is a key in AHledgerDB.settings.
]]
local _, NS = ...
-- Modern clients (Forever runs the Mainline UI) moved item info under C_Item.
local GetItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

-- What scanner only turns off, in the words every message about it uses (ScannerOnly.lua).
NS.SCANNER_ONLY_WHAT = "tooltip lines, ledger bar, crafting margins and recipe dots, auction house panels, bag dots, vendor and quest reward marks, watchlist alerts, links to ahledger.com and chat summaries"
-- And what stays, in the same words everywhere.
NS.SCANNER_ONLY_KEPT = "The scan button with its Save and upload, the minimap button and the line that says when your market needs a scan stay as you have them."

local OPTIONS = {
  { key = "scannerOnly", short = "Scanner only (prices shown by another addon)", label = "Scanner only (prices shown by another addon)", tip = "For players who see AHledger's prices through another addon. AHledger keeps scanning the auction house and AHledger sync keeps sending your scans, as the scanning and contribution switches below are set. " .. NS.SCANNER_ONLY_KEPT .. " AHledger's " .. NS.SCANNER_ONLY_WHAT .. " turn off. Turning this off puts those switches back as they were. /ahl scanner on and /ahl scanner off do the same.", announces = true },
  { key = "tooltip", short = "Prices in item tooltips", label = "Show prices in item tooltips", tip = "The AHledger line on every item tooltip." },
  { key = "tooltipShift", short = "Tooltip: only while Shift is held", label = "Tooltip: show prices only while Shift is held", tip = "Keeps item tooltips short until you hold Shift over the item; the block appears the moment the key goes down." },
  { key = "tooltipMin", short = "Tooltip: lowest buyout", label = "Tooltip: show the lowest buyout", tip = "The lowest buyout in the latest scan, after the median, in the short and the full tooltip, when the median leads. Not shown twice when the lowest already leads." },
  { key = "tooltipLeadLowest", short = "Tooltip: lead with the lowest buyout", label = "Tooltip: lead with the lowest buyout", tip = "Puts the lowest buyout in the latest scan first, the price you would pay, then the median, in the short and the full tooltip. On since 0.16.3; turn it off to put the median first. The median still decides Auction it or Vendor it and the craft or buy line. The lowest can be a single item, or already bought since the scan." },
  { key = "tooltipChange", short = "Tooltip: 7-day change", label = "Tooltip: show 7-day change", tip = "Median now against the 7-day median." },
  { key = "tooltipQuantity", short = "Tooltip: units listed", label = "Tooltip: show units listed", tip = "How many are on the auction house right now." },
  { key = "tooltipPace", short = "Tooltip: AH sales speed", label = "Tooltip: show how fast it sells on the auction house", tip = "Sells fast, steadily, slowly or barely, with the estimated units sold a day and how soon the current listings would clear. ahledger.com estimates it from players' scans; it leans low. /ahl pace explains it." },
  { key = "tooltipVendor", short = "Tooltip: vendor prices", label = "Tooltip: show vendor prices", tip = "What a vendor pays you for the item, and a Buy from a vendor line when a vendor sells it for less than its lowest listing." },
  { key = "tooltipDisenchant", short = "Tooltip: disenchant value", label = "Tooltip: show disenchant value", tip = "Expected value of the materials at current prices, for uncommon and better gear." },
  { key = "crafting", short = "Crafting margins", label = "Crafting margins in profession windows", tip = "Reagent cost, result value, and margin under the recipe." },
  { key = "craftDots", short = "Profession window: profit dots", label = "Profit dots beside each recipe in the profession window", tip = "A dot at the right of every recipe in the list, so you can see what pays without clicking each one. Green clears 10% over reagent cost, grey is about even, yellow loses up to 30%, red more, and a grey question mark means something is unpriced. Hover a row for the exact margin. Needs Crafting margins on." },
  { key = "autoScan", short = "Scan the auction house automatically", label = "Scan the auction house automatically", tip = "One full scan when you open the auction house, at most every 15 minutes." },
  { key = "scanButton", short = "Scan button on the auction house", label = "Show the scan button on the auction house", tip = "" },
  { key = "reloadPrompt", short = "Save and upload button after a scan", label = "Offer Save and upload after a scan", tip = "The game writes a scan to disk only at logout or /reload, and AHledger sync reads the disk. After a scan the scan button becomes Save and upload, which reloads the interface when you click it. Never automatic, never in combat. /ahl upload does the same." },
  { key = "scanNudge", short = "Say when nobody has scanned this market lately", label = "Say when this market needs a scan", tip = "One line when you open the auction house and your market has no price table or one older than six hours. Once per session." },
  { key = "contribute", short = "Contribute scans to ahledger.com", label = "Contribute scans to ahledger.com", tip = "Lets AHledger sync upload your scans. A scan contains listings only: no character, account, or chat data. Turn off to keep scans on this machine." },
  { key = "observe", short = "Contribute item sources", label = "Contribute item sources (drops, vendors, quests, fishing)", tip = "Notes which creature, chest, vendor or quest gave which item, and the zone, so item pages on ahledger.com can say where things come from. Source ids, names, zones, items and vendor prices only: nothing about your character. Needs Contribute scans on." },
  { key = "alertSound", short = "Sound for watchlist alerts", label = "Play a sound for watchlist alerts", tip = "" },
  { key = "tooltipBags", short = "Tooltip: bag count and value", label = "Tooltip: show how many you have and their value", tip = "Count across bags and bank, valued at the market median." },
  { key = "postingHelper", short = "Auction house: posting helper", label = "Auction house: price panel when selling", tip = "Median, minimum, range and buttons that fill the price field. Posting stays your click." },
  { key = "ahColumn", short = "Auction house: price column in results", label = "Auction house: median and percent in browse results", tip = "Each result row shows the median and how far the listing sits from it." },
  { key = "minimap", short = "Minimap button", label = "Show the minimap button", tip = "Left-click opens the window, right-click scans. Drag it around the minimap's edge." },
  { key = "bar", short = "Ledger bar", label = "Show the ledger bar", tip = "A strip with your bags at median, gold this session, watchlist alerts, deals in your latest scan, and a watchlist ticker. Drag it anywhere; each number opens its tab. /ahl bar toggles it." },
  { key = "barLocked", short = "Lock the ledger bar", label = "Lock the ledger bar in place", tip = "Stops drags from moving it. /ahl bar unlock or the right-click menu on the AH mark undoes this." },
  { key = "barPace", short = "Ledger bar: AH sales speed", label = "Ledger bar: show auction house sales speed", tip = "How much of your bags sells fast on the auction house, how many deals sell, and how fast each watchlist item sells." },
  { key = "barTicker", short = "Ledger bar: watchlist ticker", label = "Ledger bar: walk the watchlist", tip = "The last segment shows one watched item at a time with its median and 7-day change, changing every few seconds." },
  { key = "tooltipCompact", short = "Tooltip: compact, one line and a verdict", label = "Tooltip: compact block", tip = "Replaces the full block with one line (median, 7-day change, units listed) and a verdict: Auction it or Vendor it. The other tooltip switches still apply." },
  { key = "tooltipShiftMore", short = "Tooltip: compact until Shift is held", label = "Tooltip: compact block, hold Shift for the full one", tip = "Keeps item tooltips short (the compact block) and shows the full block, with the range, sales pace, craft cost, other markets, vendor and disenchant lines, while Shift is held. The compact block option above wins when it is on." },
  { key = "tooltipCraft", short = "Tooltip: craft or buy", label = "Tooltip: say whether to craft it or buy it", tip = "For an item one of your characters can make: the reagent cost at current medians, or at the vendor price for a reagent a vendor sells for less, against the item's median. Craft it, Buy it, or Craft or buy. Recipes are remembered whenever a profession window is open." },
  { key = "tooltipMarkets", short = "Tooltip: other faction and cheapest market", label = "Tooltip: show the other faction's price and the cheapest market in the region", tip = "In the full block: the item's median on the other faction's house, and the house in your region where it is cheapest when that beats yours. Uses the tables AHledger sync already writes." },
  { key = "bagDots", short = "Bags: dots on slots", label = "Bags: a dot on each slot worth noting", tip = "Bottom-left corner of a bag slot. Green: worth auctioning, the median beats the vendor by half again. Yellow: vendor it, the vendor pays more than the auction median. Grey: junk. Blue: on your watchlist." },
  { key = "pulse", short = "Market pulse at login", label = "Say what moved on your market at login", tip = "When a newer price table loads, one line with the three biggest risers and fallers since the last one you saw. /ahl pulse prints it again." },
  { key = "postingPlan", short = "Auction house: posting plan", label = "Auction house: how many to post and for how long", tip = "In the posting panel: from the sales pace, how many of what you carry to post, for which duration, and how many to hold back so no deposit is lost on an expired auction. For stackable goods a button fills the quantity." },
  { key = "autoUpload", short = "Reload after a scan when leaving the auction house", label = "Reload the interface when you leave the auction house after a scan", tip = "Off by default. On: when the auction house closes with a scan from this session not yet saved to disk, the interface reloads a moment later, which writes the scan so AHledger sync can send it. Never in combat. The Save and upload button does the same by hand." },
  { key = "ledger", short = "Ledger: posts, sales and purchases", label = "Keep a ledger of what you post, sell and buy", tip = "Noted as you post and as you take the auction house mail: the item, the quantity, the money, the house cut. The Ledger tab sums it per item for the last N days. Nothing is taken or posted by the addon." },
  { key = "undercutCheck", short = "Auction house: say when your auctions are undercut", label = "Auction house: say when your auctions are undercut", tip = "When your auctions list loads, each listing is set against the lowest price for that item in your latest scan. One line names the undercut ones, once per visit; the Ledger tab lists them, and a right-click there cancels one." },
  { key = "sightings", short = "Contribute players seen (PvP ladder)", label = "Contribute the players you see, for the PvP ladder", tip = "Notes the name, faction, class and level of every player the client shows you (your target, mouseovers, nameplates, your group, battleground scoreboards, your guild roster, /who). AHledger sync sends the names, and ahledger.com reads each one's kills and rank from Blizzard's own character profiles for the PvP ladder. Names and what anyone nearby can see, nothing about you. Needs Contribute scans on." },
  { key = "pvpPoints", short = "Contribute your Rank Points (PvP)", label = "Contribute your own Rank Points, for your PvP progress on ahledger.com", tip = "Notes your character's Rank Points, rank and Honor at login, when they change, and when a battleground starts and ends (and whether your side won). AHledger sync sends them, and your character's public page on ahledger.com shows how far the next rank is; across many players the site works out what a win or a loss is worth. Your own numbers only. Turning it off deletes what was noted. Needs Contribute scans on." },
  { key = "talents", short = "Contribute your talents (build library)", label = "Contribute your own talents, for the build library on ahledger.com", tip = "Notes the talents your character has taken, at login and when you spend or reset a point. AHledger sync sends them, and ahledger.com lists the builds players run and how many run each. Talents, class and level only: no character name is kept or sent, and nothing about anyone else. /ahl talents shows what was read. Turning it off deletes what the addon noted and stops the sending; what was already sent goes when you revoke your upload key on ahledger.com. Needs Contribute scans on; WoW Forever only." },
  { key = "tooltipPvp", short = "Tooltip: PvP rank and kills on players", label = "Tooltip: show a player's PvP rank and kills", tip = "Mouse over a player and the tooltip shows their honor rank and honorable kills from the PvP ladder, which AHledger sync downloads for your region. Players the ladder has not read yet show nothing." },
  { key = "inventorySync", short = "Send bags and bank to my account", label = "Send bags and bank to my account (net worth on ahledger.com)", tip = "AHledger counts each character's gold, bags and bank (the bank while it is open) for the Bags tab. With this on, AHledger sync also sends those counts to your account, and ahledger.com/networth values them every day. Item ids and counts, gold and character names only; only you can see the page. Off: nothing is sent, and the Bags tab still shows your bank and alts. Needs sync paired with your account." },
  { key = "listsPanel", short = "Auction house: shopping list panel", label = "Auction house: show your shopping lists beside the house", tip = "What is left to buy on your lists from ahledger.com/lists, with the lowest price in your latest scan. Click an item to search for it. Purchases are ticked off as you take their mail. /ahl list opens the Lists tab." },
  { key = "tooltipLists", short = "Tooltip: shopping list", label = "Tooltip: say when an item is on a shopping list", tip = "How many you have bought of how many, and your max price." },
  { key = "watchSync", short = "Watchlist in step with your account", label = "Keep the watchlist in step with your account on ahledger.com", tip = "AHledger sync sends items you watch here to your account and brings back the ones you watch on the site, so both lists are the same. Alert prices stay where they were set. Needs sync paired with your account." },
  { key = "questRewards", short = "Quest rewards: mark the best value", label = "Quest rewards: mark the best value", tip = "When a quest offers a choice, each option shows its worth (median or vendor, whichever is more) and the best one is marked." },
  { key = "mailSummary", short = "Mailbox: auction summary in chat", label = "Mailbox: one line on what the auction house sent", tip = "On opening the mailbox: how many sold and for how much, how many expired, outbid, won or cancelled. Nothing is opened or taken." },
  { key = "scanSummary", short = "Scan: deals in chat when it finishes", label = "Scan: say what deals it found", tip = "After a scan saves, one line with the number of deals and the best three." },
  { key = "siteLinks", short = "Links to ahledger.com", label = "Show links to ahledger.com pages", tip = "One muted line at the foot of the Deals, Crafting and Watchlist tabs, the weekly market report once after a scan, and one launch message. /ahl link and ctrl+right-click on a row work either way." },
  { key = "vendorFlips", short = "Vendors: mark items worth flipping", label = "Vendors: mark items that sell for more at auction", tip = "At a merchant, an item whose median is well above its vendor price shows the profit per purchase and the stock left when limited." },
}

NS.OPTIONS = OPTIONS

local category = nil
-- The panel's own controls, so a change made elsewhere (scanner only turns many switches at
-- once, /ahl set, the window's Options tab) shows when the panel is next looked at.
local panelSettings = {}
local legacyChecks = {}

local function registerWithSettingsApi()
  local cat, layout = Settings.RegisterVerticalLayoutCategory("AHledger")
  category = cat
  for _, o in ipairs(OPTIONS) do
    local variable = "AHLEDGER_" .. o.key:upper()
    local function apply(v)
      v = v and true or false
      if (NS.Setting(o.key) and true or false) ~= v then
        NS.SetSetting(o.key, v)
        if not o.announces then NS.Print(string.format("%s: %s", o.label, v and "on" or "off")) end
      end
    end
    -- The default is the switch's fresh-install value, which is what the panel's Defaults
    -- button puts back (not the value it had at login).
    local setting = Settings.RegisterProxySetting(cat, variable, Settings.VarType.Boolean, o.label, NS.DefaultSetting(o.key) and true or false,
      function() return NS.Setting(o.key) and true or false end,
      apply)
    -- Some client builds only notify through the value-changed callback, so listen there too.
    if Settings.SetOnValueChangedCallback then
      Settings.SetOnValueChangedCallback(variable, function(_, _, v) apply(v) end)
    end
    panelSettings[o.key] = setting
    local createCheckbox = Settings.CreateCheckbox or Settings.CreateCheckBox
    createCheckbox(cat, setting, o.tip ~= "" and o.tip or nil)
  end
  -- Market override: a dropdown of every market with a table loaded, plus "detect".
  local function options()
    local container = Settings.CreateControlTextContainer()
    container:Add("", "Detect from realm and faction")
    for _, m in ipairs(NS.KnownMarkets()) do container:Add(m, m) end
    return container:GetData()
  end
  local function applyMarket(v)
    v = type(v) == "string" and v or ""
    if (NS.Setting("market") or "") ~= v then
      NS.SetSetting("market", v)
      NS.Print("market: " .. (v == "" and "detected from realm and faction" or NS.MarketLabel(v)))
    end
  end
  local marketSetting = Settings.RegisterProxySetting(cat, "AHLEDGER_MARKET", Settings.VarType.String, "Market for prices", "",
    function() return NS.Setting("market") or "" end,
    applyMarket)
  if Settings.SetOnValueChangedCallback then
    Settings.SetOnValueChangedCallback("AHLEDGER_MARKET", function(_, _, v) applyMarket(v) end)
  end
  local createDropdown = Settings.CreateDropdown or Settings.CreateDropDown
  createDropdown(cat, marketSetting, options, "Which market's price table the tooltips and margins use. Detected from your realm name and faction unless set here.")
  local _ = layout
  Settings.RegisterAddOnCategory(cat)
end

local function registerLegacyPanel()
  local frame = CreateFrame("Frame", "AHledgerOptionsPanel", UIParent)
  frame.name = "AHledger"
  local title = frame:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", 16, -16)
  title:SetText("AHledger")
  local y = -48
  for _, o in ipairs(OPTIONS) do
    local cb = CreateFrame("CheckButton", "AHledgerOption_" .. o.key, frame, "InterfaceOptionsCheckButtonTemplate")
    cb:SetPoint("TOPLEFT", 16, y)
    local label = cb.Text or _G[cb:GetName() .. "Text"]
    if label and label.SetText then label:SetText(o.label) end
    cb.tooltipText = o.tip ~= "" and o.tip or nil
    cb:SetChecked(NS.Setting(o.key) and true or false)
    cb:SetScript("OnClick", function(self) NS.SetSetting(o.key, self:GetChecked() and true or false) end)
    legacyChecks[o.key] = cb
    y = y - 26
  end
  frame:SetScript("OnShow", function() NS.SyncOptionsPanel() end)
  local note = frame:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
  note:SetPoint("TOPLEFT", 16, y - 8)
  note:SetWidth(560)
  note:SetJustifyH("LEFT")
  note:SetText("Market: " .. NS.Market() .. "   ·   /ahl watch for the watchlist, /ahl import to paste a price table")
  if InterfaceOptions_AddCategory then InterfaceOptions_AddCategory(frame) end
  category = frame
end

-- Brings the panel's checkboxes in line with the saved settings. Never raises: a client whose
-- Settings objects lack NotifyUpdate keeps the old look until the panel is reopened.
function NS.SyncOptionsPanel()
  for _, setting in pairs(panelSettings) do
    if setting.NotifyUpdate then pcall(setting.NotifyUpdate, setting) end
  end
  for key, cb in pairs(legacyChecks) do
    pcall(cb.SetChecked, cb, NS.Setting(key) and true or false)
  end
end

function NS.OpenOptions()
  if Settings and Settings.OpenToCategory and category and category.GetID then
    Settings.OpenToCategory(category:GetID())
  elseif InterfaceOptionsFrame_OpenToCategory and category then
    InterfaceOptionsFrame_OpenToCategory(category)
    InterfaceOptionsFrame_OpenToCategory(category)
  else
    NS.Status()
  end
end

function NS.OnSettingChanged(key)
  if (key == "scanButton" or key == "reloadPrompt") and NS.RefreshScanButton then NS.RefreshScanButton() end
  if key == "minimap" and NS.RefreshMinimap then NS.RefreshMinimap() end
  if (key == "observe" or key == "contribute") and NS.ObserveRefresh then NS.ObserveRefresh() end
  if key == "ahColumn" and NS.RefreshMedianColumn then NS.RefreshMedianColumn() end
  if (key == "craftDots" or key == "crafting") and NS.RefreshRecipeDots then NS.RefreshRecipeDots() end
  if key == "crafting" and NS.RefreshCraftLine then NS.RefreshCraftLine() end
  if (key == "postingHelper" or key == "postingPlan") and NS.RefreshPostingPanel then NS.RefreshPostingPanel() end
  -- NS.SettingsBatch: scanner only flipping many switches at once redraws the bar and the
  -- window once at the end instead of after each one.
  local batch = NS.SettingsBatch
  if (key == "bar" or key == "barLocked" or key == "barTicker" or key == "dealsPercent" or key == "dealsMinValue") and NS.RefreshBar and not batch then NS.RefreshBar() end
  if key == "vendorFlips" and NS.RefreshVendorFlips then NS.RefreshVendorFlips() end
  if key == "questRewards" and NS.RefreshQuestRewards then NS.RefreshQuestRewards() end
  if key == "bagDots" and NS.RefreshBagDots then NS.RefreshBagDots() end
  if NS.PvpSettingChanged then NS.PvpSettingChanged(key) end
  if NS.TalentsSettingChanged then NS.TalentsSettingChanged(key) end
  if key ~= "minimapAngle" and key ~= "barX" and key ~= "barY" and NS.RefreshWindow and not batch then NS.RefreshWindow() end
end

-- ---------------------------------------------------------------------------------------------
-- Disenchant estimate: expected material value by quality and item level, from the vanilla
-- tables. Mirrors the disenchant table on ahledger.com, bracket for bracket, so the
-- tooltip and the item page agree. Each yield: item id, min count, max count, chance.
-- The dust changes tier five levels after the essence does: Strange Dust runs to item level
-- 25 and Soul Dust starts at 26. Weapons give the essence where armor gives the dust.
-- ---------------------------------------------------------------------------------------------

-- One row per five-level bracket: from, dust { id, min, max, chance }, essence { id, min, max,
-- chance }, shard { id, chance } (nil below 16).
local BRACKETS = {
  { 5, { 10940, 1, 2, 0.80 }, { 10938, 1, 2, 0.20 }, nil },
  { 16, { 10940, 2, 3, 0.75 }, { 10939, 1, 2, 0.20 }, { 10978, 0.05 } },
  { 21, { 10940, 4, 6, 0.75 }, { 10998, 1, 2, 0.15 }, { 10978, 0.10 } },
  { 26, { 11083, 1, 2, 0.75 }, { 11082, 1, 2, 0.20 }, { 11084, 0.05 } },
  { 31, { 11083, 2, 5, 0.75 }, { 11134, 1, 2, 0.20 }, { 11138, 0.05 } },
  { 36, { 11137, 1, 2, 0.75 }, { 11135, 1, 2, 0.20 }, { 11139, 0.05 } },
  { 41, { 11137, 2, 5, 0.75 }, { 11174, 1, 2, 0.20 }, { 11177, 0.05 } },
  { 46, { 11176, 1, 2, 0.75 }, { 11175, 1, 2, 0.20 }, { 11178, 0.05 } },
  { 51, { 11176, 2, 5, 0.75 }, { 16202, 1, 2, 0.20 }, { 14343, 0.05 } },
  { 56, { 16204, 1, 2, 0.75 }, { 16203, 1, 2, 0.20 }, { 14344, 0.05 } },
  { 61, { 16204, 2, 5, 0.75 }, { 16203, 2, 3, 0.20 }, { 14344, 0.05 } },
}
local NEXUS = 20725

local function bracketFor(ilvl)
  local b = BRACKETS[1]
  for _, row in ipairs(BRACKETS) do
    if ilvl >= row[1] then b = row end
  end
  return b
end

-- quality: 2 uncommon, 3 rare, 4 epic; weapon swaps the dust and essence odds. Returns a list
-- of { id, min, max, chance } or nil.
function NS.DisenchantYield(quality, ilvl, weapon)
  if not ilvl or ilvl < 5 then return nil end
  local b = bracketFor(ilvl)
  if quality == 2 then
    local d, e = b[2], b[3]
    local dust = { d[1], d[2], d[3], weapon and e[4] or d[4] }
    local essence = { e[1], e[2], e[3], weapon and d[4] or e[4] }
    if b[4] then return { dust, essence, { b[4][1], 1, 1, b[4][2] } } end
    return { dust, essence }
  elseif quality == 3 then
    return { { b[4] and b[4][1] or 10978, 1, 1, 1 } }
  elseif quality == 4 then
    if ilvl >= 61 then return { { NEXUS, 1, 2, 1 } } end
    if ilvl >= 56 then return { { NEXUS, 1, 1, 1 } } end
    if ilvl >= 51 then return { { 14343, 2, 4, 1 } } end
    if ilvl >= 46 then return { { 11178, 2, 4, 1 } } end
    if ilvl >= 40 then return { { 11177, 2, 4, 1 } } end
    -- The vanilla tables list no epics under 40; the bracket's large shard is the nearest guess.
    return { { ilvl >= 31 and 11139 or 11084, 1, 1, 1 } }
  end
  return nil
end

function NS.DisenchantValue(link, market)
  local _, _, quality, ilvl, _, _, _, _, _, _, _, classID = GetItemInfo(link)
  if not quality or not ilvl or ilvl < 5 then return nil end
  local weaponClass = Enum and Enum.ItemClass and Enum.ItemClass.Weapon or 2
  if classID ~= (Enum and Enum.ItemClass and Enum.ItemClass.Armor or 4) and classID ~= weaponClass then
    return nil
  end
  local yield = NS.DisenchantYield(quality, ilvl, classID == weaponClass)
  if not yield then return nil end
  local total, known = 0, false
  for _, y in ipairs(yield) do
    local id, minCount, maxCount, chance = y[1], y[2], y[3], y[4]
    local p = id and NS.Price(id, market)
    if p and p.median then
      total = total + p.median * ((minCount + maxCount) / 2) * chance
      known = true
    end
  end
  return known and math.floor(total) or nil
end

-- ---------------------------------------------------------------------------------------------

function NS.Init()
  if Settings and Settings.RegisterVerticalLayoutCategory and Settings.RegisterProxySetting and (Settings.CreateCheckbox or Settings.CreateCheckBox) then
    local ok, e = pcall(registerWithSettingsApi)
    if not ok then
      NS.Print("options panel unavailable: " .. tostring(e))
      registerLegacyPanel()
    end
  else
    registerLegacyPanel()
  end
  if NS.InitTooltip then NS.InitTooltip() end
end

function NS.OnLogin()
  if NS.HookCrafting then NS.HookCrafting() end
  if NS.HookAuctionHouse then NS.HookAuctionHouse() end
  if NS.HookBags then NS.HookBags() end
  if NS.HookLedger then NS.HookLedger() end
  if NS.RefreshMinimap then NS.RefreshMinimap() end
  if NS.InitBroker then NS.InitBroker() end
  if NS.InitBar then NS.InitBar() end
  if C_Timer and C_Timer.After then
    C_Timer.After(5, function() if NS.CheckAlerts then NS.CheckAlerts() end end)
  end
  -- In scanner only the version notes about the interface are marked as seen without being
  -- said. The ones about what is collected (0.12.0, 0.13.0) are always said: contribution stays on.
  local quiet = NS.Setting("scannerOnly")
  local function say(msg) if not quiet then NS.Print(msg) end end
  -- Once, after updating to 0.9.0: what the new tooltip line is, and where to read more.
  local db = NS.Db()
  if not db.paceIntro then
    db.paceIntro = true
    say("0.9.0: tooltips now show how fast an item sells on your auction house, estimated from players' scans. /ahl pace explains it.")
  end
  -- Once, after updating to 0.9.7: the two things players asked for first.
  if not db.intro097 then
    db.intro097 = true
    say("0.9.7: the watchlist can alert when an item appears on the auction house (/ahl watch appears [item]), and item tooltips can show prices only while Shift is held (an option in /ahl).")
  end
  -- Once, after updating to 0.9.9: RP PvP realms price on their own market from now on.
  if not db.intro099 then
    db.intro099 = true
    local market = NS.Market()
    if market:find("^forever/rppvp/") then
      say("0.9.9: RP PvP is its own market now. Prices here come from RP PvP scans only; the first ones fill in as players scan.")
    end
  end
  -- Once, after updating to 0.10.0: what changed in the tooltip, and where the rest is.
  if not db.intro0100 then
    db.intro0100 = true
    say("0.10.0: item tooltips are compact until you hold Shift, which adds the sales pace, craft-or-buy, the other faction's price and the cheapest market. Bag slots carry dots, the posting panel plans quantities, and your watchlist follows your account. Every one of these is a switch in /ahl options.")
  end
  -- Once, after updating to 0.11.0: the ledger and the undercut check.
  if not db.intro0110 then
    db.intro0110 = true
    say("0.11.0: the Ledger tab (/ahl ledger) keeps what you post, sell and buy, from the auction house and its mail, and when your auctions list loads the addon says which of them are undercut.")
  end
  -- Once, after updating to 0.12.0: the players you see seed the PvP ladder.
  if not db.intro0120 then
    db.intro0120 = true
    NS.Print("0.12.0: the names of players you see (target, mouseover, scoreboards, guild, /who) now seed the PvP ladder on ahledger.com, which reads kills and ranks from Blizzard's own character profiles. Names only; /ahl set sightings off turns it off.")
  end
  -- Once, after updating to 0.13.0: PvP ranks on tooltips, and your own Rank Points.
  if not db.intro0130 and NS.IsForeverClient and NS.IsForeverClient() then
    db.intro0130 = true
    if quiet then
      -- Scanner only has the PvP tooltip off; what is collected is still said.
      NS.Print("0.13.0: with Contribute on, your own Rank Points go to your character page on ahledger.com to show how far the next rank is. A switch in /ahl options; turning it off deletes what was noted.")
    else
      NS.Print("0.13.0: mouse over a player to see their PvP rank and kills from the ladder (AHledger sync downloads it for your region), and with Contribute on, your own Rank Points go to your character page on ahledger.com to show how far the next rank is. Both are switches in /ahl options; turning Rank Points off deletes what was noted.")
    end
  end
  -- Once, after updating to 0.16.0: your own talents go to the build library.
  if not db.intro0160 and NS.IsForeverClient and NS.IsForeverClient() then
    db.intro0160 = true
    NS.Print("0.16.0: with Contribute on, the talents your own characters have taken go to the build library on ahledger.com, which lists the builds players run. Talents, class and level only, no character name. A switch in /ahl options; turning it off deletes what was noted.")
  end
  -- Once, in the two weeks after launch (Site.lua; off with siteLinks).
  local launch = NS.LaunchNudge and NS.LaunchNudge(db, time and time() or nil)
  if launch then NS.Print(launch) end
end
