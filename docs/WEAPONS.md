# Weapon and movement numbers

Weapon names, models and art are original to Zigrant. The handling numbers
are taken from public data so that aim and movement habits carry over to the
genre's best-known competitive shooter.

## Sources

- Datamined weapon stats (fire rate, magazine, run-speed multiplier, equip and
  reload time, first-shot spread, ADS zoom/rate/move multiplier, burst counts,
  pellet counts, damage by range, wall penetration):
  https://valorant-api.com/v1/weapons (release 13.11).
- Spread caps, movement penalties (crouch-walk / walk / run / air), crouch
  multipliers, recovery times, accuracy deadzone (27.5% of max speed), landing
  penalty (+7 deg for 0.225 s), hit slow (72.5%), armor absorption (66%):
  community wiki weapon pages.
- Stop times (0.17 s release, 0.16 s counter-strafe, rifle out): developer
  measurement posted on the official forums.

## Estimates (not published)

- Per-bullet recoil angles: shape only (vertical climb, then horizontal sway).
- Jump velocity / gravity, crouch speed, hit-slow duration, acceleration time.
- Heavy MG fire-rate ramp time (1 s), light sniper/marksman movement penalties
  where the source tables were missing, melee damage.

Tests in `src/shared/game.zig` pin the measured values (stop times, deadzone,
burst size, fire-rate ramp, falloff, run speeds).
