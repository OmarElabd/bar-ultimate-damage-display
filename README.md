# Hit Indicators

A [Beyond All Reason](https://www.beyondallreason.info/) widget that shows floating damage numbers when units are hit, colored by **what kind of hit it was**.

| Type | Default color | Meaning |
|---|---|---|
| Flank | Gold | Hit from a side the unit wasn't guarding. BAR's flanking bonus gives up to 2x damage. Labeled `FLANK x1.8`. |
| Strong vs armor | Orange | The weapon does at least 1.5x its default damage to this unit's armor class, e.g. anti-air against aircraft. |
| Weak vs armor | Purple | The weapon does about 2/3 or less of its default damage to this armor class, e.g. a ground gun against aircraft. |
| Splash | Pink | Caught in a blast aimed elsewhere. `SPLASH 40%` means 40% of a direct hit. |
| Reduced | Grey | Less than 75% of expected damage with no blast to explain it, mostly buildings with closed armor. |
| EMP | Cyan | Paralyzer damage. |
| Normal | White | Full damage, no modifiers. |

Hits of the same type on the same unit within about a third of a second add up into one number, so flamethrowers and beam lasers show a total instead of a wall of small numbers.

## Whose hits you see

The engine only gives widgets hit events for units they're allowed to read:

- **Playing:** hits on your own units, plus allies' units if that option is on.
- **Spectating with full view / replays:** every unit.

## Install

Copy `gui_hit_indicators.lua` into your BAR data folder:

```
<BAR data>/LuaUI/Widgets/gui_hit_indicators/gui_hit_indicators.lua
```

Then enable **Hit Indicators** in the widget list (or run `/luaui reload` in game).

## Options

Under **Settings → Plugin → Hit Indicators**, all saved between games:

- An on/off toggle and a color choice for each hit type (all on by default)
- Allied players' units
- Hit type labels
- Text size
- Duration
- Minimum damage shown (checked after rapid hits are added up)
- Flank threshold (default 1.2x)

## How it works

Nothing about specific units is hard-coded. Damage tables, armor classes, blast radius and falloff, beam duration and flanking settings are all read from `UnitDefs` / `WeaponDefs` when the game loads, so new or rebalanced units work as they are.

For each hit it compares the final damage with what the weapon should deal to that armor class:

- **Weapon:** BAR's widget handler doesn't pass the weapon to widgets, so it's worked out from the attacker (`Spring.GetUnitLastAttacker`). Of the attacker's weapons, it picks the one whose damage best explains the hit.
- **Engine damage rules:**
  - Beam lasers split their damage over every frame of their beam time, and lose up to half of it toward max range.
  - Weapons with `dynDamageExp` lose damage over distance.
  - Every hit is an explosion: the unit hit directly takes full damage, and others in the radius take `(R - d) / (R - d * edgeEffectiveness)` of it.

### Limits

- Hits show as plain white numbers when the attacker isn't visible, when it died while its shot was in flight, or when none of its weapons fit (e.g. cluster sub-munitions).
- When two of a unit's weapons could both explain a hit, it picks the one closest to normal damage, so a few real flanks are missed.
- Weapons with `edgeEffectiveness = 1` splash at full damage, so their splash can't be told apart from a direct hit.
- A flank on a splash hit can cancel out (1.5x × 60% ≈ 0.9x) and read as normal.
- A closed building hit by a blast weapon reads as Splash.

## License

GNU GPL v2 or later. See [LICENSE](LICENSE).
