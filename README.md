# Ultimate Damage Display

A [Beyond All Reason](https://www.beyondallreason.info/) widget that shows floating damage and healing numbers, with hits colored by **what kind of hit it was**, and HP numbers beside health bars.

| Type | Default color | Meaning |
|---|---|---|
| Flank | Gold | Hit from a side the unit wasn't guarding. BAR's flanking bonus gives up to 2x damage. Labeled `FLANK x1.8`. |
| Strong vs armor | Gold | The weapon does at least 1.5x its default damage to this unit's armor class, e.g. an LLT against a commander. Labeled with that multiplier, e.g. `x1.5` (`x100+` when the weapon does next to nothing by default). Never shown for hits on aircraft, since that's what anti-air is for. |
| Weak vs armor | Grey | The weapon does about 2/3 or less of its default damage to this armor class, e.g. a ground gun against aircraft. |
| Splash | Yellow | Caught in a blast aimed elsewhere. `SPLASH (40%)` means 40% of a direct hit. |
| Reduced | Grey | A building with its armor closed, or less than 75% of expected damage for a reason the widget can't see. |
| EMP | Cyan | Paralyzer damage. |
| Normal | White | Full damage, no modifiers. |
| Healing | Green | `+120`: health a unit regained from repair, regeneration or healing. Not shown for buildings, for units in their first 2 seconds (just built, spawned, resurrected, given or taken), or for idle regeneration under 2% of max health per second. |

Labels combine, e.g. `240 FLANK x2.0 SPLASH (40%)`. Hits on walls (dragon's teeth, fortification walls) show no numbers. Hits of the same type on the same unit within about a third of a second add up into one number, so flamethrowers and beam lasers show a total instead of a wall of small numbers.

Damage numbers get smaller as you zoom out: full size up to a camera distance of about 1200, then in proportion to distance, down to 40%. Zoomed out, only big numbers show: the minimum rises with camera distance, up to the **Zoomed-out minimum** (500 by default).

## HP numbers

Damaged units get their HP, e.g. `734/1000`, just right of BAR's health bar (BAR's own % stays on the left). The numbers:

- Follow the built-in **Health Bars** settings (scale, thickness, variable sizes, display when GUI hidden), and use its defaults when it's turned off, so they show either way.
- Hide when the bar does: full health, units under construction, enemy units whose damage is hidden.
- Are sized to the bar and fade with it, so they only appear once you're zoomed in enough to read them. **HP number size** makes them bigger and readable from further out.

Damage and healing numbers start just above the health bar, so the two don't overlap.

## Whose hits you see

The engine only gives widgets hit events for units they're allowed to read:

- **Playing:** hits and healing on your own units, plus allies' units if that option is on.
- **Spectating with full view / replays:** every unit.

## Install

Copy `gui_ultimate_damage_display.lua` into your BAR data folder:

```
<BAR data>/LuaUI/Widgets/gui_ultimate_damage_display/gui_ultimate_damage_display.lua
```

Then enable **Ultimate Damage Display** in the widget list (or run `/luaui reload` in game).

## Options

Under **Settings → Plugin → Ultimate Damage Display**, all saved between games:

- An on/off toggle and a color choice for each hit type and for healing (all on by default)
- Allied players' units
- Hit type labels
- Fewer numbers when zoomed out
- HP numbers on health bars, Show max HP, HP number color, HP number size
- Text size
- Duration
- Minimum shown (checked after rapid hits are added up)
- Zoomed-out minimum (default 500)
- Flank threshold (default 1.2x)

## How it works

Nothing about specific units is hard-coded. Damage tables, armor classes, blast radius and falloff, beam duration and flanking settings are all read from `UnitDefs` / `WeaponDefs` when the game loads, so new or rebalanced units work as they are.

For each hit it compares the final damage with what the weapon should deal to that armor class:

- **Weapon:** BAR's widget handler doesn't pass the weapon to widgets, so it's worked out from the attacker (`Spring.GetUnitLastAttacker`). Of the attacker's weapons, it picks the one whose damage best explains the hit.
- **Engine damage rules:**
  - Beam lasers split their damage over every frame of their beam time, and lose up to half of it toward max range.
  - Weapons with `dynDamageExp` lose damage over distance.
  - Every hit is an explosion: the unit hit directly takes full damage, and others in the radius take `(R - d) / (R - d * edgeEffectiveness)` of it.
- **Flanking and closed armor** are read from the unit itself (`Spring.GetUnitFlanking`, `Spring.GetUnitArmored`) and divided out exactly, so the splash share is the same whichever side a hit comes from.
- **Healing** has no engine event for widgets: the health of units on screen is sampled four times a second, damage taken in between is added back, and the rise is shown once a second.

### Special weapons

Checked against every BAR unit's weapons and the game's damage gadgets. These are matched too:

- Cluster munitions, split rockets and other submunitions or alternate weapons of the attacker
- The attacker's death and self-destruct explosions (only while it is dying)
- Chain lightning forks and burning ground (napalm) ticks: shown as plain numbers, since they are raw damage
- Torpedoes and depth charges hitting land targets: shown as RESISTED
- Commander D-Gun against commanders: the game sets fixed damage there, so no FLANK or SPLASH

Mounted weapons only count if the target is within their range.

### Limits

- Hits show as plain white numbers when the attacker isn't visible, when it died while its shot was in flight, or when none of its weapons fit (e.g. cluster sub-munitions).
- When two of a unit's weapons could both explain a hit, it picks the one closest to normal damage. In a simulated run over every BAR unit, 65 of 539 real 40% splashes (12%, all from units with several weapons) were read as a hit from another weapon. Direct hits got no false labels.
- Weapons with `edgeEffectiveness = 1` splash at full damage, so their splash can't be told apart from a direct hit.
- Healing is only tracked for units on screen, so a unit repaired off screen shows nothing when you scroll back to it.

## License

GNU GPL v2 or later. See [LICENSE](LICENSE).
