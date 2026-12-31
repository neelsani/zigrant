<h1 align="center">Zigrant</h1>

<p align="center">
  A 5v5 tactical shooter written from scratch in Zig.
  <br>
  <a href="https://zigrant.neels.dev">Play in your browser</a> ·
  <a href="#playing">Playing</a> ·
  <a href="#building">Building</a> ·
  <a href="https://git.neels.dev/neelsani/zigrant/releases/tag/latest">Download</a> ·
  <a href="docs/WEAPONS.md">Weapon data</a> ·
  <a href="#how-it-works">How it works</a>
</p>

<p align="center">
  <img src="docs/media/gameplay.gif" alt="A practice round of Zigrant: carrying the charge down a lane into a firefight" width="720">
</p>

Two teams of five, one side attacking and one defending. Attackers carry a
charge to one of two sites and plant it; defenders stop them or defuse it.
You buy guns and shields between rounds with money from the last one, and
every bullet is hitscan, so standing still and aiming is what wins fights.

There's no engine underneath. The game is about 19k lines of Zig on top of
[sokol](https://github.com/floooh/sokol) for the window, input, GPU and audio.
The server is authoritative and runs at 128 ticks per second, the client
predicts your movement, and shots are checked against where enemies were on
*your* screen. You can play against bots on your own machine, play online
(the browser and the desktop game share the same matches), or host a server
yourself.

The map, agents, guns, sounds, HUD and font are all made for this project. The
skeleton and animations the agents are skinned to, and a handful of textures,
are CC0; see [CREDITS.md](CREDITS.md).

## Playing

The quickest way to try it is in the browser: **<https://zigrant.neels.dev>**.
Practice runs inside the page against bots, with no account or connection
needed; Quick Play, Create Room and Join Room on the title screen go online.
It wants a desktop browser with WebGL2, a mouse and a keyboard; Esc releases
the mouse.

For the full game, grab the binary for your system from the
[latest release](https://git.neels.dev/neelsani/zigrant/releases/tag/latest):
Windows, Linux (x86_64) or macOS (Apple silicon). It's a single file with
everything inside. On macOS and Linux, `chmod +x` it first; macOS will also
want `xattr -d com.apple.quarantine` on it, since it isn't notarized. Or
[build it](#building) yourself.

```sh
./zigrant                        # title screen: practice, or online
./zigrant --practice             # straight into practice
./zigrant --online quick         # straight into an online match (or create, or a room code)
./zigrant-server --port 27015    # host a match on your network (bots fill the empty slots)
./zigrant --connect 192.168.1.20:27015 --name you
```

Practice mode gives you max money, a short buy phase, and instant restarts:
press Enter to reset the round whenever you like.

| Key | |
| --- | --- |
| WASD | move. You're only accurate when you've stopped, so tap the opposite key to stop quickly |
| Shift / Ctrl / Space | walk (silent), crouch, jump |
| Mouse 1 / Mouse 2 | fire / aim down sights (scope on snipers) |
| R | reload |
| 1 / 2 / 3 | primary, sidearm, knife |
| B | shop, during the buy phase |
| Q / E / C | smoke, flash, dash |
| F (hold) | plant or defuse |
| G | drop the charge |
| Y | inspect your gun |
| Tab | scoreboard |
| Esc | pause: sensitivity (`-` / `=`, Shift for big steps), X for crosshair, O for enemy highlight colour, V for skins |

### Online

Online matches are on `play.zigrant.neels.dev`, and the browser and desktop
versions play together. **Quick Play** drops you into the fullest public
match with room for you. **Create Room** starts a private one and shows its
five-letter code (on the minimap and in the pause menu); friends type it
under **Join Room**. Bots fill whatever slots people don't. Q in the pause
menu leaves.

Sign in (N on the title screen) with an id.neels.dev account to keep a
record. The browser goes through the usual login page; the desktop game opens
your browser and shows a code to confirm. Signed in, every finished match
gives XP, and public matches move your rank, from FLINT through COPPER,
COBALT, QUARTZ, OBSIDIAN and AURORA to ZENITH. Levels unlock skin tiers for
online play (practice has them all). P shows your profile and last 20
matches; L signs out. Without an account you can still play online, you just
don't earn anything.

The scoreboard (Tab) shows kills, deaths, assists, damage per round and
headshot percentage, and the end of a match sums up yours.

To run your own lobby, which takes WebSocket clients at `/play`:

```sh
./zigrant-server --lobby --ws 0.0.0.0:8080 --data ./players   # --no-udp for WebSockets only
./zigrant --server ws://your-host:8080/play                    # or ?server= on the web build
```

`--data` turns on accounts (checked against id.neels.dev). Put a TLS proxy in
front for `wss://`; the flake has a NixOS module for it
(`nixosModules.server`).

### Aim that carries over

Sensitivity uses 0.07° of yaw per mouse count and a fixed 103° horizontal FOV,
the same as Valorant, so a Valorant sensitivity works here unchanged
(`--sens 0.4`, or in the pause menu) and your flicks travel the same distance.
Coming from a game that uses 0.022° per count (CS, Apex), multiply your
sensitivity there by 0.314. Scoped sensitivity is separate (`--scoped-sens`). Settings are saved
to `~/.zigrant_settings`.

### Guns

There are twenty guns and a knife across sidearms, SMGs, shotguns, rifles,
snipers and machine guns. Each one has its own damage falloff, fire rate,
spread, recoil, penetration and movement speed. The numbers and where they
came from are in [docs/WEAPONS.md](docs/WEAPONS.md).

<p align="center">
  <img src="docs/media/shop.jpg" alt="The buy menu" width="49%">
  <img src="docs/media/scope.gif" alt="Scoping in with a sniper" width="49%">
</p>

Moving while you shoot makes you inaccurate, and so does jumping. Landing from
a jump costs you a moment of accuracy too. Rifles have an open sight when you
aim; anything with 1.5x zoom or more goes to a full scope.

### Skins

Skins are purely cosmetic. Each collection changes the gun's finish and trim,
and the higher tiers add glowing trim, coloured tracers and muzzle flashes, an
extra layer on the gunshot sound, kill sounds that rise with each kill in a
round, a kill banner, and an effect when your kill ends the round. Open the
collection from the title screen or the pause menu with V. Everyone in the
match sees what you equip.

<p align="center">
  <img src="docs/media/collection.jpg" alt="The skin collection screen" width="720">
</p>

## Building

You need [Zig 0.17.1](https://ziglang.org/download/). Nix users can get it, and
the Linux libraries, from the dev shell.

```sh
nix develop                          # optional
zig build -Doptimize=ReleaseFast     # zig-out/bin/zigrant and zigrant-server
zig build test                       # simulation, protocol, and real UDP client/server tests
```

On Linux you'll need the X11, GL and PulseAudio (or PipeWire's Pulse shim)
development packages. The dev shell has them.

With Nix you can also build packages that run the tests as part of the build:

```sh
nix build               # this machine (macOS or Linux)
nix build .#windows     # zigrant.exe and zigrant-server.exe, cross-compiled
nix build .#portable    # Linux binaries that run outside Nix (glibc 2.36+)
nix build .#server      # just zigrant-server (zig build -Dserver-only)
```

For the browser:

```sh
zig build -Dtarget=wasm32-emscripten -Doptimize=ReleaseFast   # zig-out/web/
nix build .#web                                                # same, with nixpkgs' emscripten
```

The first plain `zig build` for the web downloads the Emscripten SDK into
`zig-pkg/`. Open `zigrant.html` through a local web server (browsers won't
load the `.wasm` from `file://`); `?practice&autopilot` on the URL passes
those flags.

The sculpted agents and weapons aren't embedded in the web build: they
install next to the page under `art/`, and the game fetches them after it
starts, drawing the mannequin and the simple gun until each file arrives.
That keeps every file under the static host's per-file cap (Cloudflare's is
25 MiB).

Graphics go through Metal on macOS, Direct3D 11 on Windows, OpenGL 4.1 on
Linux and WebGL2 in the browser. One set of GLSL shaders is compiled for all
of them at build time. In the browser there are no UDP sockets or threads, so
the client and the practice server run in the same page and pass packets
through in-memory queues (`src/shared/net/udp.zig`); the game code is the same.
Online, the browser and the desktop game both send the same packets over a
WebSocket (`src/client/ws_client.zig`, `src/server/ws.zig`).

CI runs on every push (`.forgejo/workflows/ci.yaml`). When `main` changes it
replaces the `latest` release and deploys the browser build to
zigrant.neels.dev (a Cloudflare Worker serving static files, `wrangler.jsonc`). The macOS binary is built on GitHub's macOS
runners by the mirror (`.github/workflows/release.yml`).

The canonical repository is <https://git.neels.dev/neelsani/zigrant>.
<https://github.com/neelsani/zigrant> is a read-only mirror, so send issues
and patches to git.neels.dev.

## Art

The ten agents (Kestrel, Moth, Basalt, Juniper, Wren, Vex, Cinder, Halcyon,
Rook and Sable) and the first-person models of all 21 weapons are sculpted in
code. `tools/agentgen` describes each one as layers of signed distance
fields (the body, then clothes, gear, hair as flattened locks, panels and
trims), meshes every layer with marching cubes, cuts the triangles exactly
where one layer meets another so colour edges stay crisp, and paints each
vertex (colour, roughness, ambient occlusion). Agents are skinned to the
CC0 rig's skeleton and play its animations on the GPU.

```sh
nix develop .#art                      # Python with numpy, scipy, scikit-image, pymeshlab, pillow
cd tools/agentgen
python3 build.py ../../assets/characters/mannequin.glb ../../assets/characters/agents Kestrel Vex
python3 pack.py ../../assets/characters/agents/*.glb    # 16-bit positions, smaller download
python3 props.py ../../assets/props halberd sting        # weapons (PROP_FACES scales the triangle budget)
```

Debug views for looking at the art (desktop build):

| Variable | |
| --- | --- |
| `ZIGRANT_DEBUG_AGENT=<i>,<orbit°>,<zoom 0..2>` | one agent on a turntable |
| `ZIGRANT_DEBUG_CAM=x,y,z,yaw°,pitch°` | a fixed camera anywhere on the map |
| `ZIGRANT_DEBUG_WEAPON=<id>` | that weapon's first-person model (with `ZIGRANT_AUTOSTART=1`) |
| `ZIGRANT_DEBUG_SWING=1` | repeat the knife swing |
| `ZIGRANT_DEBUG_ADS=<weapon>` | buy that weapon and hold aim (with `--practice`) |
| `ZIGRANT_DEBUG_YAW=<degrees>` | turn the view this far at each round start |
| `ZIGRANT_DEBUG_MOTION=1` | with `ZIGRANT_DEBUG_AGENT`: the agent fires and hops on a loop |

## How it works

The server owns the game. Clients send their inputs 128 times a second and get
snapshots back 64 times a second. A few details:

- **Prediction.** Your client runs the exact same movement code as the server
  (`stepAgent` in `src/shared/game.zig`), so you move the instant you press a
  key. When a snapshot arrives the client rewinds to the server's answer and
  replays the inputs it hasn't heard back about yet. Small differences get
  smoothed out instead of snapping.
- **Lag compensation.** Every input carries the server tick you were looking
  at. When you fire, the server moves everyone back to where they were on your
  screen (up to 250 ms) before checking the hit.
- **Matching spread.** Random spread is seeded from the input's sequence number,
  so the tracer your client draws right away goes where the server's shot went.
- **Reliable events.** Kills, shots, plants and so on ride along in every
  snapshot until you acknowledge them, so nothing gets lost to a dropped packet.
  Each input packet also repeats your last 8 inputs for the same reason.
- **Interpolation.** Other players are drawn about 40 ms behind, between two
  snapshots, so they move smoothly.

Bots produce the same input commands a player does, so humans can take over a
bot's slot mid-match and a player who leaves gets a bot back.

| Path | |
| --- | --- |
| `src/shared/game.zig` | the simulation: movement, guns, rounds, economy |
| `src/shared/bots.zig` | bot AI |
| `src/shared/weapons.zig` | gun stats and the shop |
| `src/shared/skins.zig` | skin collections |
| `src/shared/map.zig` | the map from an ASCII layout, collision, raycasts, pathfinding |
| `src/shared/net/` | byte codec, message formats, UDP sockets |
| `src/server/` | tick loop, client handling, and the dedicated server binary |
| `src/client/net_client.zig` | prediction, reconciliation, interpolation |
| `src/client/render.zig`, `gfx/` | renderer, map geometry, agents, weapon models |
| `tools/agentgen/` | the agent and weapon sculpting pipeline (Python) |
| `src/client/hud.zig`, `audio.zig` | HUD and synthesized sound |
| `src/client/main.zig` | window, input, settings |

The server doesn't link any graphics code.

## Status

It's playable, and a full match against bots works. Things that aren't done
yet:

- There's one map, and one ability kit everyone shares.
- The server sends every player's position to every client (no fog of war),
  and snapshots aren't delta-compressed.
- Online play goes over WebSockets (TCP), so a lost packet holds up the ones
  behind it; there's no UDP path to the hosted lobby yet. There's also no
  server browser beyond Quick Play and room codes.
- The Windows build cross-compiles in CI but hasn't had much play time on real
  Windows machines.
- Some movement and recoil numbers are fitted by hand rather than measured.
  [docs/WEAPONS.md](docs/WEAPONS.md) says which.

For debugging, `--autopilot` hands your player to the bot AI. The GIFs above
were recorded that way.
