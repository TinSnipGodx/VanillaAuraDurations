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

-- Tracks the exact time each debuff texture first appeared on the player
-- or a party member, keyed by unit then by texture (lowercase).
-- Populated by UNIT_AURA events so the timing is known even before we
-- ever target that unit, giving accurate remaining time instead of
-- restarting from the full static duration on first targeting.
VAD.AuraFirstSeen = {}  -- VAD.AuraFirstSeen[unit][texLower] = GetTime() when first seen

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
-- Friendly-unit debuff tracking
--
-- Two approaches are tried for self ("player"), in order:
--
-- 1. GetPlayerBuff scan (self only, exact engine data):
--    GetPlayerBuff(j,"HARMFUL") iterates the player's own harmful-aura
--    slots and returns internal buffIndexes. GetPlayerBuffTimeLeft(idx)
--    gives real remaining time. GetPlayerBuffTexture(idx) gives the icon
--    texture so we can match against the target frame debuff slot.
--    This is direct engine data -- no estimation needed.
--
-- 2. UNIT_AURA first-seen tracking (self + party):
--    Listen to UNIT_AURA for "player" and "party1".."party4". Record
--    GetTime() the moment each debuff texture first appears. On targeting,
--    compute remaining = staticDuration - (now - firstSeenTime). Same
--    mechanism as enemy tracking, just event-driven. Used as backup for
--    self (in case GetPlayerBuff scan fails) and primary for party members
--    (who have no equivalent of GetPlayerBuff).
--
-- Debug: use /vad debug to see which path fires and what it finds.
--------------------------------------------------------------------------

local function VAD_ScanUnitDebuffs(unit)
    if not VAD.AuraFirstSeen[unit] then
        VAD.AuraFirstSeen[unit] = {}
    end
    local track = VAD.AuraFirstSeen[unit]
    local now = GetTime()
    local seen = {}

    for i = 1, 16 do
        local tex = UnitDebuff(unit, i)
        if not tex then break end
        local texLower = string.lower(tex)
        seen[texLower] = true
        if not track[texLower] then
            track[texLower] = now
            VAD.Print("AuraTrack: new debuff on " .. unit .. " tex=" .. texLower)
        end
    end

    local toRemove = {}
    for texLower in pairs(track) do
        if not seen[texLower] then
            table.insert(toRemove, texLower)
        end
    end
    for _, texLower in ipairs(toRemove) do
        track[texLower] = nil
        VAD.Print("AuraTrack: debuff removed from " .. unit .. " tex=" .. texLower)
    end
end

-- Delayed-scan helper: UNIT_AURA sometimes fires a fraction before the
-- API state reflects the new aura, so we defer actual scanning to the
-- next frame via OnUpdate.
local VADAuraWatcher = CreateFrame("Frame")
VADAuraWatcher.pending = {}
VADAuraWatcher:Hide()
VADAuraWatcher:SetScript("OnUpdate", function()
    for unit in pairs(VADAuraWatcher.pending) do
        VAD_ScanUnitDebuffs(unit)
    end
    VADAuraWatcher.pending = {}
    VADAuraWatcher:Hide()
end)

VADAuraWatcher:RegisterEvent("UNIT_AURA")
VADAuraWatcher:RegisterEvent("PARTY_MEMBERS_CHANGED")
VADAuraWatcher:SetScript("OnEvent", function()
    if event == "UNIT_AURA" then
        local unit = arg1
        if unit == "player" or unit == "party1" or unit == "party2"
                or unit == "party3" or unit == "party4" then
            VADAuraWatcher.pending[unit] = true
            VADAuraWatcher:Show()
        end
    elseif event == "PARTY_MEMBERS_CHANGED" then
        for i = 1, 4 do
            local unit = "party" .. i
            if UnitExists(unit) then
                VADAuraWatcher.pending[unit] = true
            else
                VAD.AuraFirstSeen[unit] = nil
            end
        end
        if next(VADAuraWatcher.pending) then
            VADAuraWatcher:Show()
        end
    end
end)

-- Initial scan for debuffs already present on load / after /reload
VAD_ScanUnitDebuffs("player")

-- Approach 1 (self only): scan GetPlayerBuff slots by texture match to
-- get exact engine-tracked remaining time via GetPlayerBuffTimeLeft.
local function VAD_GetPlayerDebuffTimeByTexture(debuffTexture)
    if not debuffTexture then return nil end
    local texLower = string.lower(debuffTexture)
    for j = 1, 16 do
        local buffIndex = GetPlayerBuff(j, "HARMFUL")
        if not buffIndex or buffIndex < 0 then
            VAD.Print("GetPlayerBuff scan: stopped at j=" .. j .. " (empty slot)")
            break
        end
        local tex = GetPlayerBuffTexture(buffIndex)
        VAD.Print("GetPlayerBuff scan: j=" .. j .. " buffIndex=" .. buffIndex .. " tex=" .. tostring(tex))
        if tex and string.lower(tex) == texLower then
            local timeLeft = GetPlayerBuffTimeLeft(buffIndex)
            VAD.Print("GetPlayerBuff scan: MATCHED, timeLeft=" .. tostring(timeLeft))
            if timeLeft and timeLeft > 0 then
                return timeLeft
            end
            return nil
        end
    end
    return nil
end

-- Approach 2: UNIT_AURA first-seen tracking + static table duration.
local function VAD_GetFirstSeenRemaining(unit, debuffTexture, debuffName)
    if not debuffTexture or not debuffName then return nil end
    local unitTrack = VAD.AuraFirstSeen[unit]
    if not unitTrack then
        VAD.Print("GetFirstSeenRemaining: no AuraFirstSeen table for " .. unit)
        return nil
    end
    local texLower = string.lower(debuffTexture)
    local firstSeen = unitTrack[texLower]
    if not firstSeen then
        VAD.Print("GetFirstSeenRemaining: no firstSeen entry for tex=" .. texLower)
        return nil
    end
    local duration = VAD_GetSpellDuration(debuffName)
    if not duration then
        VAD.Print("GetFirstSeenRemaining: no static duration for '" .. debuffName .. "'")
        return nil
    end
    local remaining = duration - (GetTime() - firstSeen)
    VAD.Print("GetFirstSeenRemaining: " .. unit .. " '" .. debuffName .. "' elapsed=" .. string.format("%.1f", GetTime()-firstSeen) .. " duration=" .. duration .. " remaining=" .. string.format("%.1f", remaining))
    if remaining > 0 then
        return remaining
    end
    return nil
end

function VAD_GetFriendlyDebuffRemaining(unit, debuffTexture, debuffName)
    if unit == "player" then
        -- Try approach 1 first: exact engine data via GetPlayerBuff
        local exact = VAD_GetPlayerDebuffTimeByTexture(debuffTexture)
        if exact then
            VAD.Print("FriendlyRemaining: using GetPlayerBuff result " .. string.format("%.1f", exact) .. "s")
            return exact
        end
        VAD.Print("FriendlyRemaining: GetPlayerBuff returned nil, trying firstSeen")
    end
    -- Approach 2: first-seen tracking (all friendly units)
    return VAD_GetFirstSeenRemaining(unit, debuffTexture, debuffName)
end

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
-- frames.lua. Resets the swipe when the aura name in a slot changes or
-- when the player just cast the spell. On the "same debuff still running"
-- path, restores the overlay from stored tracking data if the shared frame
-- was repurposed while targeting something else (see notes below).
--
-- WHY THIS IS NEEDED:
-- TargetFrameDebuff1..16 are shared frames -- they always show whatever
-- the CURRENT target's debuffs are. The vadCD overlay is attached to these
-- same frames. When you switch to a different target (e.g. yourself), two
-- things can happen to the overlay on slot 1:
--   Case A (no debuffs on new target): button:IsShown() is false, we call
--     VAD_ApplyAuraSwipe with name=nil, which hides vadCD. When you
--     re-target the original enemy, the slot name hasn't changed so the
--     "no change" path does nothing -- the overlay stays hidden.
--   Case B (new target HAS a debuff): button is shown, we call
--     CooldownFrame_SetTimer with the new debuff's timer data, overwriting
--     cd.start/cd.duration. When you re-target the original enemy, the
--     "no change" path again does nothing -- the overlay now shows the
--     wrong timer (or hides if it expired).
-- Fix: store start+duration in trackTable[trackKey] and restore the
-- swipe from there on any re-visit where the name still matches.
function VAD_ApplyAuraSwipe(button, trackTable, trackKey, name, justCastByPlayer, exactTimeLeft)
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

    -- exactTimeLeft is supplied when target is the player themselves --
    -- real engine data via GetPlayerBuff/GetPlayerBuffTimeLeft. For all
    -- other targets we look up from the static/dynamic duration table.
    local duration
    if exactTimeLeft then
        duration = exactTimeLeft
    else
        duration = VAD_GetSpellDuration(name)
    end

    if not duration then
        if button.vadCD then
            button.vadCD:Hide()
        end
        trackTable[trackKey] = nil
        VAD.Print(trackKey .. ": saw '" .. name .. "' but no duration table entry for it")
        return
    end

    local cd = VAD_GetOrCreateCooldown(button)
    local track = trackTable[trackKey]

    if exactTimeLeft then
        -- Real engine data: keep swipe in sync with actual remaining time.
        local now = GetTime()
        local shouldReset = (not track) or track.name ~= name
        if not shouldReset and track.start and track.duration then
            local storedRemaining = (track.start + track.duration) - now
            -- Reset if remaining time has drifted significantly (re-application)
            shouldReset = math.abs(storedRemaining - exactTimeLeft) > 0.5
        end
        -- Also reset if the CD frame's own timer was overwritten while we
        -- were targeting something else (e.g. an enemy debuff's shorter timer
        -- replaced this debuff's timer on the shared button frame). This is
        -- the same check the non-exact path uses, and without it the overlay
        -- silently runs the wrong timer and hides when that timer expires.
        if not shouldReset then
            if not cd:IsShown() then
                shouldReset = true
            elseif track and track.start and cd.start ~= track.start then
                shouldReset = true
                VAD.Print(trackKey .. ": cd.start mismatch (was overwritten), restoring")
            end
        end
        if shouldReset then
            local now2 = GetTime()
            -- CooldownFrame_OnUpdateModel positions the swipe via:
            --   elapsed = GetTime() - this.start
            --   SetSequenceTime(0, elapsed * 1000)
            -- So passing start=now always restarts from 12 o'clock.
            -- Instead, reconstruct a virtual start time using the total
            -- static duration so the model seeks to the correct position:
            --   virtualStart = now - (totalDuration - exactTimeLeft)
            -- This makes elapsed = totalDuration - exactTimeLeft, placing
            -- the swipe exactly as far through as the debuff actually is.
            local totalDuration = VAD_GetSpellDuration(name)
            local virtualStart, virtualDuration
            if totalDuration and exactTimeLeft <= totalDuration then
                virtualStart = now2 - (totalDuration - exactTimeLeft)
                virtualDuration = totalDuration
            else
                -- No static duration or debuff exceeds it: best effort.
                virtualStart = now2
                virtualDuration = exactTimeLeft
            end
            trackTable[trackKey] = { name = name, start = virtualStart, duration = virtualDuration }
            CooldownFrame_SetTimer(cd, virtualStart, virtualDuration, 1)
            VAD.Print(trackKey .. ": self-debuff swipe synced for '" .. name .. "' (" .. string.format("%.1f", exactTimeLeft) .. "s left)")
        end
    elseif (not track) or track.name ~= name or justCastByPlayer then
        -- New debuff or confirmed re-application: start a fresh timer.
        local now = GetTime()
        trackTable[trackKey] = { name = name, start = now, duration = duration }
        CooldownFrame_SetTimer(cd, now, duration, 1)
        VAD.Print(trackKey .. ": swipe set for '" .. name .. "' (" .. duration .. "s)")
    else
        -- Same debuff still running. Restore overlay if it was hidden or
        -- its timer was overwritten while we targeted something else.
        local remaining = (track.start + track.duration) - GetTime()
        if remaining > 0 then
            if not cd:IsShown() or cd.start ~= track.start then
                CooldownFrame_SetTimer(cd, track.start, track.duration, 1)
                VAD.Print(trackKey .. ": swipe restored for '" .. name .. "' (" .. string.format("%.1f", remaining) .. "s left)")
            end
        else
            cd:Hide()
            trackTable[trackKey] = nil
        end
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
