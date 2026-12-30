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
nix develop                              # optional: zig 0.17.1 (+ Linux deps)
zig build -Doptimize=ReleaseFast         # builds zig-out/bin/zigrant and zigrant-server
zig build test                           # sim, protocol, and real-UDP client/server tests

# practice against bots (client hosts a local server in-process)
./zig-out/bin/zigrant

# dedicated server + clients
./zig-out/bin/zigrant-server --port 27015 --difficulty hard
./zig-out/bin/zigrant --connect 192.168.1.20:27015 --name Neel
```

Nix packages (CI builds the Linux ones; tests run in the build):

```sh
nix build               # native client + server (macOS or Linux), runs zig build test
nix build .#windows     # cross-compiled zigrant.exe / zigrant-server.exe
nix build .#portable    # Linux binaries without /nix/store paths (release tarball)
```

CI is in `.forgejo/workflows/ci.yaml`; each push to `main` replaces the `latest` release.


Humans who join take over bot slots; leavers are replaced by bots.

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

## Networking model

- **Authoritative server** at 128 ticks/s. Snapshots go out at 64 Hz. Each one
  carries quantized world state, your own full-precision state, and every game
  event you haven't acknowledged yet (events are delivered reliably and in order).
- **Client prediction**: your agent runs the same `stepAgent` code locally.
  On each snapshot the client rewinds to the server's state and replays
  unacknowledged inputs. Small corrections are smoothed out visually.
- **Deterministic spread**: shot spread is seeded by the command's sequence
  number, so the tracer you see instantly matches the server's hit test.
- **Lag compensation**: every command carries the server tick you were looking
  at. The server rewinds enemy hitboxes (up to 250 ms) before resolving your shot.
- **Interpolation**: other players are rendered about 40 ms in the past,
  between two snapshots.
- **Input buffering**: the server reports how many of your commands it has
  queued. The client nudges its tick clock so that about one stays buffered,
  which keeps latency low without stutter.
- Each input packet repeats the last 8 commands, so one lost packet costs nothing.

## Code layout

| Path | Purpose |
| --- | --- |
| `src/shared/game.zig` | authoritative simulation; `stepAgent` is shared with client prediction |
| `src/shared/bots.zig` | bot AI (emits the same `Cmd` a human sends) |
| `src/shared/map.zig` | ASCII level → collision boxes, raycasts, collide-and-slide, A* |
| `src/shared/weapons.zig` | weapon stats and the shop |
| `src/shared/net/` | `wire` (byte codec), `protocol` (messages and snapshots), `udp` (sockets) |
| `src/server/` | `server.zig` (tick loop, clients, jitter buffer) and `main.zig` (dedicated binary) |
| `src/client/net_client.zig` | connection, prediction/reconciliation, interpolation, events |
| `src/client/render.zig`, `hud.zig`, `audio.zig` | presentation |
| `src/client/main.zig` | window, input, session management |

The server binary has no graphics dependency.

Dev flags: `--practice` skips the title screen, and `--autopilot` lets the bot
AI drive your agent (handy for soak tests).

## Roadmap

- Windows / Linux builds: sokol already supports them. They need
  `zig build -Dtarget=x86_64-windows` / `x86_64-linux-gnu` testing (and on
  Linux, the X11/GL/ALSA dev packages from the nix shell).
- Server-side fog of war (don't send hidden enemies), delta-compressed
  snapshots, and a match lobby and server browser.
- More maps, agents with unique ability kits, wall penetration, and settings
  persistence.
