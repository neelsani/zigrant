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
  <img src="docs/media/gameplay.gif" alt="A round of Zigrant: holding an angle, a headshot, then a firefight" width="720">
</p>

Two teams of five, one side attacking and one defending. Attackers carry a
charge to one of two sites and plant it; defenders stop them or defuse it.
You buy guns and shields between rounds with money from the last one, and
every bullet is hitscan, so standing still and aiming is what wins fights.

There's no engine underneath. The game is about 15k lines of Zig on top of
[sokol](https://github.com/floooh/sokol) for the window, input, GPU and audio.
The server is authoritative and runs at 128 ticks per second, the client
predicts your movement, and shots are checked against where enemies were on
*your* screen. You can play against bots on your own machine or host a server
for friends on your network.

The map, guns, sounds, HUD and font are all made for this project. The
character rig and a handful of textures are CC0; see [CREDITS.md](CREDITS.md).

## Playing

The quickest way to try it is in the browser: **<https://zigrant.neels.dev>**.
That's practice against bots, with the server running inside the page, so
it doesn't need an account or a connection to anything. It wants a desktop
browser with WebGL2, a mouse and a keyboard; Esc releases the mouse.

For the full game, grab the binary for your system from the
[latest release](https://git.neels.dev/neelsani/zigrant/releases/tag/latest):
Windows, Linux (x86_64) or macOS (Apple silicon). It's a single file with
everything inside. On macOS and Linux, `chmod +x` it first; macOS will also
want `xattr -d com.apple.quarantine` on it, since it isn't notarized. Or
[build it](#building) yourself.

```sh
./zigrant                        # title screen; click to play against bots
./zigrant --practice             # straight into practice
./zigrant-server --port 27015    # host a match (bots fill the empty slots)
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

Graphics go through Metal on macOS, Direct3D 11 on Windows, OpenGL 4.1 on
Linux and WebGL2 in the browser. One set of GLSL shaders is compiled for all
of them at build time. In the browser there are no UDP sockets or threads, so
the client and the practice server run in the same page and pass packets
through in-memory queues (`src/shared/net/udp.zig`); the game code is the same.

CI runs on every push (`.forgejo/workflows/ci.yaml`). When `main` changes it
replaces the `latest` release and deploys the browser build to
zigrant.neels.dev (a Cloudflare Worker serving static files, `wrangler.jsonc`). The macOS binary is built on GitHub's macOS
runners by the mirror (`.github/workflows/release.yml`).

The canonical repository is <https://git.neels.dev/neelsani/zigrant>.
<https://github.com/neelsani/zigrant> is a read-only mirror, so send issues
and patches to git.neels.dev.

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
| `src/client/render.zig`, `gfx/` | renderer, procedural gun models, characters |
| `src/client/hud.zig`, `audio.zig` | HUD and synthesized sound |
| `src/client/main.zig` | window, input, settings |

The server doesn't link any graphics code.

## Status

It's playable, and a full match against bots works. Things that aren't done
yet:

- There's one map, and one ability kit everyone shares.
- The server sends every player's position to every client (no fog of war),
  and snapshots aren't delta-compressed.
- There's no lobby or server browser; you connect by address. The browser
  version is practice only, since online play there needs a WebSocket or
  WebTransport server.
- The Windows build cross-compiles in CI but hasn't had much play time on real
  Windows machines.
- Some movement and recoil numbers are fitted by hand rather than measured.
  [docs/WEAPONS.md](docs/WEAPONS.md) says which.

For debugging, `--autopilot` hands your player to the bot AI. The GIFs above
were recorded that way.
