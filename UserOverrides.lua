--[[
VanillaAuraDurations: personal overrides

SpellDurations.lua has base/no-talent durations. A handful of vanilla
spells have their duration extended by a talent. Where possible (like
Gouge), core.lua now computes those LIVE from your actual talent rank via
GetTalentInfo() -- see VAD.DynamicDurations in core.lua -- so nothing
needs to be hardcoded here for those anymore.

For anything else you want to correct or add that isn't talent-driven,
put it here instead of editing SpellDurations.lua directly, so it doesn't
get lost if that file is ever regenerated/updated.

Usage: VAD_SpellDurations["Spell Name"] = seconds
]]

