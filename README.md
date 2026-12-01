# miku-autocircle

Matcha (external) script that automatically hits Hatsune Miku's "press the key when the circle closes in" timing prompts.

## How it works

The game's handler (`PlayerGui.HUD.KeysFrame.MikuOsu1`, answering the `MikuCheck` RemoteFunction) spawns two `Img` labels in `KeysFrame`:

- a **circle** whose `TextLabel` shows the key to press
- a **ring** that shrinks linearly to `Size` scale `0.32`

A press counts if it is no more than 0.06 s early and inside the hit window. The script measures each ring's shrink rate every frame and taps the circle's key about 0.02 s before the ring reaches `0.32`.

## Usage

Run `miku_autocircle_matcha.lua` in Matcha while playing Miku.

A small bar at the top-center of the screen shows the script is running: it says `running` while idle, turns teal and says `ACTIVE` while the circle minigame is up, and counts presses.

Tuning (top of the file):

- `LEAD_TIME` - how early to press (game allows up to 0.06 s)
- `HOLD_TIME` - how long the key is held

## Assumptions

- Matcha's `keypress(vk)` / `keyrelease(vk)` take Windows virtual-key codes
- Circle labels are single letters/digits (arrows and space are also mapped)

Untested in-game.
