--[[
VanillaAuraDurations
A from-scratch addon for unmodified WoW 1.12.1 (Kronos and similar vanilla
servers) that adds a cooldown-swipe timer + numeric countdown to debuffs
on your current enemy target (e.g. Gouge, Rend, Sunder Armor).

This is NOT a port of the modern ClassicAuraDurations addon -- that addon's
engine depends on the structured combat log (COMBAT_LOG_EVENT_UNFILTERED)
which does not exist in 1.12. Vanilla's own swipe widget is the
"CooldownFrameTemplate" Model frame (Cooldown.lua / CooldownFrame_SetTimer),
which IS present in 1.12 and is what this addon drives instead.

core.lua: shared helpers (scanning tooltip, swipe widget, talent-aware
duration lookup, numeric countdown). frames.lua: the Target Frame hook.
]]

VAD = VAD or {}
VAD.TargetTrack = {}
VAD.RecentCast = nil
VAD.Debug = false
VAD.ActiveOverlays = {} -- list of {cd=, text=} pairs, polled to drive the numeric countdown

function VAD.Print(msg)
    if VAD.Debug and DEFAULT_CHAT_FRAME then
        DEFAULT_CHAT_FRAME:AddMessage("|cff33ff99VAD:|r " .. tostring(msg))
    end
end

SLASH_VANILLAAURADURATIONS1 = "/vad"
SlashCmdList["VANILLAAURADURATIONS"] = function(msg)
    if msg == "debug" then
        VAD.Debug = not VAD.Debug
        DEFAULT_CHAT_FRAME:AddMessage("VanillaAuraDurations debug mode: " .. (VAD.Debug and "ON" or "OFF"))
    else
        DEFAULT_CHAT_FRAME:AddMessage("VanillaAuraDurations: /vad debug - toggle diagnostic chat messages")
    end
end

--------------------------------------------------------------------------
-- Talent-aware durations
--
-- Unlike target/party auras, your OWN talent ranks are always known to
-- the client (GetTalentInfo works regardless of whether the talent pane
-- is open), so spells whose duration a talent extends don't need to be
-- guessed or hardcoded -- they can be computed for real.
--------------------------------------------------------------------------

function VAD_GetTalentRank(talentName)
    local numTabs = GetNumTalentTabs()
    for tab = 1, numTabs do
        local numTalents = GetNumTalents(tab)
        for t = 1, numTalents do
            local name, _, _, _, rank = GetTalentInfo(tab, t)
            if name == talentName then
                return rank or 0
            end
        end
    end
    return 0
end

-- name -> function returning the live duration. Checked before falling
-- back to the plain SpellDurations.lua/UserOverrides.lua table.
--
-- Only two talents in all of vanilla 1.12 actually extend the duration of
-- a named debuff on an enemy target (verified against all 9 class trees):
--
--   Rogue  - Improved Gouge (Combat 3/3):  base 4s + 0.5s per rank = 5.5s max
--   Mage   - Permafrost     (Frost  3/3):  adds +1s per rank to all chill
--                                           effects (Cone of Cold slow,
--                                           Frostbolt slow): base 8s → 11s max
--
-- Everything else in the game either reduces a cooldown, changes damage/
-- effect strength, adds a proc, or applies to friendly buffs -- none of
-- those change how long a debuff name sits on the enemy target icon.
--
-- Note: GetTalentInfo() only reads YOUR OWN talent build, so these dynamic
-- entries only kick in when the player's own character has the talent.
-- Debuffs applied by party members still fall back to the static table.
VAD.DynamicDurations = {
    -- Rogue: Improved Gouge (Combat, 3/3), +0.5s per rank
    ["Gouge"] = function()
        return 4 + (VAD_GetTalentRank("Improved Gouge") * 0.5)
    end,

    -- Mage: Permafrost (Frost, 3/3), +1s per rank to chill effects
    -- Cone of Cold applies a chill (slow) that lasts 8s base
    ["Cone of Cold"] = function()
        return 8 + VAD_GetTalentRank("Permafrost")
    end,

    -- Frostbolt's chill (slow) is also a chill effect, 8s base
    -- Note: the freeze from Frostbite (a separate proc talent) is NOT
    -- a chill so Permafrost does not extend it -- only the slow is.
    ["Frostbolt"] = function()
        return 8 + VAD_GetTalentRank("Permafrost")
    end,
}

function VAD_GetSpellDuration(name)
    local dynamic = VAD.DynamicDurations[name]
    if dynamic then
        local d = dynamic()
        if d then
            return d
        end
    end
    return VAD_SpellDurations[name]
end

--------------------------------------------------------------------------
-- Shared helpers
--------------------------------------------------------------------------

-- A tooltip used only to read the spell name off a buff/debuff index,
-- since UnitBuff/UnitDebuff in 1.12 only return texture/stacks/type,
-- never the name. IMPORTANT: this must NOT be :Hide()-den -- on the
-- vanilla client a hidden tooltip frame does not reliably populate its
-- text lines when SetUnitBuff/SetUnitDebuff is called on it. Instead we
-- keep it "shown" but anchored far off-screen, which is what Blizzard's
-- own tooltip-bound code effectively relies on.
local ScanTip = CreateFrame("GameTooltip", "VADScanTooltip", UIParent, "GameTooltipTemplate")
ScanTip:SetOwner(UIParent, "ANCHOR_NONE")
ScanTip:SetPoint("TOPLEFT", UIParent, "TOPLEFT", -1000, -1000)

function VAD_GetAuraName(unit, index, isDebuff)
    ScanTip:ClearLines()
    ScanTip:SetOwner(UIParent, "ANCHOR_NONE")
    if isDebuff then
        ScanTip:SetUnitDebuff(unit, index)
    else
        ScanTip:SetUnitBuff(unit, index)
    end
    local left1 = getglobal("VADScanTooltipTextLeft1")
    if left1 then
        local text = left1:GetText()
        if text and text ~= "" then
            return text
        end
    end
    return nil
end

-- Lazily creates (and caches on the button) a Model/CooldownFrameTemplate
-- overlay, which is vanilla's real swipe widget.
--
-- IMPORTANT: this is a 3D model (UI-Cooldown-Indicator.mdx), not a 2D
-- texture. Blizzard only ever uses it at its natural ~36x36 size (action
-- buttons, bag slots, etc.) -- SetAllPoints()-ing it directly onto a small
-- 17x17/21x21 buff/debuff icon distorts and off-centers it, since the
-- model's own internal proportions don't reproject linearly the way a
-- texture's UVs would. So instead we size it at its natural 36x36, anchor
-- it to the icon's center with a single point (so the explicit size isn't
-- overridden by a 4-corner anchor), then uniformly SetScale() it down to
-- match the icon's actual footprint.
function VAD_GetOrCreateCooldown(button)
    if button.vadCD then
        return button.vadCD
    end

    local cd = CreateFrame("Model", nil, button, "CooldownFrameTemplate")
    cd:SetWidth(36)
    cd:SetHeight(36)
    cd:ClearAllPoints()
    cd:SetPoint("CENTER", button, "CENTER", 0, 0)
    cd:SetFrameLevel(button:GetFrameLevel() + 5)

    local iconSize = button:GetWidth()
    if not iconSize or iconSize == 0 then
        iconSize = 36
    end
    cd:SetScale(iconSize / 36)

    -- Numeric countdown, shown with 1 decimal place (e.g. "1.5"). Parented
    -- directly to the button (not the model) so its own size/anchoring
    -- stays simple regardless of the model's scale.
    local text = button:CreateFontString(nil, "OVERLAY")
    text:SetFont(STANDARD_TEXT_FONT, math.max(8, button:GetHeight() * 0.55), "OUTLINE")
    text:SetPoint("CENTER", button, "CENTER", 0, 0)
    text:SetTextColor(1, 1, 1)
    text:Hide()

    button.vadCD = cd
    button.vadText = text
    table.insert(VAD.ActiveOverlays, { cd = cd, text = text })
    return cd
end

-- Polled every ~0.1s by the ticker below to keep the numeric countdowns in
-- sync with whatever the swipe widgets are currently doing. We read
-- cd.start/cd.duration directly -- CooldownFrame_SetTimer (a real vanilla
-- API in Cooldown.lua) already stores those fields on the frame itself, so
-- there's no separate bookkeeping needed here.
function VAD_UpdateCountdownTexts()
    local now = GetTime()
    local n = table.getn(VAD.ActiveOverlays)
    for i = 1, n do
        local entry = VAD.ActiveOverlays[i]
        local cd, text = entry.cd, entry.text
        if cd:IsShown() and cd.start and cd.duration then
            local remaining = (cd.start + cd.duration) - now
            if remaining > 0 then
                text:SetText(string.format("%.1f", remaining))
                text:Show()
            else
                text:Hide()
            end
        else
            text:Hide()
        end
    end
end

local VADTicker = CreateFrame("Frame")
local VADTickerElapsed = 0
VADTicker:SetScript("OnUpdate", function()
    VADTickerElapsed = VADTickerElapsed + (arg1 or 0)
    if VADTickerElapsed < 0.1 then
        return
    end
    VADTickerElapsed = 0
    VAD_UpdateCountdownTexts()
end)

-- Generic best-effort swipe applier used by the Target Frame hook in
-- frames.lua. Resets the swipe only when the aura name in this slot
-- actually changes, or when we have independent evidence
-- (justCastByPlayer) that it was just (re)applied -- never on every poll,
-- since that would make the swipe never appear to progress.
function VAD_ApplyAuraSwipe(button, trackTable, trackKey, name, justCastByPlayer)
    if not button then
        return
    end
    if not name or name == "" then
        if button.vadCD then
            button.vadCD:Hide()
        end
        trackTable[trackKey] = nil
        return
    end

    local duration = VAD_GetSpellDuration(name)
    if not duration then
        -- No known duration for this spell -- don't show a misleading swipe.
        if button.vadCD then
            button.vadCD:Hide()
        end
        trackTable[trackKey] = nil
        VAD.Print(trackKey .. ": saw '" .. name .. "' but no duration table entry for it")
        return
    end

    local cd = VAD_GetOrCreateCooldown(button)
    local track = trackTable[trackKey]
    if (not track) or track.name ~= name or justCastByPlayer then
        trackTable[trackKey] = { name = name }
        CooldownFrame_SetTimer(cd, GetTime(), duration, 1)
        VAD.Print(trackKey .. ": swipe set for '" .. name .. "' (" .. duration .. "s)")
    end
end

-- Best-effort accuracy booster: when the player casts a spell by name
-- (macros, /cast, etc.) we remember the clean spell name for one pass so
-- that frames.lua can treat a same-named aura as freshly (re)applied
-- instead of trusting slot/name persistence alone. This does not catch
-- plain action-bar clicks (no reliable global hook for those in 1.12
-- without risking errors), so it's a bonus, not the primary mechanism.
local Orig_CastSpellByName = CastSpellByName
CastSpellByName = function(name, onSelf)
    Orig_CastSpellByName(name, onSelf)
    if not name then return end
    local cleanName = name
    local parenPos = string.find(name, "%(")
    if parenPos then
        cleanName = string.sub(name, 1, parenPos - 1)
        cleanName = string.gsub(cleanName, "%s+$", "")
    end
    VAD.RecentCast = cleanName
end
