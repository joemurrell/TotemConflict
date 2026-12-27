-- TotemConflict (WoW Forever, interface 16001)
-- Warns shamans when Flametongue Totem and Windfury Totem collide.
-- Windfury Totem and Flametongue Totem exclude each other; the last one placed wins.
--   Cast   - you are about to cast Flametongue while Windfury is already active
--   Own    - both of YOUR totems are down (Flametongue is overriding Windfury)
--   Swap   - you had the Windfury buff and it was replaced by Flametongue

local ADDON_NAME = "TotemConflict"
local ICON_FALLBACK = "Interface\\AddOns\\TotemConflict\\TotemConflictIcon.tga"

-- Addon Compartment tooltip (also used by non-shamans, so defined before the class check)
function TotemConflict_OnCompartmentEnter(_, anchor)
    GameTooltip:SetOwner(anchor, "ANCHOR_LEFT")
    GameTooltip:SetText("Totem Conflict")
    GameTooltip:AddLine("Left-click: open options", 1, 1, 1)
    GameTooltip:AddLine("Right-click: test alert", 1, 1, 1)
    GameTooltip:Show()
end
function TotemConflict_OnCompartmentLeave() GameTooltip:Hide() end
function TotemConflict_OnCompartmentClick()
    print("|cff33ff99Totem Conflict|r is only active on Shaman characters.")
end

local _, class = UnitClass("player")
if class ~= "SHAMAN" then return end

local FIRE_SLOT, AIR_SLOT = 1, 4
local WF_ENGLISH, FT_ENGLISH = "Windfury Totem", "Flametongue Totem"
local WF_RANK1_ID, FT_RANK1_ID = 8512, 8227
local TOTEM_DURATION = 120
local DB_VERSION = 2

local SOUNDS = {
    { "Raid Warning", 8959 },
    { "Ready Check",  8960 },
    { "Alarm Clock",  12867 },
    { "Player Invite", 880 },
    { "Whisper Ping", 3081 },
}
local SCOPES = {
    { "any",      "Everywhere" },
    { "group",    "Only in a group" },
    { "instance", "Only in dungeons/raids" },
}

local DEFAULTS = {
    enabled    = true,
    screen     = true,
    sound      = true,
    soundIndex = 1,
    duration   = 5,
    scope      = "any",
    icons      = true,
    trigCast   = true,
    trigOwn    = true,
    trigSwap   = true,
    chatSay    = false,
    chatParty  = false,
    chatRaid   = false,
    whisper    = false,
    whisperMsg = "Hi! Your Flametongue Totem just replaced the Windfury Totem. "
        .. "Could you keep Windfury up for the melee? Thanks!",
}

-- Saved-settings migrations. Each function upgrades a table saved by the
-- previous version; add a new entry (and bump DB_VERSION) when options change shape.
local MIGRATIONS = {
    [2] = function(saved)
        -- v1 (first releases) had no version field and a single "sound" flag.
        -- Everything new gets its default from DEFAULTS, nothing to convert.
        saved.sound = saved.sound ~= false
    end,
}

local db
local settingsCategory
local WF_NAME, FT_NAME = WF_ENGLISH, FT_ENGLISH
local lastAlert, lastChat, prevWF = 0, 0, false
local cast = {}          -- [slot] = { name, t }  fallback when totem data is hidden
local recentFT           -- { name, t } other players' Flametongue casts
local lastWhisper = {}   -- [name] = time

---------------------------------------------------------------- helpers
local function spellName(id)
    if C_Spell and C_Spell.GetSpellName then
        local n = C_Spell.GetSpellName(id)
        if n then return n end
    end
    if GetSpellInfo then
        local ok, n = pcall(GetSpellInfo, id)
        if ok and type(n) == "string" then return n end
    end
end

local function spellIcon(id)
    if C_Spell and C_Spell.GetSpellTexture then
        local ok, tex = pcall(C_Spell.GetSpellTexture, id)
        if ok and tex then return tex end
    end
    return ICON_FALLBACK
end

local function isWF(name) return name == WF_NAME or name == WF_ENGLISH end
local function isFT(name) return name == FT_NAME or name == FT_ENGLISH end

-- Combat restrictions can make aura/totem fields "secret"; every read is
-- pcall-wrapped so a restricted value is treated as "unknown", not an error.
local function findAura(unit, matcher)
    if not UnitExists(unit) then return nil end
    for i = 1, 40 do
        local okGet, data = pcall(C_UnitAuras.GetAuraDataByIndex, unit, i, "HELPFUL")
        if not okGet or not data then return nil end
        local okCmp, hit = pcall(function() return matcher(data.name) end)
        if okCmp and hit then return data end
    end
    return nil
end

local function hasAura(unit, matcher) return findAura(unit, matcher) ~= nil end

local function anyGroupHas(matcher)
    if hasAura("player", matcher) then return true end
    if IsInRaid() then
        for i = 1, GetNumGroupMembers() do
            if hasAura("raid" .. i, matcher) then return true end
        end
    elseif IsInGroup() then
        for i = 1, GetNumGroupMembers() - 1 do
            if hasAura("party" .. i, matcher) then return true end
        end
    end
    return false
end

local function ownTotemName(slot)
    local ok, name, known = pcall(function()
        local have, n = GetTotemInfo(slot)
        if issecretvalue and (issecretvalue(have) or issecretvalue(n)) then
            return nil, false
        end
        if have then return n, true end
        return nil, true
    end)
    if ok and known then return name end
    local c = cast[slot]
    if c and GetTime() - c.t < TOTEM_DURATION then return c.name end
end

local function scopeOK()
    if db.scope == "group" then return IsInGroup() end
    if db.scope == "instance" then return (IsInInstance()) and true or false end
    return true
end

---------------------------------------------------------------- alert frame
local frame = CreateFrame("Frame", "TotemConflictAlert", UIParent)
frame:SetSize(620, 64)
frame:SetFrameStrata("FULLSCREEN_DIALOG")
frame:SetClampedToScreen(true)
frame:RegisterForDrag("LeftButton")
frame:Hide()

frame.bg = frame:CreateTexture(nil, "BACKGROUND")
frame.bg:SetAllPoints()
frame.bg:SetColorTexture(0.1, 0.8, 0.2, 0.28)
frame.bg:Hide()

local iconL = frame:CreateTexture(nil, "ARTWORK")
iconL:SetSize(48, 48)
iconL:SetPoint("LEFT", frame, "LEFT", 0, 0)
local iconR = frame:CreateTexture(nil, "ARTWORK")
iconR:SetSize(48, 48)
iconR:SetPoint("RIGHT", frame, "RIGHT", 0, 0)

local text = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalHuge")
text:SetPoint("CENTER")
text:SetWidth(500)
text:SetTextColor(1, 0.25, 0.25)

local unlocked = false

local function applyPosition()
    frame:ClearAllPoints()
    local p = db and db.pos
    if p then
        frame:SetPoint(p[1], UIParent, p[2], p[3], p[4])
    else
        frame:SetPoint("TOP", UIParent, "TOP", 0, -180)
    end
end

local function refreshIcons()
    local show = db and db.icons
    if show then
        iconL:SetTexture(spellIcon(FT_RANK1_ID))   -- Flametongue: the one overriding
        iconR:SetTexture(spellIcon(WF_RANK1_ID))   -- Windfury: the one being overridden
    end
    iconL:SetShown(show and true or false)
    iconR:SetShown(show and true or false)
end

frame:SetScript("OnDragStart", function(self) if unlocked then self:StartMoving() end end)
frame:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    local point, _, relPoint, x, y = self:GetPoint()
    db.pos = { point, relPoint, x, y }
end)

local function setUnlocked(v)
    unlocked = v and true or false
    frame:SetMovable(unlocked)
    frame:EnableMouse(unlocked)
    frame.bg:SetShown(unlocked)
    if unlocked then
        text:SetText("Drag me to move the alert\n|cffffffff(/tc lock when you're done)|r")
        refreshIcons()
        frame:Show()
    else
        frame:Hide()
    end
end

---------------------------------------------------------------- alert + chat
local function send(channel, msg) pcall(SendChatMessage, msg, channel) end

local function sendChat(msg, force)
    if not msg then return end
    if not (db.chatSay or db.chatParty or db.chatRaid) then return end
    local now = GetTime()
    if not force and now - lastChat < 10 then return end
    lastChat = now
    local full = "[TotemConflict] " .. msg
    if db.chatSay then send("SAY", full) end
    local home, inst = LE_PARTY_CATEGORY_HOME, LE_PARTY_CATEGORY_INSTANCE
    if inst and IsInGroup(inst) and (db.chatParty or db.chatRaid) then
        send("INSTANCE_CHAT", full)
    else
        if db.chatParty and IsInGroup(home) then send("PARTY", full) end
        if db.chatRaid and IsInRaid(home) then send("RAID", full) end
    end
end

local function playAlertSound()
    local s = SOUNDS[db.soundIndex] or SOUNDS[1]
    pcall(PlaySound, s[2])
end

-- screenMsg: text on screen; chatMsg: line for chat channels (optional)
local function alert(screenMsg, chatMsg, force)
    if not force then
        if not db.enabled or not scopeOK() then return end
    end
    local now = GetTime()
    if not force and now - lastAlert < 3 then return end
    lastAlert = now
    if db.screen or force then
        text:SetText(screenMsg)
        refreshIcons()
        frame:Show()
        local stamp = now
        C_Timer.After(db.duration or 5, function()
            if lastAlert == stamp and not unlocked then frame:Hide() end
        end)
    end
    if db.sound then playAlertSound() end
    sendChat(chatMsg, force)
end

---------------------------------------------------------------- checks
local MSG_OVERRIDING = "Flametongue is overriding Windfury!\nPick up one of them."
local CHAT_OVERRIDING = "My Flametongue Totem is overriding Windfury Totem."

local function checkOwnTotems()
    if not db.trigOwn then return end
    local fire, air = ownTotemName(FIRE_SLOT), ownTotemName(AIR_SLOT)
    if fire and air and isFT(fire) and isWF(air) then
        alert(MSG_OVERRIDING, CHAT_OVERRIDING)
    end
end

local function otherShamans()
    local list = {}
    local function consider(unit)
        if UnitExists(unit) and not UnitIsUnit(unit, "player") then
            local _, c = UnitClass(unit)
            if c == "SHAMAN" then list[#list + 1] = unit end
        end
    end
    if IsInRaid() then
        for i = 1, GetNumGroupMembers() do consider("raid" .. i) end
    elseif IsInGroup() then
        for i = 1, GetNumGroupMembers() - 1 do consider("party" .. i) end
    end
    return list
end

-- Who dropped the Flametongue Totem? Best guess, in order:
--   1. a group member we saw cast Flametongue in the last 15 s
--   2. the caster recorded on the Flametongue buff on you (if readable)
--   3. the only other shaman in your group
local function findFlametongueOwner(ftAura)
    if recentFT and GetTime() - recentFT.t < 15 then return recentFT.name end
    if ftAura then
        local ok, name = pcall(function()
            local su = ftAura.sourceUnit
            if su and UnitIsPlayer(su) and not UnitIsUnit(su, "player") then
                return GetUnitName(su, true)
            end
        end)
        if ok and name then return name end
    end
    local shamans = otherShamans()
    if #shamans == 1 then
        local ok, name = pcall(GetUnitName, shamans[1], true)
        if ok then return name end
    end
end

local function whisperOwner(ftAura)
    if not db.whisper or not db.enabled or not scopeOK() then return end
    local name = findFlametongueOwner(ftAura)
    if not name then return end
    local okKey, key = pcall(tostring, name)
    if not okKey then return end
    local now = GetTime()
    if lastWhisper[key] and now - lastWhisper[key] < 30 then return end
    lastWhisper[key] = now
    local msg = db.whisperMsg
    if not msg or msg == "" then msg = DEFAULTS.whisperMsg end
    msg = (msg:gsub("%s*[\r\n]+%s*", " "))  -- chat lines can't contain line breaks
    pcall(SendChatMessage, msg, "WHISPER", nil, name)
end

local function checkAuraSwap()
    if not db.trigSwap and not db.whisper then
        prevWF = false
        return
    end
    local wf = hasAura("player", isWF)
    local ftData = findAura("player", isFT)
    if prevWF and not wf and ftData then
        if db.trigSwap then
            alert("Flametongue replaced Windfury on you!",
                "Windfury Totem was just replaced by a Flametongue Totem.")
        end
        C_Timer.After(0.5, function() whisperOwner(ftData) end)
    end
    prevWF = wf
end

local function checkBeforeCast(spellID)
    if not db.trigCast then return end
    local ok, name = pcall(spellName, spellID)
    if not ok or type(name) ~= "string" or not isFT(name) then return end
    local air = ownTotemName(AIR_SLOT)
    if (air and isWF(air)) or anyGroupHas(isWF) then
        alert("Flametongue will override Windfury!",
            "I'm about to drop Flametongue Totem over an active Windfury Totem!")
    end
end

-- Fallback bookkeeping from your own successful casts.
-- Returns true when Flametongue was placed after Windfury (both still up).
local function noteCast(spellID)
    local ok, name = pcall(spellName, spellID)
    if not ok or type(name) ~= "string" then return false end
    local okW, wf = pcall(isWF, name)
    local okF, ft = pcall(isFT, name)
    if okW and wf then
        cast[AIR_SLOT] = { name = name, t = GetTime() }
    elseif okF and ft then
        cast[FIRE_SLOT] = { name = name, t = GetTime() }
    else
        return false
    end
    local f, a = cast[FIRE_SLOT], cast[AIR_SLOT]
    local now = GetTime()
    return (f and a and now - f.t < TOTEM_DURATION and now - a.t < TOTEM_DURATION
        and f.t > a.t) and true or false
end

local function testAlert()
    alert("Flametongue will override Windfury!  (test)",
        "Test message: Flametongue Totem is overriding Windfury Totem.", true)
end

---------------------------------------------------------------- options window
local optionsFrame
local refreshers = {}

local function makeCheck(parent, label, key, x, y)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
    cb:SetSize(26, 26)
    local fs = cb:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    fs:SetPoint("LEFT", cb, "RIGHT", 2, 1)
    fs:SetText(label)
    cb:SetScript("OnClick", function(self)
        db[key] = self:GetChecked() and true or false
        if key == "icons" then refreshIcons() end
    end)
    refreshers[#refreshers + 1] = function() cb:SetChecked(db[key] and true or false) end
    return cb
end

local function makeHeader(parent, label, x, y)
    local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    fs:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
    fs:SetText(label)
    return fs
end

local function makeLabel(parent, label, x, y)
    local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    fs:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
    fs:SetText(label)
    return fs
end

local function makeButton(parent, label, x, y, w, onClick)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(w, 22)
    b:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
    b:SetText(label)
    b:SetScript("OnClick", onClick)
    return b
end

local function labelFor(entries, key)
    for _, e in ipairs(entries) do
        if e[1] == key then return e[2] end
    end
    return entries[1][2]
end

-- Drop-down menu (Forever's modern dropdown). entries = { {key, label}, ... }.
-- Falls back to a click-to-cycle button if the dropdown template isn't available.
local function makeChoice(parent, x, y, w, entries, get, set)
    local ok, dd = pcall(CreateFrame, "DropdownButton", nil, parent, "WowStyle1DropdownTemplate")
    if ok and dd and dd.SetupMenu then
        dd:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
        dd:SetWidth(w)
        dd:SetupMenu(function(_, root)
            for _, e in ipairs(entries) do
                root:CreateRadio(e[2], function() return get() == e[1] end,
                    function() set(e[1]) end)
            end
        end)
        refreshers[#refreshers + 1] = function()
            if dd.GenerateMenu then dd:GenerateMenu() end
        end
        return dd
    end
    local btn = makeButton(parent, "", x, y, w, function(self)
        local idx = 1
        for i, e in ipairs(entries) do if e[1] == get() then idx = i end end
        local nextEntry = entries[(idx % #entries) + 1]
        set(nextEntry[1])
        self:SetText(nextEntry[2])
    end)
    refreshers[#refreshers + 1] = function() btn:SetText(labelFor(entries, get())) end
    return btn
end

local SOUND_ENTRIES = {}
for i, s in ipairs(SOUNDS) do SOUND_ENTRIES[i] = { i, s[1] } end

local function buildOptions()
    local f = CreateFrame("Frame", "TotemConflictOptions", UIParent, "BasicFrameTemplateWithInset")
    f:SetSize(660, 600)
    f:SetPoint("CENTER")
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:Hide()

    if f.SetTitle then
        f:SetTitle("Totem Conflict")
    elseif f.TitleText then
        f.TitleText:SetText("Totem Conflict")
    end

    local inner = CreateFrame("Frame", nil, f)
    inner:SetPoint("TOPLEFT", f, "TOPLEFT", 4, -28)
    inner:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -4, 4)

    local icon = inner:CreateTexture(nil, "ARTWORK")
    icon:SetSize(64, 64)
    icon:SetPoint("TOPRIGHT", inner, "TOPRIGHT", -16, -8)
    icon:SetTexture(ICON_FALLBACK)

    -- ---------- left column
    local LX = 14
    makeHeader(inner, "Alerts", LX + 2, -10)
    makeCheck(inner, "Enable Totem Conflict", "enabled", LX, -32)
    makeCheck(inner, "Show on-screen message", "screen", LX, -58)
    makeCheck(inner, "Play warning sound", "sound", LX, -84)

    makeHeader(inner, "Warn me when", LX + 2, -122)
    makeCheck(inner, "I'm about to cast Flametongue over Windfury", "trigCast", LX, -144)
    makeCheck(inner, "Both of my totems are down", "trigOwn", LX, -170)
    makeCheck(inner, "Windfury on me is replaced by Flametongue", "trigSwap", LX, -196)

    makeHeader(inner, "Also announce the conflict in", LX + 2, -234)
    makeCheck(inner, "Say", "chatSay", LX, -256)
    makeCheck(inner, "Party", "chatParty", LX, -282)
    makeCheck(inner, "Raid", "chatRaid", LX, -308)

    -- ---------- right column
    local RX = 340
    makeHeader(inner, "Alert display", RX + 2, -80)

    makeLabel(inner, "Sound:", RX, -108)
    makeChoice(inner, RX + 80, -104, 200, SOUND_ENTRIES,
        function() return db.soundIndex end,
        function(i)
            db.soundIndex = i
            pcall(PlaySound, SOUNDS[i][2])  -- preview the chosen sound
        end)

    makeLabel(inner, "Show for:", RX, -140)
    local durText = inner:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    durText:SetPoint("TOPLEFT", inner, "TOPLEFT", RX + 118, -140)
    local function setDuration(v)
        db.duration = math.max(2, math.min(15, v))
        durText:SetText(db.duration .. " s")
    end
    makeButton(inner, "-", RX + 80, -136, 26, function() setDuration((db.duration or 5) - 1) end)
    makeButton(inner, "+", RX + 176, -136, 26, function() setDuration((db.duration or 5) + 1) end)
    refreshers[#refreshers + 1] = function() setDuration(db.duration or 5) end

    makeLabel(inner, "Active:", RX, -172)
    makeChoice(inner, RX + 80, -168, 200, SCOPES,
        function() return db.scope end,
        function(key) db.scope = key end)

    makeCheck(inner, "Show spell icons in the alert", "icons", RX - 2, -198)

    local moveBtn
    moveBtn = makeButton(inner, "Move alert", RX, -232, 130, function(self)
        setUnlocked(not unlocked)
        self:SetText(unlocked and "Lock alert" or "Move alert")
    end)
    makeButton(inner, "Reset position", RX + 140, -232, 130, function()
        db.pos = nil
        applyPosition()
    end)
    refreshers[#refreshers + 1] = function()
        moveBtn:SetText(unlocked and "Lock alert" or "Move alert")
    end
    f.moveBtn = moveBtn

    -- ---------- whisper (full width)
    makeHeader(inner, "Whisper", LX + 2, -346)
    makeCheck(inner, "Whisper the shaman who replaced my Windfury", "whisper", LX, -368)

    local sf = CreateFrame("ScrollFrame", nil, inner, "InputScrollFrameTemplate")
    sf:SetSize(600, 84)
    sf:SetPoint("TOPLEFT", inner, "TOPLEFT", LX + 12, -402)
    local box = sf.EditBox
    box:SetWidth(570)
    box:SetMaxLetters(240)
    box:SetAutoFocus(false)
    box:HookScript("OnTextChanged", function(self) db.whisperMsg = self:GetText() end)
    if sf.CharCount then sf.CharCount:Hide() end
    refreshers[#refreshers + 1] = function()
        box:SetText(db.whisperMsg or "")
        box:SetCursorPosition(0)
    end

    local note = inner:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    note:SetPoint("TOPLEFT", inner, "TOPLEFT", LX + 14, -494)
    note:SetWidth(600)
    note:SetJustifyH("LEFT")
    note:SetText("Chat posts: one per 10 s. Whispers: one per player per 30 s, only when someone else's "
        .. "Flametongue replaces Windfury on you. Blizzard may block Say inside instances. "
        .. "Forever hides some buff data in combat, so group checks work best out of combat.")

    local test = CreateFrame("Button", nil, inner, "UIPanelButtonTemplate")
    test:SetSize(120, 24)
    test:SetPoint("BOTTOMLEFT", inner, "BOTTOMLEFT", 16, 14)
    test:SetText("Test alert")
    test:SetScript("OnClick", testAlert)

    local close = CreateFrame("Button", nil, inner, "UIPanelButtonTemplate")
    close:SetSize(120, 24)
    close:SetPoint("BOTTOMRIGHT", inner, "BOTTOMRIGHT", -16, 14)
    close:SetText("Close")
    close:SetScript("OnClick", function() f:Hide() end)

    f:SetScript("OnShow", function()
        for _, fn in ipairs(refreshers) do fn() end
    end)
    f:SetScript("OnHide", function()
        if unlocked then setUnlocked(false) end
    end)

    table.insert(UISpecialFrames, "TotemConflictOptions")  -- Esc closes it
    return f
end

local function showOptions()
    if not optionsFrame then optionsFrame = buildOptions() end
    optionsFrame:Show()
end

local function toggleOptions()
    if not optionsFrame then optionsFrame = buildOptions() end
    if optionsFrame:IsShown() then optionsFrame:Hide() else optionsFrame:Show() end
end

---------------------------------------------------------------- Settings menu page
local function registerSettingsPage()
    if not (Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory) then
        return
    end
    local panel = CreateFrame("Frame")
    panel.name = "Totem Conflict"

    local logo = panel:CreateTexture(nil, "ARTWORK")
    logo:SetSize(64, 64)
    logo:SetPoint("TOPLEFT", panel, "TOPLEFT", 16, -16)
    logo:SetTexture(ICON_FALLBACK)

    local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalHuge")
    title:SetPoint("TOPLEFT", logo, "TOPRIGHT", 12, -6)
    title:SetText("Totem Conflict")

    local desc = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    desc:SetPoint("TOPLEFT", logo, "BOTTOMLEFT", 0, -16)
    desc:SetWidth(520)
    desc:SetJustifyH("LEFT")
    desc:SetText("Warns you when Flametongue Totem overrides Windfury Totem.\n\n"
        .. "You can also type /tc at any time.")

    local btn = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    btn:SetSize(220, 26)
    btn:SetPoint("TOPLEFT", desc, "BOTTOMLEFT", 0, -16)
    btn:SetText("Open Totem Conflict options")
    btn:SetScript("OnClick", showOptions)

    local category = Settings.RegisterCanvasLayoutCategory(panel, panel.name)
    Settings.RegisterAddOnCategory(category)
    settingsCategory = category
end

-- Addon Compartment (minimap dropdown): left-click options, right-click test
function TotemConflict_OnCompartmentClick(_, button)
    if not db then return end
    if button == "RightButton" then testAlert() else toggleOptions() end
end

---------------------------------------------------------------- events
local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("PLAYER_TOTEM_UPDATE")
ev:RegisterEvent("PLAYER_ENTERING_WORLD")
ev:RegisterEvent("PLAYER_DEAD")
ev:RegisterUnitEvent("UNIT_SPELLCAST_SENT", "player")
ev:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
ev:RegisterUnitEvent("UNIT_AURA", "player")

ev:SetScript("OnEvent", function(_, event, ...)
    if event == "ADDON_LOADED" then
        if (...) ~= ADDON_NAME then return end
        TotemConflictDB = TotemConflictDB or {}
        db = TotemConflictDB
        for k, v in pairs(DEFAULTS) do
            if db[k] == nil then db[k] = v end
        end
        for v = (tonumber(db.version) or 1) + 1, DB_VERSION do
            local step = MIGRATIONS[v]
            if step then pcall(step, db) end
        end
        db.version = DB_VERSION
        applyPosition()
        return
    elseif event == "PLAYER_LOGIN" then
        WF_NAME = spellName(WF_RANK1_ID) or WF_ENGLISH
        FT_NAME = spellName(FT_RANK1_ID) or FT_ENGLISH
        pcall(registerSettingsPage)
        return
    end
    if not db then return end

    if event == "PLAYER_TOTEM_UPDATE" then
        checkOwnTotems()
    elseif event == "UNIT_SPELLCAST_SENT" then
        local _, _, _, spellID = ...
        checkBeforeCast(spellID)
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        local _, _, spellID = ...
        if noteCast(spellID) and db.trigOwn then
            alert(MSG_OVERRIDING, CHAT_OVERRIDING)
        end
    elseif event == "PLAYER_ENTERING_WORLD" or event == "PLAYER_DEAD" then
        wipe(cast)
    elseif event == "UNIT_AURA" then
        checkAuraSwap()
    end
end)

-- Watch other group members' casts so we know who dropped Flametongue.
-- pcall: in restricted situations the spell ID may be unreadable.
local ev2 = CreateFrame("Frame")
ev2:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")
ev2:SetScript("OnEvent", function(_, _, unit, _, spellID)
    pcall(function()
        if not db or not db.whisper then return end
        if type(unit) ~= "string" or unit == "player" then return end
        if not (UnitInParty(unit) or UnitInRaid(unit)) then return end
        local name = spellName(spellID)
        if name and isFT(name) then
            recentFT = { name = GetUnitName(unit, true), t = GetTime() }
        end
    end)
end)

---------------------------------------------------------------- slash commands
local function debugDump()
    print("|cff33ff99TotemConflict|r names: WF='" .. WF_NAME .. "' FT='" .. FT_NAME .. "'")
    local fire, air = ownTotemName(FIRE_SLOT), ownTotemName(AIR_SLOT)
    print("  fire slot: " .. tostring(fire) .. ", air slot: " .. tostring(air))
    local live = pcall(function()
        local have = GetTotemInfo(FIRE_SLOT)
        if issecretvalue and issecretvalue(have) then error("secret") end
    end)
    print("  totem data: " .. (live and "readable" or "hidden by the game (estimating from your casts)"))
    print("  your helpful auras:")
    for i = 1, 40 do
        local ok, data = pcall(C_UnitAuras.GetAuraDataByIndex, "player", i, "HELPFUL")
        if not ok or not data then break end
        local okName, n = pcall(function() return tostring(data.name) end)
        print("   - " .. (okName and n or "<restricted>"))
    end
    print("  Windfury in group: " .. tostring(anyGroupHas(isWF)))
    print("  Settings page registered: " .. tostring(settingsCategory ~= nil)
        .. ", Addon Compartment available: " .. tostring(AddonCompartmentFrame ~= nil))
end

SLASH_TOTEMCONFLICT1 = "/tc"
SLASH_TOTEMCONFLICT2 = "/tcw"
SLASH_TOTEMCONFLICT3 = "/totemconflict"
SlashCmdList.TOTEMCONFLICT = function(msg)
    if not db then return end
    local cmd = ((msg or ""):match("^(%S*)") or ""):lower()
    if cmd == "test" then
        testAlert()
    elseif cmd == "unlock" or cmd == "move" then
        setUnlocked(true)
    elseif cmd == "lock" then
        setUnlocked(false)
        if optionsFrame and optionsFrame.moveBtn then optionsFrame.moveBtn:SetText("Move alert") end
    elseif cmd == "reset" then
        db.pos = nil
        applyPosition()
        print("|cff33ff99TotemConflict|r alert position reset.")
    elseif cmd == "settings" then
        if settingsCategory and Settings and Settings.OpenToCategory then
            local id = settingsCategory.GetID and settingsCategory:GetID() or settingsCategory.ID
            if not pcall(Settings.OpenToCategory, id) then showOptions() end
        else
            showOptions()   -- this client has no Settings page; use our own window
        end
    elseif cmd == "debug" then
        debugDump()
    elseif cmd == "help" then
        print("|cff33ff99TotemConflict|r  /tc (options)  |  settings  |  test  |  unlock  |  lock  |  reset  |  debug")
    else
        toggleOptions()
    end
end
