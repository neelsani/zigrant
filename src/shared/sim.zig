//! Headless bot-vs-bot matches, as fast as the CPU goes: for measuring the
//! bots (zigrant-server --sim) and for tests.
const std = @import("std");
const game = @import("game.zig");

pub const MatchStats = struct {
    winner: u1 = 0,
    score: [2]u32 = .{ 0, 0 },
    rounds: u32 = 0,
    /// how rounds ended
    elimination: u32 = 0,
    detonated: u32 = 0,
    defused: u32 = 0,
    time: u32 = 0,
    plants: u32 = 0,
    kills: u32 = 0,
    headshots: u32 = 0,
    smokes: u32 = 0,
    flashes: u32 = 0,
    /// seconds of play
    seconds: f32 = 0,
    /// average seconds into the action phase of the first kill
    first_kill_s: f32 = 0,
    timed_out: bool = false,
};

pub const Options = struct {
    seed: u64 = 1,
    /// bot skill of each squad (squad 0 starts on attack)
    mmr: [2]f32 = .{ 1000, 1000 },
    /// stop a match that runs past this many seconds (a stuck bot)
    max_seconds: f32 = 3600,
};

pub fn playMatch(o: Options) MatchStats {
    const g = std.heap.page_allocator.create(game.Game) catch unreachable;
    defer std.heap.page_allocator.destroy(g);
    g.* = game.Game.init(o.seed, .normal);
    for (g.agents[0..g.num_agents]) |*a| {
        a.controller = .bot;
        if (@hasField(@TypeOf(a.bot), "mmr")) a.bot.mmr = o.mmr[a.squad];
    }
    g.restartMatch();

    var st: MatchStats = .{};
    var seen: u16 = g.next_event_id;
    const cmds: [game.MAX_AGENTS]game.Cmd = @splat(.{});
    var action_start: f32 = 0;
    var first_kill_sum: f32 = 0;
    var first_kill_n: u32 = 0;
    var round_has_kill = false;
    while (g.phase != .match_end) {
        const before = g.phase;
        g.update(game.TICK_DT, &cmds);
        if (before == .buy and g.phase == .action) {
            action_start = g.time;
            round_has_kill = false;
        }
        while (seen != g.next_event_id) : (seen +%= 1) {
            const e = g.event_log[seen % game.EVENT_LOG_LEN];
            switch (e.kind) {
                .kill => if (e.extra == 0) {
                    st.kills += 1;
                    if (e.head) st.headshots += 1;
                    if (!round_has_kill) {
                        round_has_kill = true;
                        first_kill_sum += g.time - action_start;
                        first_kill_n += 1;
                    }
                },
                .planted => st.plants += 1,
                .smoke_pop => st.smokes += 1,
                .flash_pop => st.flashes += 1,
                .round_end => {
                    st.rounds += 1;
                    switch (@as(game.RoundEndReason, @enumFromInt(e.extra2))) {
                        .elimination => st.elimination += 1,
                        .detonated => st.detonated += 1,
                        .defused => st.defused += 1,
                        .time => st.time += 1,
                    }
                },
                else => {},
            }
        }
        if (g.time > o.max_seconds) {
            st.timed_out = true;
            break;
        }
    }
    st.score = g.score;
    st.winner = if (g.score[0] >= game.ROUNDS_TO_WIN) 0 else 1;
    st.seconds = g.time;
    st.first_kill_s = if (first_kill_n > 0) first_kill_sum / @as(f32, @floatFromInt(first_kill_n)) else 0;
    return st;
}

/// Plays `n` matches and prints a summary.
pub fn report(n: u32, o: Options) void {
    var wins: [2]u32 = .{ 0, 0 };
    var sum: MatchStats = .{};
    var fk: f32 = 0;
    var stuck: u32 = 0;
    for (0..n) |i| {
        var oi = o;
        oi.seed = o.seed +% i *% 0x9E3779B97F4A7C15;
        const s = playMatch(oi);
        wins[s.winner] += 1;
        inline for (.{ "rounds", "elimination", "detonated", "defused", "time", "plants", "kills", "headshots", "smokes", "flashes" }) |f| @field(sum, f) += @field(s, f);
        sum.seconds += s.seconds;
        fk += s.first_kill_s;
        if (s.timed_out) stuck += 1;
    }
    const r: f32 = @floatFromInt(@max(sum.rounds, 1));
    const nf: f32 = @floatFromInt(n);
    std.debug.print(
        \\{d} matches, squad skill {d:.0} vs {d:.0}: wins {d} - {d}{s}
        \\  per round: {d:.1} kills ({d:.0}% heads), {d:.2} smokes, {d:.2} flashes, {d:.0}% planted
        \\  rounds end: {d:.0}% elimination, {d:.0}% detonation, {d:.0}% defuse, {d:.0}% time
        \\  {d:.1} rounds a match, {d:.0} s of play; first kill {d:.1} s into the round
        \\
    , .{
        n,                                   o.mmr[0],                                           o.mmr[1],
        wins[0],                             wins[1],                                            if (stuck > 0) " (some stuck!)" else "",
        @as(f32, @floatFromInt(sum.kills)) / r, @as(f32, @floatFromInt(sum.headshots)) * 100 / @max(@as(f32, @floatFromInt(sum.kills)), 1), @as(f32, @floatFromInt(sum.smokes)) / r,
        @as(f32, @floatFromInt(sum.flashes)) / r, @as(f32, @floatFromInt(sum.plants)) * 100 / r,  @as(f32, @floatFromInt(sum.elimination)) * 100 / r,
        @as(f32, @floatFromInt(sum.detonated)) * 100 / r, @as(f32, @floatFromInt(sum.defused)) * 100 / r, @as(f32, @floatFromInt(sum.time)) * 100 / r,
        r / nf,                              sum.seconds / nf,                                   fk / nf,
    });
}
