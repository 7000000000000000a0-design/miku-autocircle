# miku-autocircle

Matcha (external) script that automatically hits Hatsune Miku's "press the key when the circle closes in" timing prompts.

## Usage

Run in Matcha while playing Miku:

```lua
loadstring(httpget("https://raw.githubusercontent.com/7000000000000000a0-design/miku-autocircle/main/miku_autocircle_matcha.lua"))()
```

A bar at the top-center of the screen shows the version, whether the minigame is active, and press/miss counts. Starting a new copy stops the previous one (v6+).

## How it works

Miku has two timing minigames with identical rules: `HUD.KeysFrame.MikuOsu1` (`MikuCheck`) and the centered `HUD.MikuFrame.MikuOsu` (`MikuCheck2`). The script handles both. Each one spawns a **circle** (its `TextLabel` shows the key) and a **ring** at the same spot. The ring shrinks linearly; a press counts if it is at most 0.06 s early or inside the short window after the ring finishes.

Matcha is an external reader, so the script works within its limits:

- `AbsoluteSize` reads as 0, so timing comes from `AbsolutePosition`: the ring's corner slides toward the circle's corner, and the gap between them shows how close the ring is to finishing (~8.3 px at the end on a 1080p screen, scaled by resolution).
- Matcha returns a new object on every read, so notes aren't tracked individually. Per spot, the script counts rings ~3 px from finishing and presses once per ring.
- Matcha can show stale data for recycled objects, so `Name` isn't trusted and the child list is read with both `GetChildren` and `GetDescendants`.

## Tuning

- `LEAD_TIME` / `FIRE_EXTRA_RATIO` - how early to press
- `HOLD_TIME` - how long the key is held
- `DEBUG` - writes a log to `<matcha workspace>/miku_ac_log_<version>.txt`
