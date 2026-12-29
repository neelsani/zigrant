# Zigrant

An original 5v5 tactical shooter written in **Zig 0.17.1**. You play
attack/defend rounds against bots, with a buy-phase economy, hitscan gunplay,
abilities, and a charge to plant or defuse.

Built on [sokol-zig](https://github.com/floooh/sokol-zig), which handles the window,
input, graphics and audio. It uses each platform's native graphics API: Metal on
macOS, D3D11 on Windows and OpenGL on Linux. One GLSL shader is compiled to every
backend at build time by sokol-shdc.

## Run

```sh
nix develop          # optional: gives you zig 0.17.1 (+ Linux deps)
zig build run -Doptimize=ReleaseFast
zig build test       # headless simulation tests (includes a full bot match)
```

## Controls

| Key | Action |
| --- | --- |
| WASD | move (stop moving for first-shot accuracy) |
| Shift | walk (silent: bots can't hear you) |
| Ctrl | crouch |
| Space | jump |
| LMB / RMB | fire / aim (scope on the Longshot) |
| R | reload |
| 1 / 2 | primary / sidearm |
| B | shop (buy phase), then number keys to buy |
| Q / E / C | Haze smoke / Flare flash / dash |
| F (hold) | plant (attack, on site) / defuse (defend) |
| G | drop the charge |
| Tab | scoreboard |
| Esc | pause; `-` / `=` change sensitivity |

## Rules

- 5v5, first to 7 rounds. Sides swap after round 6.
- Each round has a 15 s buy phase (behind spawn barriers) and 100 s of play.
- Attackers win by eliminating the defenders or by detonating the charge
  (40 s after the plant). Defenders win by eliminating the attackers before a
  plant, by defusing (7 s), or when time runs out.
- Economy: 3000 credits for a round win; 1900/2400/2900 on a loss streak;
  200 per kill; 300 for a plant.

## Code layout

| File | Purpose |
| --- | --- |
| `src/game.zig` | platform-independent simulation: rounds, economy, movement, shooting, abilities |
| `src/bots.zig` | bot AI; it emits the same `Cmd` a human produces |
| `src/map.zig` | ASCII level → collision boxes, raycasts, collide-and-slide, A* |
| `src/weapons.zig` | weapon stats and the shop |
| `src/render.zig` | sokol-gfx renderer (level mesh, characters, viewmodel, smokes, effects) |
| `src/hud.zig` | HUD, minimap, shop, scoreboard |
| `src/audio.zig` | procedurally synthesized sounds plus a small mixer |
| `src/main.zig` | window, input → `Cmd`, frame loop |

The simulation never touches sokol. Every agent (player or bot) is driven by
a `Cmd` per tick. That keeps the simulation ready for a later step: a
dedicated server running `game.zig` and clients sending `Cmd`s.

Dev switches: `ZIGRANT_AUTOSTART=1` skips the title screen.
`ZIGRANT_AUTOPILOT=1` lets the bot AI drive your character.

## Roadmap

- Windows / Linux builds: sokol already supports them. They need
  `zig build -Dtarget=x86_64-windows` / `x86_64-linux-gnu` testing (and on
  Linux, the X11/GL/ALSA dev packages from the nix shell).
- Networked multiplayer: an authoritative server, client prediction, and lag
  compensation for hitscan.
- More maps, agents with unique ability kits, wall penetration, and settings
  persistence.
