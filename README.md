# VanillaAuraDurations

A from-scratch addon for unmodified WoW 1.12.1 (built and tested for **Kronos**) that shows a cooldown swipe + 1-decimal-place numeric countdown (e.g. `1.5`) on debuff icons in the Target Frame — enemy targets, yourself, and party members.

It is **not** a port of the modern "ClassicAuraDurations" addon — that one depends on the structured combat log (`COMBAT_LOG_EVENT_UNFILTERED`) which does not exist in 1.12. This addon drives vanilla's own swipe widget directly and reads debuff names off a hidden scanning tooltip, since `UnitDebuff` in 1.12 never exposes a name or duration for any unit.

## Install

Copy the `VanillaAuraDurations` folder into `World of Warcraft\Interface\AddOns\`, so you end up with `Interface\AddOns\VanillaAuraDurations\VanillaAuraDurations.toc`. No other dependencies, no SavedVariables, nothing to configure.

## How it works

**Enemy targets** — the addon hooks `TargetDebuffButton_Update` and reads each visible debuff slot's name via a hidden tooltip. It looks the duration up from two sources:

1. **Talent-aware, live-computed.** Two talents across all of vanilla 1.12 actually extend a named debuff's duration on an enemy target (all nine class trees were checked):
   - **Rogue — Improved Gouge** (Combat 3/3): base 4s + 0.5s per rank, max 5.5s
   - **Mage — Permafrost** (Frost 3/3): adds +1s per rank to chill effects (Cone of Cold, Frostbolt slow), base 8s → max 11s

   Both are computed live via `GetTalentInfo()` so they update automatically on respec.

2. **Static lookup table.** Everything else comes from `SpellDurations.lua` (~1,500 entries adapted from *EnemyBuffTimersVanilla*) and `UserOverrides.lua` for personal corrections.

The swipe resets when the debuff name in a slot changes (new application). Casting via `/cast` or a macro also forces a reset. Plain action-bar clicks aren't hooked — vanilla's `UseAction` is known to be error-prone in addon hooks, so it was left out.

**Yourself and party members** — when you target yourself or a party member, the addon tries to show accurate remaining time rather than restarting from the full duration. Two methods are used:

1. **`GetPlayerBuff` scan** (self only): scans the player's own harmful-aura slots by texture match and calls `GetPlayerBuffTimeLeft` for the exact engine-tracked remaining time.
2. **`UNIT_AURA` first-seen tracking** (self + party1–4): a background frame listens for `UNIT_AURA` events and records the exact time each new debuff texture first appears on the player or a party member. Remaining time is then computed as `staticDuration − (now − firstSeenTime)`. The scan is deferred one frame to avoid a vanilla timing quirk where `UNIT_AURA` can fire before `UnitDebuff` reflects the new state.

Note: if a party member already had a debuff before you joined the party or before the session started, the timer will start from the full static duration on first targeting — there is no API in 1.12 to retrieve remaining time for arbitrary units after the fact.

Any debuff not in the lookup table shows no swipe rather than a wrong one.

## Adding/correcting durations

Edit `UserOverrides.lua` rather than `SpellDurations.lua` directly, so your corrections survive if the main table is ever updated:

```lua
VAD_SpellDurations["Some Spell Name"] = 30  -- seconds
```

## Troubleshooting

Type `/vad debug` to toggle diagnostic chat messages. With it on, the addon prints what it reads from each debuff slot, which timing path fired, what remaining time was returned, and when the overwrite-detection logic restored a swipe after a target switch.

## Known limitations

- Duration is looked up by spell name only — no rank awareness (except the two talent-aware cases above).
- Same-debuff re-application before expiry won't always reset the timer unless cast via name/macro.
- Target identity for enemies is tracked by name + level (vanilla has no `UnitGUID`), so two identically-named, same-level mobs in the same debuff slot at the same moment could theoretically be confused. Rare in practice.
- Party member debuff timing is only accurate from the moment the debuff first appears during your current session.
