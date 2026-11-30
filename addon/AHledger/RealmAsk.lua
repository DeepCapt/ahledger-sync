--[[
  The realm question (0.15.2). Since client build 1.60.1.71037 the game does not tell addons
  the realm, so nothing says which auction house a character uses until the player says
  (/ahl realm) or the site's realm table knows the character's server number. Up to 0.15.1 the
  question was one long chat line at login, which is easy to miss; a scan taken before it was
  answered is kept but cannot be sent.

  This is the same question as a small dialog with one button per kind of realm. It opens only
  when NS.MarketUnknownText() has something to say, which is never while the game names the
  realm, the realm table lists it, or the player has answered. It waits until the loading
  screen and any cinematic are over, never opens in combat, and stands back while the scanner
  only dialog is up. At login it is shown at most ASK_LOGINS times for a server number; after
  a scan that cannot be sent it asks each time, because that is when the answer is needed.

  AHledger's own frame, not StaticPopupDialogs: no list of ours goes to Blizzard. Closing it
  with the X answers nothing; /ahl realm still works.
]]
local _, NS = ...
local UI = NS.UI

local ASK_LOGINS = 3

-- Label on the button; the value NS.SetRealmRuleset takes.
local CHOICES = {
  { "normal", "Normal (PvE)" },
  { "pvp", "PvP" },
  { "rp", "RP" },
  { "rppvp", "RP PvP" },
  { "hardcore", "Hardcore" },
}

local dialog
local entered = false
local wanted = false
-- True when the pending ask came from a login: it counts toward ASK_LOGINS once it is shown.
local fromLogin = false
local retries = 0
local show

local function answer(value, label)
  if dialog then dialog:Hide() end
  local ok, marked = NS.SetRealmRuleset(value)
  if not ok then
    NS.Print("the game has not named this character yet; type /ahl realm " .. value .. " in a moment.")
    return
  end
  NS.Print(string.format("this character's realm is set to %s.%s%s If that was the wrong one, type /ahl realm and the right kind (/ahl realm pvp).",
    label,
    NS.Setting("market") ~= "" and " Prices still follow your pinned market; /ahl market detect goes back to this realm's." or "",
    (marked or 0) > 0 and string.format(" %d saved scan(s) are marked to match: type /reload and AHledger sync 0.2.33 or newer sends them.", marked) or ""))
  if NS.PersistSave then pcall(NS.PersistSave, true) end
end

local function build()
  local f = CreateFrame("Frame", "AHledgerRealmDialog", UIParent, "BackdropTemplate")
  if f.SetBackdrop then
    f:SetBackdrop({
      bgFile = "Interface/DialogFrame/UI-DialogBox-Background-Dark",
      edgeFile = "Interface/DialogFrame/UI-DialogBox-Border",
      tile = true, tileSize = 32, edgeSize = 16,
      insets = { left = 4, right = 4, top = 4, bottom = 4 },
    })
  end
  f:SetSize(440, 210)
  f:SetPoint("CENTER", 0, 120)
  -- Above the AHledger window and copy box, which sit in DIALOG.
  f:SetFrameStrata("FULLSCREEN_DIALOG")
  f:SetToplevel(true)
  f:EnableMouse(true)
  f:SetClampedToScreen(true)
  f:SetMovable(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", function(self) self:StartMoving() end)
  f:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
  f:Hide()
  f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  f.title:SetPoint("TOPLEFT", 18, -16)
  f.title:SetText("AHledger: which kind of realm is this?")
  f.body = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  f.body:SetPoint("TOPLEFT", 18, -40)
  f.body:SetWidth(404)
  f.body:SetJustifyH("LEFT")
  f.body:SetText("The game no longer tells addons which realm a character is on, so AHledger cannot tell which auction house this character uses.\n\nPick the kind of realm this character is on. One answer covers every character on this realm. Until then scans are kept but not sent, and prices are the Normal realm's unless you pinned a market.\n\nA PvE realm is Normal.")
  f.buttons = {}
  -- Three on the upper row, two on the lower, centred.
  local spots = { { -136, 46 }, { 0, 46 }, { 136, 46 }, { -68, 18 }, { 68, 18 } }
  for i, c in ipairs(CHOICES) do
    local value, label = c[1], c[2]
    local b = UI.Button(f, label, 128, function() answer(value, label) end)
    b:SetPoint("BOTTOM", f, "BOTTOM", spots[i][1], spots[i][2])
    f.buttons[value] = b
  end
  -- The X closes it without an answer. Not in UISpecialFrames: an Esc meant for the auction
  -- house, the bags or another window must not close a question the player has not read.
  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", -2, -2)
  return f
end

local function busy()
  if InCombatLockdown and InCombatLockdown() then return true end
  local cine = rawget(_G, "CinematicFrame")
  if type(cine) == "table" and cine.IsShown and cine:IsShown() then return true end
  local movie = rawget(_G, "MovieFrame")
  if type(movie) == "table" and movie.IsShown and movie:IsShown() then return true end
  return false
end

-- The scanner only dialog asks first; this one comes back once it is answered.
local function otherDialogUp()
  local other = rawget(_G, "AHledgerScannerOnlyDialog")
  return type(other) == "table" and other.IsShown and other:IsShown() and true or false
end

show = function()
  -- Answered another way meanwhile (/ahl realm): nothing left to ask, and nothing left open.
  if not NS.MarketUnknownText or not NS.MarketUnknownText() then
    wanted = false
    if dialog and dialog:IsShown() then dialog:Hide() end
    return
  end
  if not wanted or not entered then return end
  -- Combat and cinematics end with an event (below); another dialog does not, so look again.
  if busy() then return end
  if otherDialogUp() then
    retries = retries + 1
    if retries <= 60 and C_Timer and C_Timer.After then C_Timer.After(5, function() show() end) end
    return
  end
  wanted = false
  retries = 0
  if fromLogin then
    -- Counted here, when the player actually sees it, not when it was first wanted.
    fromLogin = false
    local realms = type(AHledgerDB) == "table" and type(AHledgerDB.realms) == "table" and AHledgerDB.realms or nil
    local server = NS.ServerId and NS.ServerId() or nil
    if realms and server then
      if type(realms.asked) ~= "table" then realms.asked = {} end
      realms.asked[server] = (tonumber(realms.asked[server]) or 0) + 1
    end
  end
  dialog = dialog or build()
  dialog:Show()
  dialog:Raise()
  local h = tonumber(dialog.body.GetStringHeight and dialog.body:GetStringHeight()) or 0
  dialog:SetHeight(math.max(210, 40 + h + 16 + 22 + 6 + 22 + 18))
end

-- Asks, now or once the loading screen, a cinematic or combat is over. `why` is "login" or
-- "scan". Nothing happens when the realm type is already known.
function NS.AskRealm(why)
  if not NS.MarketUnknownText or not NS.MarketUnknownText() then return false end
  if why == "login" then
    local realms = type(AHledgerDB) == "table" and type(AHledgerDB.realms) == "table" and AHledgerDB.realms or nil
    local server = NS.ServerId and NS.ServerId() or nil
    local n = realms and server and type(realms.asked) == "table" and tonumber(realms.asked[server]) or 0
    if n >= ASK_LOGINS then return false end
    fromLogin = true
  else
    fromLogin = false
  end
  wanted = true
  retries = 0
  show()
  return true
end

-- Looks again: closes the question when it has been answered in chat.
function NS.RealmAskRefresh() show() end

-- True while the question is on screen (the harness and /ahl status read it).
function NS.RealmAskShown()
  return dialog ~= nil and dialog:IsShown() and true or false
end

local events = CreateFrame("Frame", "AHledgerRealmAskFrame")
-- The first loading screen's end is the moment, as for the scanner only dialog, and a little
-- after it: that dialog asks first, and the login chat lines are read first.
-- LOADING_SCREEN_DISABLED is missing on some clients, so PLAYER_ENTERING_WORLD stands in
-- there, and also starts a longer fallback in case the loading event never comes.
local okLoading, regResult = pcall(events.RegisterEvent, events, "LOADING_SCREEN_DISABLED")
local haveLoadingEvent = okLoading and regResult ~= false
events:RegisterEvent("PLAYER_ENTERING_WORLD")
events:RegisterEvent("PLAYER_REGEN_ENABLED")
for _, e in ipairs({ "CINEMATIC_STOP", "STOP_MOVIE" }) do pcall(events.RegisterEvent, events, e) end

local function later(seconds, fn)
  if C_Timer and C_Timer.After then C_Timer.After(seconds, fn) else fn() end
end

local seenWorld = false
local loginAsk = false
local function enter()
  if entered then return end
  entered = true
  if loginAsk then pcall(NS.AskRealm, "login") end
  show()
end

events:SetScript("OnEvent", function(_, event, isInitialLogin)
  if event == "PLAYER_ENTERING_WORLD" then
    if seenWorld then return end
    seenWorld = true
    -- A /reload (Save and upload) is not a login: the question was asked this session
    -- already, or will be by the next scan. Only a client that says so counts as a login.
    loginAsk = isInitialLogin == true
    later(haveLoadingEvent and 20 or 8, enter)
  elseif event == "LOADING_SCREEN_DISABLED" then
    if seenWorld then later(6, enter) end
  elseif event == "PLAYER_REGEN_ENABLED" then
    show()
  else
    -- The cinematic's own frame hides a moment after its event.
    later(1, show)
  end
end)
