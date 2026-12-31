//! Web build: fetch the sculpted art (agents, first-person weapons) after
//! the page has started, instead of embedding it in the wasm (see
//! assets.embed_art). Each file arrives on its own and goes straight to the
//! GPU; until then the renderer uses its fallbacks (the mannequin and gear,
//! the procedural gun). The desktop build embeds the art and this does
//! nothing.
const std = @import("std");
const sokol = @import("sokol");
const sfetch = sokol.fetch;
const assets = @import("assets");
const render = @import("render.zig");

const LANES = 4;
/// largest art file plus headroom (the agents are ~1.3 MB, weapons < 1 MB)
const BUF = 4 << 20;

var bufs: [LANES][BUF]u8 = undefined;
var renderer: ?*render.Renderer = null;
var active = false;
var pending: u32 = 0;

const Kind = enum(u8) { agent, prop };
const Tag = extern struct { kind: Kind, index: u16 };

fn artPath(comptime f: []const u8) [:0]const u8 {
    return "art/" ++ f;
}

/// Start fetching every art file. The renderer must outlive the fetches.
pub fn start(r: *render.Renderer) void {
    if (assets.embed_art) return;
    renderer = r;
    sfetch.setup(.{ .max_requests = 64, .num_channels = 1, .num_lanes = LANES });
    active = true;
    // the sidearm everyone starts with first, then the agents, then the rest
    const first = comptime for (assets.prop_names, 0..) |n, i| {
        if (std.mem.eql(u8, n, "sting")) break i;
    } else 0;
    send(.prop, first, comptime artPath("props/" ++ assets.prop_names[first] ++ ".glb"));
    inline for (assets.agent_files, 0..) |f, i| send(.agent, i, comptime artPath(f));
    inline for (assets.prop_names, 0..) |n, i| {
        if (i != first) send(.prop, i, comptime artPath("props/" ++ n ++ ".glb"));
    }
}

fn send(kind: Kind, index: usize, path: [:0]const u8) void {
    const tag: Tag = .{ .kind = kind, .index = @intCast(index) };
    _ = sfetch.send(.{ .path = path.ptr, .callback = onResponse, .user_data = sfetch.asRange(&tag) });
    pending += 1;
}

fn onResponse(res: [*c]const sfetch.Response) callconv(.c) void {
    const resp = res.*;
    if (resp.dispatched) {
        // a lane took the request: give it that lane's buffer
        sfetch.bindBuffer(resp.handle, sfetch.asRange(&bufs[resp.lane]));
        return;
    }
    const tag: *const Tag = @ptrCast(@alignCast(resp.user_data));
    if (resp.fetched) {
        const ptr: [*]const u8 = @ptrCast(resp.data.ptr.?);
        const bytes = ptr[0..resp.data.size];
        if (renderer) |r| switch (tag.kind) {
            .agent => r.loadAgentBytes(tag.index, bytes),
            .prop => r.loadPropBytes(tag.index, bytes),
        };
    }
    if (resp.failed) std.log.err("art fetch failed: {s} ({s})", .{ resp.path, @tagName(resp.error_code) });
    if (resp.finished) {
        pending -|= 1;
        if (pending == 0) std.log.info("all art loaded", .{});
    }
}

/// Call once a frame.
pub fn frame() void {
    if (active) sfetch.dowork();
}

pub fn shutdown() void {
    if (!active) return;
    sfetch.shutdown();
    active = false;
}
