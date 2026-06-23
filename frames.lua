--[[
VanillaAuraDurations
frames.lua: Target Frame debuffs only.

This addon is scoped to exactly one thing: showing how long is left on
the debuffs you (or anyone) have on your current enemy target -- e.g.
Gouge, Rend, Sunder Armor. It does not touch your own buffs/debuffs or
party members.

UnitDebuff in 1.12 only ever returns texture/stack/type, never a name,
spell id, or timer, so this is necessarily best-effort: we read the
debuff's name off a scanning tooltip, look its duration up (see core.lua
for the talent-aware lookup and the static VAD_SpellDurations table), and
reset the swipe whenever the name in a given icon slot changes (a
reasonably reliable signal for "this is a new application"). Recasting
the same debuff on the same target before it expires won't always reset
the timer unless it was cast via CastSpellByName (see core.lua) -- this
is a known limitation shared by every addon of this style going back to
the original Vanilla days (e.g. SpellTimer, EnemyBuffTimersVanilla).
]]

local function VAD_UpdateTargetFrameSwipes()
    if not UnitExists("target") then
        return
    end

    local targetKey = (UnitName("target") or "?") .. "#" .. (UnitLevel("target") or "?")

    -- For friendly targets (self, party) we track first-seen time via
    -- UNIT_AURA events in core.lua, so we can compute accurate remaining
    -- time rather than restarting from the full static duration.
    -- "player" and "party1".."party4" are the covered friendly unit IDs.
    local friendlyUnit = nil
    if UnitIsUnit("target", "player") then
        friendlyUnit = "player"
    else
        for i = 1, 4 do
            local partyUnit = "party" .. i
            if UnitExists(partyUnit) and UnitIsUnit("target", partyUnit) then
                friendlyUnit = partyUnit
                break
            end
        end
    end

    for i = 1, MAX_TARGET_DEBUFFS do
        local button = getglobal("TargetFrameDebuff" .. i)
        local name = nil
        local friendlyTimeLeft = nil
        if button and button:IsShown() then
            local debuffTexture = UnitDebuff("target", i)
            name = VAD_GetAuraName("target", i, true)
            if not name then
                VAD.Print("target debuff slot " .. i .. " is shown but tooltip name scan returned nothing")
            elseif friendlyUnit then
                friendlyTimeLeft = VAD_GetFriendlyDebuffRemaining(friendlyUnit, debuffTexture, name)
            end
        end
        local justCast = name and VAD.RecentCast == name
        VAD_ApplyAuraSwipe(button, VAD.TargetTrack, targetKey .. "_D" .. i, name, justCast, friendlyTimeLeft)
    end

    -- The "just cast this" hint is only valid for the one pass right after
    -- the cast goes out.
    VAD.RecentCast = nil
end

local Orig_TargetDebuffButton_Update = TargetDebuffButton_Update
TargetDebuffButton_Update = function()
    Orig_TargetDebuffButton_Update()
    VAD_UpdateTargetFrameSwipes()
end
