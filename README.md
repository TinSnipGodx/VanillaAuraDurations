# VanillaAuraDurations

A from-scratch addon for unmodified WoW 1.12.1 (built and tested in mind for **Kronos**) that shows a cooldown swipe + numeric countdown (e.g. `1.5`) on your current enemy target's debuffs — Gouge, Rend, Sunder Armor, and so on. It only touches the Target Frame's debuff icons; it does not track your own buffs/debuffs or party members.

It is **not** a port of the modern "ClassicAuraDurations" addon — that one depends on the structured combat log (`COMBAT_LOG_EVENT_UNFILTERED`) which does not exist in 1.12. This addon instead drives vanilla's own (much older) swipe widget directly.

## Install

Copy the `VanillaAuraDurations` folder into `World of Warcraft\Interface\AddOns\`, so you end up with `Interface\AddOns\VanillaAuraDurations\VanillaAuraDurations.toc`. No other dependencies, no SavedVariables, nothing else to configure.

## How it works, and how accurate it is

Vanilla's `UnitDebuff` never exposes a name, spell ID, or duration for anyone but yourself — only a texture, stack count, and debuff type. To work around that, the addon reads each debuff's name off a hidden tooltip and looks its duration up. There are two sources for that duration, checked in order:

1. **Talent-aware, live-computed.** A few spells (currently just Gouge) have their duration extended by a talent. Since your own talent ranks are always known to the client (`GetTalentInfo()` works regardless of whether the talent pane is open), the addon computes these for real — e.g. Gouge becomes `4 + (Improved Gouge rank * 0.5)`, so it tracks correctly even if you respec. See `VAD.DynamicDurations` in `core.lua`.
2. **Static lookup table.** Everything else comes from `SpellDurations.lua`, a ~1,500-entry table adapted from the old Kronos-era community addon *EnemyBuffTimersVanilla*, plus `UserOverrides.lua` for your own corrections/additions (loads after the main table, so it won't get overwritten if that file is ever replaced).

The swipe resets whenever the debuff's name in a given icon slot changes, which reliably catches new applications but can miss a same-debuff refresh that happens before the old one expires (the icon slot doesn't change, so there's nothing to detect). Casting via `/cast` or a macro nudges accuracy further, since the addon catches that cast and forces a reset; plain action-bar clicks aren't hooked (vanilla's `UseAction` hook is known to be unreliable and error-prone, per the old SpellTimer/EnemyBuffTimersVanilla authors' own notes, so it was left out rather than risk Lua errors).

Any debuff not in the table simply shows no swipe (rather than a wrong one).

## Adding/correcting durations

Add new entries or fix existing ones in `UserOverrides.lua` (don't edit `SpellDurations.lua` directly, so your changes survive if that file is ever updated):

```lua
VAD_SpellDurations["Some Spell Name"] = 30  -- seconds
```

## Troubleshooting

If a swipe isn't showing up where you expect one, type `/vad debug` in chat to toggle diagnostic messages. With it on, you'll see a chat line every time the addon reads a target debuff slot, telling you either that it set a swipe, that it saw a name with no matching table entry, or that it couldn't read a name off the tooltip at all. Toggle it off again with the same command once you're done.

## Known limitations

- No spell-rank awareness (besides the one talent-aware case above) — duration is looked up by name only.
- Same-debuff re-application before expiry won't always reset the timer unless cast via name (see above).
- Target identity is tracked by name + level (vanilla has no `UnitGUID`), so two identically-named, identically-leveled mobs in the same icon slot at the same moment could theoretically be confused. Rare in practice.
