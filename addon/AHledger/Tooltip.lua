--[[
  Tooltip lines. Every item tooltip (bags, bank, auction house, chat links, quest rewards,
  crafting windows) gains AHledger lines from the price table for the current market:

    AHledger · PvP Horde (US)          scanned 35 min ago
    Median 12g 34s   123 listed   lowest 11g 20s
    Vendor 5s 20c  ·  Disenchant ~1g 10s

  Uses TooltipDataProcessor where the client has it (Classic Era 1.15+ and Forever), and the
  OnTooltipSetItem script on older clients.
]]
local _, NS = ...
-- Modern clients (Forever runs the Mainline UI) moved item info under C_Item.
local GetItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

local GREY = "|cff9d9d9d"
local WHITE = "|cffededf2"
local UP = "|cff3ddc6a"
local DOWN = "|cffff4d4d"
local R = "|r"

local function pct(cur, prev)
  if not cur or not prev or prev == 0 then return nil end
  return (cur - prev) / prev * 100
end

-- The header's right side: when the prices were scanned, and by whom when it was the player
-- (0.13.1: "scanned 2 h ago" read as the age of the house, "2 h old" as something broken).
local function ageText(ctx)
  -- Grey while the prices are under a day old, amber from a day, red from three (0.16.2).
  if ctx.ageText then return NS.PriceAgeColour(ctx.ageSeconds) .. ctx.ageText .. R end
  local s = ctx.age
  if not s then return "" end
  local when
  if s < 60 then when = "just now"
  elseif s < 3600 then when = string.format("%d min ago", math.floor(s / 60))
  elseif s < 86400 then when = string.format("%d h ago", math.floor(s / 3600))
  else when = string.format("%d d ago", math.floor(s / 86400)) end
  return NS.PriceAgeColour(s) .. (ctx.ownScan and "your scan " or "scanned ") .. when .. R
end

-- The compact block (option tooltipCompact): the market and the numbers on one line, then the
-- verdict, "Auction it" or "Vendor it", from the same rule the bag appraisal uses. Pure.
--
--   AHledger · PvP Horde          4g   +81%   3 listed
--   Auction it   vendor pays 55s 68c
-- Buy from a vendor (0.14.1): a vendor is known to sell it for gold for less than a buyer
-- would pay on the house (the lowest listing, or the median without one), so a reagent such as
-- Leaded Vial reads as a vendor buy. Only for items the house prices: vendor food and water
-- nobody lists would get the line on every tooltip. In the compact block too. Pure.
local function cheaperLine(ctx)
  local row = ctx.row
  local buyAt = row and (tonumber(row.min) or row.median) or nil
  if ctx.setting("tooltipVendor") and ctx.vendorSells and ctx.vendorSells > 0 and buyAt and ctx.vendorSells < buyAt then
    return UP .. "Buy from a vendor" .. R .. GREY .. ": " .. R .. WHITE .. NS.Gold(ctx.vendorSells) .. R
  end
  return nil
end

local function compactBlock(ctx)
  local out = {}
  local label = ctx.marketLabel and ("AHledger · " .. ctx.marketLabel) or "AHledger"
  local row = ctx.row
  if row then
    local parts = { WHITE .. NS.Gold(row.median) .. R }
    -- Lead with the lowest (0.14.1, option tooltipLeadLowest): the price a buyer pays now, then
    -- the median it is judged against, both labelled since neither is the usual bare number.
    local low = NS.TooltipLowest(row, ctx.setting)
    if low and low == row.median then
      parts = { GREY .. "lowest and median " .. R .. WHITE .. NS.Gold(low) .. R }
    elseif low then
      parts = { GREY .. "lowest " .. R .. WHITE .. NS.Gold(low) .. R, GREY .. "median " .. R .. WHITE .. NS.Gold(row.median) .. R }
    elseif ctx.setting("tooltipMin") and tonumber(row.min) and row.min < row.median then
      -- The lowest beside the median in the short block too: it is the price a buyer pays.
      parts[#parts + 1] = GREY .. "lowest " .. R .. WHITE .. NS.Gold(row.min) .. R
    end
    if ctx.setting("tooltipChange") then
      local change = pct(row.median, row.m7)
      if change and math.abs(change) >= 0.5 then
        parts[#parts + 1] = string.format("%s%s%.0f%%%s", change >= 0 and UP or DOWN, change >= 0 and "+" or "-", math.abs(change), R)
      end
    end
    if ctx.setting("tooltipQuantity") and row.qty and row.qty > 0 then
      parts[#parts + 1] = string.format("%s%d listed%s", GREY, row.qty, R)
    end
    out[#out + 1] = { "double", "|cffff9d2f" .. label .. "|r", table.concat(parts, "   ") }
  elseif ctx.hasTable then
    out[#out + 1] = { "double", "|cffff9d2f" .. label .. "|r", GREY .. "not listed" .. R }
  else
    out[#out + 1] = { "double", "|cffff9d2fAHledger|r", GREY .. "no price table (/ahl import)" .. R }
  end
  local vendor = ctx.vendor and ctx.vendor > 0 and ctx.vendor or nil
  local verdict = NS.SellVerdict and NS.SellVerdict(row and row.median, vendor) or nil
  -- The sell pace rides on the verdict line: "Auction it · sells fast".
  local pace = ctx.setting("tooltipPace") and NS.Pace(row) or nil
  local paced = pace and (GREY .. " · " .. R .. NS.PaceColour(pace.tier) .. NS.PacePhrase(pace.tier) .. R) or ""
  -- A house with no estimates at all says so (0.14.5), rather than leaving the pace out unseen;
  -- short, and only where selling on the AH is the advice. /ahl pace and the full block explain.
  if row and not pace and ctx.paceMissing and ctx.setting("tooltipPace") and (verdict == "auction" or verdict == "either") then
    paced = GREY .. " · " .. NS.PACE_MISSING_SHORT .. R
  end
  if verdict == "auction" then
    out[#out + 1] = { "line", UP .. "Auction it" .. R .. paced .. (vendor and (GREY .. "   vendor pays " .. NS.Gold(vendor) .. R) or "") }
  elseif verdict == "vendor" then
    out[#out + 1] = { "line", "|cffffd23fVendor it|r" .. paced .. GREY .. "   pays " .. NS.Gold(vendor) .. R }
  elseif verdict == "either" then
    out[#out + 1] = { "line", GREY .. "Either: the vendor pays " .. NS.Gold(vendor) .. ", about the median" .. R .. paced }
  elseif pace then
    out[#out + 1] = { "line", NS.PaceColour(pace.tier) .. NS.PaceText(pace) .. R }
  end
  local cheaper = cheaperLine(ctx)
  if cheaper then out[#out + 1] = { "line", cheaper } end
  if ctx.setting("tooltipBags") and ctx.owned then out[#out + 1] = { "line", GREY .. ctx.owned .. R } end
  -- The short block leaves the age out while prices are fresh. From a day old it says so
  -- (0.16.2): "scanned 3 d ago", or the starting prices by name.
  local old = ctx.ageSeconds or ctx.age
  if (row or ctx.hasTable) and old and old >= NS.SEED_OLD then out[#out + 1] = { "line", ageText(ctx) } end
  if ctx.shiftHint then out[#out + 1] = { "line", GREY .. "Hold Shift for the full block" .. R } end
  return out
end

-- The other-market lines for the full block (option tooltipMarkets): the other faction's median
-- with how it compares, and the cheapest house in the region when it beats this one. `cross` is
-- NS.CrossMarket's answer, `here` this market's row. Pure.
function NS.MarketLines(cross, here)
  local out = {}
  if type(cross) ~= "table" then return out end
  if cross.other and cross.other.row and cross.other.row.median then
    local o = cross.other.row
    local rel = ""
    if here and here.median and here.median > 0 then
      local p = (o.median - here.median) / here.median * 100
      if p <= -5 then rel = string.format(", %.0f%% less", -p)
      elseif p >= 5 then rel = string.format(", %.0f%% more", p)
      else rel = ", about the same" end
    end
    out[#out + 1] = GREY .. "Other faction: " .. R .. NS.Gold(o.median) .. GREY .. " on " .. NS.MarketLabel(cross.other.market) .. rel .. R
  end
  if cross.cheapest and cross.cheapest.row and cross.cheapest.row.median then
    local c = cross.cheapest.row
    out[#out + 1] = GREY .. "Cheapest in region: " .. R .. NS.Gold(c.median) .. GREY .. " on " .. NS.MarketLabel(cross.cheapest.market) .. string.format(", %d listed", c.qty or 0) .. R
  end
  return out
end

-- Whether the compact block is the one to draw right now: the compact option, or the Shift-for-
-- more option (0.10.0) while Shift is up. Pure apart from the key state.
function NS.TooltipCompactNow()
  if NS.Setting("tooltipCompact") then return true end
  if NS.Setting("tooltipShiftMore") then return not ((IsShiftKeyDown and IsShiftKeyDown()) and true or false) end
  return false
end

-- The lines of the block, as {kind, left, right}: kind "double" for the header, "line" for the
-- rest. Pure, so the harness can read the words. Every optional part keeps its own switch.
--
--   AHledger · PvP Horde                    scanned 2 h ago
--   Median 4g   3 listed   lowest 3g 97s
--   7 days: up 81% from 2g 21s
--   Steady: ~2 a day, 2 days of stock
--   Vendor pays 55s 68c   Disenchant ~70s 83c
function NS.TooltipBlock(ctx)
  if ctx.seed or ctx.seedDate then
    -- The starting prices say what they are: "starting prices from Oct 1", and from a day on
    -- "starting prices, 5 days old".
    ctx.seed = true
    ctx.age = nil
    ctx.ageText = NS.StartingShort(ctx.seedDate, ctx.seedAge)
    ctx.ageSeconds = ctx.seedAge
  end
  if ctx.compact then return compactBlock(ctx) end
  local out = {}
  local label = ctx.marketLabel and ("AHledger · " .. ctx.marketLabel) or "AHledger"
  local row = ctx.row
  if row then
    out[#out + 1] = { "double", "|cffff9d2f" .. label .. "|r", ageText(ctx) }
    local price
    local low = NS.TooltipLowest(row, ctx.setting)
    if low and low == row.median then
      price = { string.format("%sLowest and median %s%s", WHITE, NS.Gold(low), R) }
    elseif low then
      price = { string.format("%sLowest %s%s", WHITE, NS.Gold(low), R), string.format("%smedian %s%s%s%s", GREY, R, WHITE, NS.Gold(row.median), R) }
    else
      price = { string.format("%sMedian %s%s", WHITE, NS.Gold(row.median), R) }
    end
    if ctx.setting("tooltipQuantity") and row.qty and row.qty > 0 then
      price[#price + 1] = string.format("%s%d listed%s", GREY, row.qty, R)
    end
    -- The lowest buyout, in white since 0.14.1: it is the price a buyer pays, and grey read as a
    -- footnote. Left out when it equals the median, and when it already leads the line.
    if not low and ctx.setting("tooltipMin") and row.min and row.min ~= row.median then
      price[#price + 1] = string.format("%slowest %s%s%s%s", GREY, R, WHITE, NS.Gold(row.min), R)
    end
    out[#out + 1] = { "line", table.concat(price, "   ") }
    if ctx.setting("tooltipChange") then
      local change = pct(row.median, row.m7)
      if change and math.abs(change) >= 0.5 then
        local tone = change >= 0 and UP or DOWN
        out[#out + 1] = { "line", string.format("%s7 days: %s %.0f%% from %s%s", tone, change >= 0 and "up" or "down", math.abs(change), NS.Gold(row.m7), R) }
      elseif change then
        out[#out + 1] = { "line", GREY .. "7 days: unchanged" .. R }
      end
    end
    -- Sell pace: "Sells fast: ~36,000 a day, under a day of stock".
    local pace = ctx.setting("tooltipPace") and NS.Pace(row) or nil
    if pace then
      out[#out + 1] = { "line", NS.PaceColour(pace.tier) .. NS.PaceText(pace) .. R }
    elseif ctx.paceMissing and ctx.setting("tooltipPace") then
      out[#out + 1] = { "line", GREY .. NS.PaceMissingText(ctx.seed == true) .. R }
    end
  elseif ctx.hasTable then
    out[#out + 1] = { "double", "|cffff9d2f" .. label .. "|r", ageText(ctx) }
    out[#out + 1] = { "line", GREY .. "Not listed on " .. (ctx.marketLabel or "this market") .. R }
  else
    out[#out + 1] = { "double", "|cffff9d2fAHledger|r", GREY .. "no price table (/ahl import)" .. R }
  end
  -- Craft or buy (0.10.0): the remembered recipe's reagent cost against the median.
  -- Wrapped: with a profession, unpriced reagents and vendor ones it runs past a tooltip's width.
  if ctx.craft then out[#out + 1] = { "wrap", ctx.craft } end
  local cheaper = cheaperLine(ctx)
  if cheaper then out[#out + 1] = { "line", cheaper } end
  -- The other faction and the cheapest house in the region (0.10.0).
  for _, l in ipairs(ctx.markets or {}) do out[#out + 1] = { "line", l } end
  local tail = {}
  if ctx.setting("tooltipVendor") and ctx.vendor and ctx.vendor > 0 then
    tail[#tail + 1] = "Vendor pays " .. NS.Gold(ctx.vendor)
  end

  if ctx.setting("tooltipDisenchant") and ctx.disenchant then
    tail[#tail + 1] = "Disenchant ~" .. NS.Gold(ctx.disenchant)
  end
  if ctx.setting("tooltipBags") and ctx.owned then tail[#tail + 1] = ctx.owned end
  if #tail > 0 then out[#out + 1] = { "line", GREY .. table.concat(tail, "   ") .. R } end
  return out
end

-- The lowest buyout to lead the price line with, or nil: only with the option on, and only when
-- the row has one. Pure.
function NS.TooltipLowest(row, setting)
  if not row or not setting or not setting("tooltipLeadLowest") then return nil end
  local low = tonumber(row.min)
  if not low or low <= 0 or not row.median then return nil end
  return low
end

-- Whether the block goes on tooltips right now: the option is on, and when the Shift-only
-- option is on as well, Shift is held. Pure apart from the key state.
function NS.TooltipWanted()
  if not NS.Setting("tooltip") then return false end
  if NS.Setting("tooltipShift") then return (IsShiftKeyDown and IsShiftKeyDown()) and true or false end
  return true
end

local function addLines(tooltip, itemID, link)
  if not itemID or not NS.TooltipWanted() then return end
  -- One block per tooltip: the retail-style processor can fire twice for the same item.
  if tooltip.AHledgerItem == itemID and tooltip.AHledgerStamp == GetTime() then return end
  tooltip.AHledgerItem = itemID
  tooltip.AHledgerStamp = GetTime()

  local market = NS.Market()
  local row, t = NS.Price(itemID, market)
  -- Lowest, median and listed from the player's own scan, newer than the table (0.13.1).
  local own = NS.OwnScanInUse and NS.OwnScanInUse(market) or false
  local vendor = select(11, GetItemInfo(link or itemID))
  local de = (NS.Setting("tooltipDisenchant") and NS.DisenchantValue) and NS.DisenchantValue(link or itemID, market) or nil
  local owned = (NS.Setting("tooltipBags") and NS.BagLine) and NS.BagLine(itemID, row) or nil
  local compact = NS.TooltipCompactNow()
  -- The full block's extra lines: what crafting it would cost, and the other markets.
  local craft = (not compact and NS.Setting("tooltipCraft") and NS.CraftCost) and NS.CraftLine(NS.CraftCost(itemID, market), row and row.median) or nil
  local markets = (not compact and NS.Setting("tooltipMarkets") and NS.CrossMarket) and NS.MarketLines(NS.CrossMarket(itemID, market), row) or nil

  tooltip:AddLine(" ")
  for _, l in ipairs(NS.TooltipBlock({
    row = row, hasTable = t ~= nil or own, marketLabel = NS.MarketLabel(market), age = NS.TableAge(market),
    ownScan = own,
    vendor = vendor, disenchant = de, owned = owned, setting = NS.Setting,
    vendorSells = NS.VendorPrice and (NS.VendorPrice(itemID)) or nil,
    compact = compact, craft = craft, markets = markets,
    shiftHint = compact and NS.Setting("tooltipShiftMore") and not NS.Setting("tooltipCompact") and true or false,
    -- On the starting prices: their date and age, read from the table already in hand.
    seed = (t and t.seed and not own) and true or false,
    seedDate = (t and t.seed and not own) and NS.TableDate(market) or nil,
    seedAge = (t and t.seed and not own and (t.updated or 0) > 0) and math.max(0, NS.Now() - t.updated) or nil,
    -- The table NS.Price already found, so a hover looks it up once (NS.MarketPaced, inlined).
    paceMissing = t ~= nil and (t.paced or 0) == 0,
  })) do
    if l[1] == "double" then
      tooltip:AddDoubleLine(l[2], l[3])
    elseif l[1] == "wrap" then
      tooltip:AddLine(l[2], nil, nil, nil, true)
    else
      tooltip:AddLine(l[2])
    end
  end
  local listLine = NS.Setting("tooltipLists") and NS.ListLine and NS.ListLine(itemID) or nil
  if listLine then tooltip:AddLine("|cff66bbff" .. listLine .. "|r") end
  tooltip:Show()
end

local function onTooltipSetItem(tooltip)
  if tooltip:IsForbidden() or not tooltip.GetItem then return end
  local _, link = tooltip:GetItem()
  local itemID = NS.ItemIdFromLink(link)
  if itemID then addLines(tooltip, itemID, link) end
end

-- With the Shift-only or the Shift-for-more option on, pressing or releasing Shift over an item
-- redraws the tooltip so the block appears, grows or goes at once, instead of on the next hover.
-- The tooltip is set again from what it shows, and the stamp is cleared so the block is added
-- again.
local function onModifierChanged(_, _, key)
  if key ~= "LSHIFT" and key ~= "RSHIFT" then return end
  if not NS.Setting("tooltip") then return end
  if not NS.Setting("tooltipShift") and not (NS.Setting("tooltipShiftMore") and not NS.Setting("tooltipCompact")) then return end
  local tip = GameTooltip
  if not tip or tip:IsForbidden() or not tip:IsShown() or not tip.GetOwner then return end
  local owner = tip:GetOwner()
  if not owner then return end
  NS.RedrawTooltip(tip, owner)
end

-- Draws the owner's tooltip again. A protected frame (an action button, a bag slot) must never
-- have its own OnEnter run from addon code: everything that handler touches would be tainted,
-- and the game blocked ActionButton:SetAttribute() on the next click (0.10.0). For those the
-- tooltip is set directly, from what the frame says it shows; anything else gets its OnEnter.
-- Returns true when something was redrawn. Pure apart from the frames, for the harness.
function NS.RedrawTooltip(tip, owner)
  local protected = owner.IsProtected and owner:IsProtected()
  if protected then
    local action = owner.action or (owner.GetAttribute and owner:GetAttribute("action"))
    local slot = owner.GetID and owner:GetID()
    local bag = owner.GetBagID and owner:GetBagID()
    if not bag and owner.GetParent and owner:GetParent() and owner:GetParent().GetID then bag = owner:GetParent():GetID() end
    if type(action) == "number" and tip.SetAction then
      tip.AHledgerStamp = nil
      tip:Hide()
      tip:SetOwner(owner, "ANCHOR_RIGHT")
      tip:SetAction(action)
      return true
    end
    if type(bag) == "number" and type(slot) == "number" and tip.SetBagItem then
      tip.AHledgerStamp = nil
      tip:Hide()
      tip:SetOwner(owner, "ANCHOR_RIGHT")
      tip:SetBagItem(bag, slot)
      return true
    end
    return false
  end
  -- 0.14.6: never the owner's own OnEnter. Run from here it runs as this addon's code, and
  -- whatever the game's frame wrote in it was then counted as ours: buying a bank tab after
  -- Shift over the bank's buttons was blocked (PurchaseBankTab). An item tooltip is set again
  -- from its link, which only the tooltip itself handles; anything else is left as it is.
  if not tip.GetItem or not tip.SetHyperlink then return false end
  local _, link = tip:GetItem()
  if type(link) ~= "string" or not link:find("|Hitem:", 1, true) then return false end
  tip.AHledgerStamp = nil
  tip:SetHyperlink(link)
  return true
end

function NS.InitTooltip()
  if CreateFrame then
    local f = CreateFrame("Frame", "AHledgerTooltipModifierFrame")
    f:RegisterEvent("MODIFIER_STATE_CHANGED")
    f:SetScript("OnEvent", function(...) pcall(onModifierChanged, ...) end)
  end
  if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType then
    TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tooltip, data)
      if tooltip:IsForbidden() then return end
      if tooltip ~= GameTooltip and tooltip ~= ItemRefTooltip and tooltip ~= ShoppingTooltip1 and tooltip ~= ShoppingTooltip2 then
        return
      end
      -- Comparison tooltips on modern clients have no GetItem; the data block carries the id,
      -- and the link comes from the item guid when the tooltip cannot say.
      local itemID = data and data.id
      local link = nil
      if tooltip.GetItem then
        local _, l = tooltip:GetItem()
        link = l
      end
      if not link and data and data.guid and C_Item and C_Item.GetItemLinkByGUID then
        link = C_Item.GetItemLinkByGUID(data.guid)
      end
      if not itemID then itemID = NS.ItemIdFromLink(link) end
      if itemID then addLines(tooltip, itemID, link) end
    end)
    return
  end
  for _, name in ipairs({ "GameTooltip", "ItemRefTooltip", "ShoppingTooltip1", "ShoppingTooltip2" }) do
    local tip = _G[name]
    if tip and tip.HookScript then tip:HookScript("OnTooltipSetItem", onTooltipSetItem) end
  end
end
