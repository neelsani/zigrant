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
    win,
    loss,
};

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
pub var master: f32 = 0.6;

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
    gen(.step, 0.09, struct {
        fn f(t: f32, _: usize, st: *[4]f32) f32 {
            return lowpass(st, 0, noise(), 0.08) * @exp(-t * 45) * 2.0;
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

pub fn init() void {
    synthAll();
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
pub fn play(s: Sound, gain: f32, pan: f32) void {
    if (gain <= 0.01) return;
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
            const y = x.* * master;
            x.* = y / (1 + @abs(y));
        }
        _ = saudio.push(&mix_buf[0], @intCast(n));
        frames -= n;
    }
}
