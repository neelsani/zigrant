//! Tiny software mixer with procedurally synthesized sounds (no asset files).
//! Uses sokol_audio in push mode from the main thread.
const std = @import("std");
const sokol = @import("sokol");
const saudio = sokol.audio;
const slog = sokol.log;

pub const Sound = enum {
    shot_pistol,
    shot_heavy,
    shot_smg,
    shot_rifle,
    shot_sniper,
    hit_body,
    hit_head,
    kill,
    step,
    /// a step behind you: duller, so you can tell front from back
    step_back,
    /// a spent case hitting the floor
    tink,
    /// a shotgun hull (plastic) hitting the floor
    tink_shell,
    reload,
    beep,
    planted,
    explosion,
    defused,
    flash,
    smoke,
    buy,
    deny,
    dash,
    /// a blade cutting the air
    swing,
    win,
    loss,
    // skin gunshot layers
    layer_crystal,
    layer_plasma,
    layer_thunder,
    layer_brass,
    // skin kill sounds: set x step 1..5
    kill_ember_1,
    kill_ember_2,
    kill_ember_3,
    kill_ember_4,
    kill_ember_5,
    kill_crystal_1,
    kill_crystal_2,
    kill_crystal_3,
    kill_crystal_4,
    kill_crystal_5,
    kill_void_1,
    kill_void_2,
    kill_void_3,
    kill_void_4,
    kill_void_5,
    kill_brass_1,
    kill_brass_2,
    kill_brass_3,
    kill_brass_4,
    kill_brass_5,
    // round-ending finishers
    finisher_shatter,
    finisher_implode,
    finisher_nova,
    inspect,
};

/// Kill sound for a skin's kill set at the n-th kill of the round (1..5+).
pub fn killSound(set: u8, n: u32) ?Sound {
    if (set == 0) return null;
    const step: u32 = @min(@max(n, 1), 5) - 1;
    const base: u32 = @intFromEnum(Sound.kill_ember_1) + (@as(u32, set) - 1) * 5;
    return @enumFromInt(base + step);
}

const SAMPLE_RATE = 44100;
const MAX_LEN = SAMPLE_RATE * 2;
const NUM_SOUNDS = std.enums.values(Sound).len;
const MAX_VOICES = 32;

const Voice = struct {
    sound: Sound,
    pos: usize,
    gain_l: f32,
    gain_r: f32,
};

var bank: [NUM_SOUNDS][MAX_LEN]f32 = undefined;
var lens: [NUM_SOUNDS]usize = @splat(0);
var voices: [MAX_VOICES]Voice = undefined;
var num_voices: usize = 0;
var mix_buf: [4096 * 2]f32 = undefined;
var ok = false;
/// Volume settings, 0..1 (pause menu). Master scales everything; effects
/// the world (guns, steps, grenades); interface the cues that are about
/// you (hit and kill confirms, the shop, round results, plant/defuse).
pub var master: f32 = 1;
pub var effects: f32 = 1;
pub var interface: f32 = 1;
/// the mix level at master 100%
const MIX = 0.6;

pub const Category = enum { effects, interface };

pub fn categoryOf(s: Sound) Category {
    return switch (s) {
        .hit_body, .hit_head, .kill, .planted, .defused, .buy, .deny, .win, .loss, .inspect => .interface,
        else => if (@intFromEnum(s) >= @intFromEnum(Sound.kill_ember_1) and @intFromEnum(s) <= @intFromEnum(Sound.finisher_nova)) .interface else .effects,
    };
}

var seed: u32 = 0x1234567;
fn noise() f32 {
    seed ^= seed << 13;
    seed ^= seed >> 17;
    seed ^= seed << 5;
    return @as(f32, @floatFromInt(seed)) / 2147483648.0 - 1.0;
}

fn gen(s: Sound, dur: f32, comptime f: fn (t: f32, i: usize, state: *[4]f32) f32) void {
    const n: usize = @min(MAX_LEN, @as(usize, @intFromFloat(dur * SAMPLE_RATE)));
    var st: [4]f32 = @splat(0);
    const buf = &bank[@intFromEnum(s)];
    for (0..n) |i| {
        const t = @as(f32, @floatFromInt(i)) / SAMPLE_RATE;
        buf[i] = f(t, i, &st);
    }
    // short fade out to avoid clicks
    const fade: usize = @min(n, 256);
    for (0..fade) |k| buf[n - 1 - k] *= @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(fade));
    lens[@intFromEnum(s)] = n;
}

fn lowpass(st: *[4]f32, slot: usize, x: f32, a: f32) f32 {
    st[slot] += (x - st[slot]) * a;
    return st[slot];
}

fn sine(freq: f32, t: f32) f32 {
    return @sin(t * freq * std.math.tau);
}

fn gunshot(comptime body_hz: f32, comptime decay: f32, comptime bright: f32) fn (f32, usize, *[4]f32) f32 {
    return struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            const env = @exp(-t * decay);
            const crack = noise() * @exp(-t * 60) * bright;
            const body = lowpass(st, 0, noise(), 0.15) * env * 2.2;
            const thump = sine(body_hz * (1.0 - t * 2.0), t) * @exp(-t * 25) * 0.8;
            return std.math.clamp((crack + body + thump) * 0.8, -1, 1);
        }
    }.f;
}

fn tone(comptime freq: f32, comptime decay: f32) fn (f32, usize, *[4]f32) f32 {
    return struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            return (sine(freq, t) * 0.7 + sine(freq * 2.0, t) * 0.2) * @exp(-t * decay) * 0.6;
        }
    }.f;
}

fn synthAll() void {
    gen(.shot_pistol, 0.25, gunshot(180, 18, 0.6));
    gen(.shot_heavy, 0.4, gunshot(110, 10, 0.8));
    gen(.shot_smg, 0.18, gunshot(220, 24, 0.5));
    gen(.shot_rifle, 0.35, gunshot(130, 13, 0.75));
    gen(.shot_sniper, 0.9, gunshot(70, 5, 1.0));
    gen(.hit_body, 0.08, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            return sine(900, t) * @exp(-t * 50) * 0.5;
        }
    }.f);
    gen(.hit_head, 0.35, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            return (sine(1760, t) * 0.5 + sine(2640, t) * 0.3) * @exp(-t * 10) * 0.6;
        }
    }.f);
    gen(.kill, 0.4, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            const fr: f32 = if (t < 0.1) 660 else 990;
            return sine(fr, t) * @exp(-t * 7) * 0.45;
        }
    }.f);
    gen(.step, 0.11, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            // heel then toe: a low thud with a little grit on top
            const heel = lowpass(st, 0, noise(), 0.08) * @exp(-t * 45) * 2.0;
            const toe_t = @max(t - 0.035, 0);
            const toe = lowpass(st, 1, noise(), 0.3) * @exp(-toe_t * 90) * (if (t > 0.035) @as(f32, 0.5) else 0);
            return heel + toe;
        }
    }.f);
    gen(.step_back, 0.13, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            // the same step, with the highs taken off (heard around your head)
            const heel = lowpass(st, 0, lowpass(st, 2, noise(), 0.06), 0.25) * @exp(-t * 38) * 3.2;
            const toe_t = @max(t - 0.035, 0);
            const toe = lowpass(st, 1, noise(), 0.07) * @exp(-toe_t * 70) * (if (t > 0.035) @as(f32, 0.45) else 0);
            return heel + toe;
        }
    }.f);
    gen(.tink, 0.22, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            // a small brass tube: a few inharmonic partials, fast decay
            const a = sine(4180, t) * @exp(-t * 32);
            const b = sine(6950, t) * @exp(-t * 45) * 0.6;
            const c = sine(9830, t) * @exp(-t * 60) * 0.35;
            const click = noise() * @exp(-t * 900) * 0.6;
            return (a + b + c) * 0.35 + click;
        }
    }.f);
    gen(.tink_shell, 0.1, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            return (lowpass(st, 0, noise(), 0.35) * 1.4 + sine(820, t) * 0.4) * @exp(-t * 70);
        }
    }.f);
    gen(.reload, 0.5, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            const c1 = @exp(-@abs(t - 0.05) * 200);
            const c2 = @exp(-@abs(t - 0.38) * 200);
            return lowpass(st, 0, noise(), 0.5) * (c1 + c2) * 0.9;
        }
    }.f);
    gen(.beep, 0.12, tone(1500, 25));
    gen(.planted, 0.8, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            const fr: f32 = if (t < 0.25) 440 else if (t < 0.5) 554 else 659;
            return sine(fr, t) * 0.4 * @exp(-(t - @floor(t * 4) / 4) * 8);
        }
    }.f);
    gen(.explosion, 2.0, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            const n = lowpass(st, 0, noise(), 0.04 + 0.1 * @exp(-t * 3));
            return std.math.clamp(n * 5 * @exp(-t * 1.8) + sine(45, t) * @exp(-t * 3), -1, 1);
        }
    }.f);
    gen(.defused, 0.7, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            const fr: f32 = if (t < 0.2) 880 else if (t < 0.4) 660 else 440;
            return sine(fr, t) * 0.35;
        }
    }.f);
    gen(.flash, 0.5, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            return (noise() * 0.6 + lowpass(st, 0, noise(), 0.3)) * @exp(-t * 9) + sine(3000, t) * 0.1 * @exp(-t * 4);
        }
    }.f);
    gen(.smoke, 1.0, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            return lowpass(st, 0, noise(), 0.2) * @exp(-t * 2.5) * 0.9;
        }
    }.f);
    gen(.buy, 0.1, tone(1200, 30));
    gen(.deny, 0.15, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            return (if (sine(160, t) > 0) @as(f32, 0.25) else -0.25) * @exp(-t * 10);
        }
    }.f);
    gen(.dash, 0.3, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            return lowpass(st, 0, noise(), 0.05 + t) * @sin(t / 0.3 * std.math.pi) * 1.6;
        }
    }.f);
    gen(.swing, 0.22, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            // band of noise sweeping up in pitch, swelling then gone
            const env = @sin(@min(t / 0.22, 1.0) * std.math.pi);
            const lo = lowpass(st, 0, noise(), 0.08 + t * 2.2);
            const hi = lo - lowpass(st, 1, lo, 0.02 + t * 0.6);
            return hi * env * env * 2.4;
        }
    }.f);
    gen(.win, 1.0, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            const notes = [_]f32{ 523, 659, 784, 1047 };
            const k: usize = @min(3, @as(usize, @intFromFloat(t / 0.15)));
            return sine(notes[k], t) * 0.35 * @exp(-(t - @as(f32, @floatFromInt(k)) * 0.15) * 3);
        }
    }.f);
    gen(.loss, 1.0, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            const notes = [_]f32{ 392, 330, 262, 196 };
            const k: usize = @min(3, @as(usize, @intFromFloat(t / 0.18)));
            return sine(notes[k], t) * 0.35 * @exp(-(t - @as(f32, @floatFromInt(k)) * 0.18) * 3);
        }
    }.f);
}

/// Escalating kill chime. `timbre`: 0 warm saw-ish, 1 glassy bell, 2 dark
/// detuned, 3 bright brass. Steps climb a scale; step 5 is a full chord.
fn killChime(comptime timbre: u8, comptime step: u8) fn (f32, usize, *[4]f32) f32 {
    return struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            const scale = [_]f32{ 1.0, 1.122, 1.26, 1.498, 2.0 };
            const roots = [_]f32{ 330, 784, 196, 523 };
            const root = roots[timbre];
            var out: f32 = 0;
            const n_notes: usize = if (step == 5) 4 else 1;
            for (0..n_notes) |k| {
                const fr = root * scale[if (step == 5) @min(k * 1 + 1, 4) else step - 1] * (if (k == 3) @as(f32, 2) else 1);
                const delay = @as(f32, @floatFromInt(k)) * 0.045;
                if (t < delay) continue;
                const tt = t - delay;
                const tone_ = switch (timbre) {
                    0 => sine(fr, tt) * 0.6 + sine(fr * 2, tt) * 0.25 + sine(fr * 3, tt) * 0.12,
                    1 => sine(fr, tt) * 0.5 + sine(fr * 2.76, tt) * 0.25 * @exp(-tt * 6) + sine(fr * 5.4, tt) * 0.12 * @exp(-tt * 12),
                    2 => sine(fr, tt) * 0.45 + sine(fr * 1.007, tt) * 0.45 + lowpass(st, 0, noise(), 0.05) * 0.4 * @exp(-tt * 10),
                    else => sine(fr, tt) * 0.5 + sine(fr * 2, tt) * 0.3 + sine(fr * 4, tt) * 0.15 * @exp(-tt * 8),
                };
                out += tone_ * @exp(-tt * (if (step == 5) @as(f32, 2.2) else 4.5));
            }
            return std.math.clamp(out * 0.42, -1, 1);
        }
    }.f;
}

fn synthSkins() void {
    gen(.layer_crystal, 0.35, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            return (sine(2350, t) * 0.4 + sine(3520 * (1 + t * 0.2), t) * 0.25) * @exp(-t * 14) * 0.5;
        }
    }.f);
    gen(.layer_plasma, 0.3, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            const fr = 900 * @exp(-t * 9) + 120;
            return (sine(fr, t) + 0.4 * sine(fr * 1.5, t)) * @exp(-t * 11) * 0.45;
        }
    }.f);
    gen(.layer_thunder, 0.55, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            return lowpass(st, 0, noise(), 0.03) * 4 * @exp(-t * 6) + sine(55, t) * @exp(-t * 8) * 0.5;
        }
    }.f);
    gen(.layer_brass, 0.3, struct {
        fn f(t: f32, _: usize, _: *[4]f32) f32 {
            // metallic ping, inharmonic partials
            return (sine(1180, t) * 0.35 + sine(1783, t) * 0.25 + sine(2911, t) * 0.15) * @exp(-t * 16) * 0.55;
        }
    }.f);
    inline for (.{ "ember", "crystal", "void", "brass" }, 0..) |name, ti| {
        inline for (1..6) |step| {
            gen(@field(Sound, "kill_" ++ name ++ "_" ++ std.fmt.comptimePrint("{d}", .{step})), if (step == 5) 1.2 else 0.6, killChime(ti, step));
        }
    }
    gen(.finisher_shatter, 1.6, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            // glass burst: noise crack then a shower of high pings
            const crack = noise() * @exp(-t * 18) * 0.7;
            var pings: f32 = 0;
            inline for (.{ 0.05, 0.11, 0.19, 0.26, 0.37, 0.5 }, .{ 3100, 2600, 3900, 2200, 4400, 2900 }) |d, fr| {
                if (t > d) pings += sine(fr, t - d) * @exp(-(t - d) * 9) * 0.22;
            }
            return std.math.clamp(crack + pings + lowpass(st, 0, noise(), 0.1) * @exp(-t * 3) * 0.3, -1, 1);
        }
    }.f);
    gen(.finisher_implode, 1.8, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            // reversed swell into a deep drop
            const swell = if (t < 0.7) lowpass(st, 0, noise(), 0.02 + t * 0.2) * (t / 0.7) * 2.5 else 0;
            const drop = if (t >= 0.7) sine(80 * @exp(-(t - 0.7) * 2), t) * @exp(-(t - 0.7) * 2.2) * 0.9 else 0;
            return std.math.clamp(swell + drop, -1, 1);
        }
    }.f);
    gen(.finisher_nova, 1.6, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            const chord = (sine(523, t) + sine(659, t) * 0.8 + sine(784, t) * 0.7 + sine(1047, t) * 0.5) * 0.22 * @exp(-t * 1.6);
            const whoosh = lowpass(st, 0, noise(), 0.08) * @exp(-t * 4) * 1.2;
            return std.math.clamp(chord + whoosh, -1, 1);
        }
    }.f);
    gen(.inspect, 0.35, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            const c1 = @exp(-@abs(t - 0.02) * 300);
            const c2 = @exp(-@abs(t - 0.22) * 260);
            return lowpass(st, 0, noise(), 0.6) * (c1 + c2 * 0.7) * 0.7;
        }
    }.f);
}

pub fn init() void {
    synthAll();
    synthSkins();
    saudio.setup(.{
        .sample_rate = SAMPLE_RATE,
        .num_channels = 2,
        .logger = .{ .func = slog.func },
    });
    ok = saudio.isvalid();
}

pub fn shutdown() void {
    if (ok) saudio.shutdown();
}

/// Play a sound. `pan` -1..1 (left..right), `gain` 0..1.
pub fn play(s: Sound, gain_in: f32, pan: f32) void {
    const gain = gain_in * switch (categoryOf(s)) {
        .effects => effects,
        .interface => interface,
    };
    if (gain <= 0.01 or master <= 0.001) return;
    if (num_voices >= MAX_VOICES) {
        // steal the oldest voice
        std.mem.copyForwards(Voice, voices[0 .. MAX_VOICES - 1], voices[1..MAX_VOICES]);
        num_voices -= 1;
    }
    const p = std.math.clamp(pan, -1, 1);
    voices[num_voices] = .{
        .sound = s,
        .pos = 0,
        .gain_l = gain * @sqrt(0.5 * (1 - p)),
        .gain_r = gain * @sqrt(0.5 * (1 + p)),
    };
    num_voices += 1;
}

/// Call once per frame: mixes and pushes as many frames as the backend wants.
pub fn update() void {
    if (!ok) return;
    var frames: usize = @intCast(@max(saudio.expect(), 0));
    while (frames > 0) {
        const n: usize = @min(frames, mix_buf.len / 2);
        @memset(mix_buf[0 .. n * 2], 0);
        var vi: usize = 0;
        while (vi < num_voices) {
            const v = &voices[vi];
            const src = bank[@intFromEnum(v.sound)][0..lens[@intFromEnum(v.sound)]];
            const cnt = @min(n, src.len - v.pos);
            for (0..cnt) |k| {
                const x = src[v.pos + k];
                mix_buf[k * 2] += x * v.gain_l;
                mix_buf[k * 2 + 1] += x * v.gain_r;
            }
            v.pos += cnt;
            if (v.pos >= src.len) {
                voices[vi] = voices[num_voices - 1];
                num_voices -= 1;
                continue;
            }
            vi += 1;
        }
        for (mix_buf[0 .. n * 2]) |*x| {
            // soft clip
            const y = x.* * master * MIX;
            x.* = y / (1 + @abs(y));
        }
        _ = saudio.push(&mix_buf[0], @intCast(n));
        frames -= n;
    }
}
