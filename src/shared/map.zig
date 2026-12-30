//! Level geometry: an ASCII grid turned into collision boxes, plus
//! raycasting, player-vs-world collision and grid A* pathfinding for bots.
const std = @import("std");
const m = @import("math.zig");
const Vec3 = m.Vec3;
const Aabb = m.Aabb;

pub const W = 40;
pub const H = 36;
pub const CELL: f32 = 2.0;
pub const WALL_H: f32 = 5.0;
pub const CRATE_H: f32 = 1.0;
pub const TALL_CRATE_H: f32 = 2.2;

// Legend:
//  '#' wall   '.' floor   'c' low crate (jumpable)   'C' tall crate
//  'A'/'B' plant sites    'a' attacker spawn   'd' defender spawn
// Row 0 is north (-Z). Defenders spawn north, attackers south.
pub const layout = [H]*const [W]u8{
    "########################################",
    "###############dddddddddd###############",
    "#############..dddddddddd..#############",
    "##AAAAAAAAAAA..dddddddddd..BBBBBBBBBBB##",
    "##AAAAAAAAAAA..dddddddddd..BBBBBBcBBBB##",
    "##AAAAAAAcAAA#####....#####BBBCcBBBBBB##",
    "##AAcCAAAAAAA#####....#####BBBBBBBBBBB##",
    "##AAAAAAAAAAA#####....#####BBBBBBBBBBB##",
    "##AAAAAAAAAAA###........###BBBBBBBcCBB##",
    "##AAAAAAACcAA###.c....c.###BBBBBBBBBBB##",
    "##AAAAcAAAAAA###........###BBcBBBBBBBB##",
    "##AAAAAAAAAAA#####....#####BBBBBBBBBBB##",
    "###.....##########.c..#########......###",
    "###.....##########....#########......###",
    "###...................#########......###",
    "###........c..........#########......###",
    "###...................#########......###",
    "###...############....#########......###",
    "###...############...................###",
    "###...############..C.....c..........###",
    "##......##########...................###",
    "##....C.##########CC..############...###",
    "##.c....##########....##########......##",
    "##......##########....##########....c.##",
    "##......##########c...##########.C....##",
    "###...############....##########......##",
    "###...############....############...###",
    "###...############..CC############...###",
    "###...###########......###########...###",
    "###aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa###",
    "###aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa###",
    "###aaaaaCaaaaaaaaaaccaaaaaaaaaCaaaaaa###",
    "###aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa###",
    "###aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa###",
    "###aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa###",
    "########################################",
};

pub const BoxKind = enum { wall, crate, tall_crate };

pub const Box = struct {
    aabb: Aabb,
    kind: BoxKind,
};

pub const Cell = struct {
    c: i32,
    r: i32,
};

pub const MAX_BOXES = 512;

pub const Map = struct {
    boxes: [MAX_BOXES]Box = undefined,
    num_boxes: usize = 0,

    pub fn init() Map {
        var map: Map = .{};
        map.buildWalls();
        for (0..H) |r| {
            for (0..W) |c| {
                const ch = layout[r][c];
                if (ch == 'c' or ch == 'C') {
                    const h = if (ch == 'c') CRATE_H else TALL_CRATE_H;
                    const lo = cellMin(@intCast(c), @intCast(r));
                    map.push(.{
                        .aabb = .{
                            .min = .{ .x = lo.x + 0.1, .y = 0, .z = lo.z + 0.1 },
                            .max = .{ .x = lo.x + CELL - 0.1, .y = h, .z = lo.z + CELL - 0.1 },
                        },
                        .kind = if (ch == 'c') .crate else .tall_crate,
                    });
                }
            }
        }
        return map;
    }

    fn push(map: *Map, b: Box) void {
        std.debug.assert(map.num_boxes < MAX_BOXES);
        map.boxes[map.num_boxes] = b;
        map.num_boxes += 1;
    }

    /// Greedy rectangle merge of wall cells to keep the box count low.
    fn buildWalls(map: *Map) void {
        var used: [H][W]bool = @splat(@splat(false));
        for (0..H) |r| {
            for (0..W) |c| {
                if (used[r][c] or layout[r][c] != '#') continue;
                // extend right
                var c1 = c;
                while (c1 + 1 < W and layout[r][c1 + 1] == '#' and !used[r][c1 + 1]) c1 += 1;
                // extend down while the whole span is wall
                var r1 = r;
                outer: while (r1 + 1 < H) {
                    for (c..c1 + 1) |cc| {
                        if (layout[r1 + 1][cc] != '#' or used[r1 + 1][cc]) break :outer;
                    }
                    r1 += 1;
                }
                for (r..r1 + 1) |rr| {
                    for (c..c1 + 1) |cc| used[rr][cc] = true;
                }
                const lo = cellMin(@intCast(c), @intCast(r));
                const hi = cellMin(@intCast(c1 + 1), @intCast(r1 + 1));
                map.push(.{
                    .aabb = .{ .min = .{ .x = lo.x, .y = 0, .z = lo.z }, .max = .{ .x = hi.x, .y = WALL_H, .z = hi.z } },
                    .kind = .wall,
                });
            }
        }
    }

    pub fn slice(map: *const Map) []const Box {
        return map.boxes[0..map.num_boxes];
    }

    /// Ray against all level geometry including the ground plane.
    pub fn raycast(map: *const Map, o: Vec3, d: Vec3, max_t: f32) ?m.RayHit {
        var best: ?m.RayHit = null;
        var best_t = max_t;
        if (d.y < -1e-6) {
            const t = -o.y / d.y;
            if (t >= 0 and t < best_t) {
                best_t = t;
                best = .{ .t = t, .normal = .up };
            }
        }
        for (map.slice()) |b| {
            if (b.aabb.raycast(o, d, best_t)) |h| {
                if (h.t < best_t) {
                    best_t = h.t;
                    best = h;
                }
            }
        }
        return best;
    }

    pub fn segmentBlocked(map: *const Map, a: Vec3, b: Vec3) bool {
        const d = b.sub(a);
        const l = d.len();
        if (l < 1e-5) return false;
        return map.raycast(a, d.scale(1.0 / l), l - 0.01) != null;
    }

    pub fn overlapsAny(map: *const Map, box: Aabb) bool {
        for (map.slice()) |b| if (b.aabb.overlaps(box)) return true;
        return false;
    }

    /// Axis-separated collide-and-slide of an AABB body.
    /// `pos` is the bottom center of the body. Returns flags about contacts.
    pub fn moveBody(map: *const Map, pos: *Vec3, vel: *Vec3, half_w: f32, height: f32, dt: f32) MoveResult {
        var res: MoveResult = .{};
        const delta = vel.scale(dt);
        // Move in sub-steps so fast dashes do not tunnel.
        const steps: usize = @intFromFloat(@ceil(@max(delta.len() / 0.25, 1.0)));
        const step = delta.scale(1.0 / @as(f32, @floatFromInt(steps)));
        for (0..steps) |_| {
            inline for (.{ 0, 2, 1 }) |axis| {
                const amount = switch (axis) {
                    0 => step.x,
                    1 => step.y,
                    else => step.z,
                };
                if (amount != 0) {
                    switch (axis) {
                        0 => pos.x += amount,
                        1 => pos.y += amount,
                        else => pos.z += amount,
                    }
                    const body = bodyBox(pos.*, half_w, height);
                    for (map.slice()) |b| {
                        if (!b.aabb.overlaps(body)) continue;
                        switch (axis) {
                            0 => {
                                pos.x = if (amount > 0) b.aabb.min.x - half_w - 0.0001 else b.aabb.max.x + half_w + 0.0001;
                                vel.x = 0;
                                res.hit_wall = true;
                            },
                            2 => {
                                pos.z = if (amount > 0) b.aabb.min.z - half_w - 0.0001 else b.aabb.max.z + half_w + 0.0001;
                                vel.z = 0;
                                res.hit_wall = true;
                            },
                            else => {
                                if (amount > 0) {
                                    pos.y = b.aabb.min.y - height - 0.0001;
                                } else {
                                    pos.y = b.aabb.max.y;
                                    res.on_ground = true;
                                }
                                vel.y = 0;
                            },
                        }
                    }
                }
            }
            if (pos.y <= 0) {
                pos.y = 0;
                if (vel.y < 0) vel.y = 0;
                res.on_ground = true;
            }
        }
        // ground probe (standing still on a crate)
        if (!res.on_ground and vel.y <= 0) {
            var probe = bodyBox(pos.*, half_w, height);
            probe.min.y -= 0.02;
            probe.max.y = probe.min.y + 0.03;
            if (pos.y <= 0.001 or map.overlapsAny(probe)) res.on_ground = true;
        }
        return res;
    }

    pub fn findPath(map: *const Map, from: Cell, to: Cell, out: []Cell) usize {
        _ = map;
        return astar(from, to, out);
    }
};

pub const MoveResult = struct {
    on_ground: bool = false,
    hit_wall: bool = false,
};

pub fn bodyBox(pos: Vec3, half_w: f32, height: f32) Aabb {
    return .{
        .min = .{ .x = pos.x - half_w, .y = pos.y, .z = pos.z - half_w },
        .max = .{ .x = pos.x + half_w, .y = pos.y + height, .z = pos.z + half_w },
    };
}

pub fn cellMin(c: i32, r: i32) Vec3 {
    return .{
        .x = @as(f32, @floatFromInt(c)) * CELL - @as(f32, W) * CELL * 0.5,
        .y = 0,
        .z = @as(f32, @floatFromInt(r)) * CELL - @as(f32, H) * CELL * 0.5,
    };
}

pub fn cellCenter(cell: Cell) Vec3 {
    return cellMin(cell.c, cell.r).add(.{ .x = CELL * 0.5, .z = CELL * 0.5 });
}

pub fn cellAt(p: Vec3) Cell {
    return .{
        .c = @intFromFloat(@floor((p.x + @as(f32, W) * CELL * 0.5) / CELL)),
        .r = @intFromFloat(@floor((p.z + @as(f32, H) * CELL * 0.5) / CELL)),
    };
}

pub fn charAt(cell: Cell) u8 {
    if (cell.c < 0 or cell.r < 0 or cell.c >= W or cell.r >= H) return '#';
    return layout[@intCast(cell.r)][@intCast(cell.c)];
}

pub fn walkable(cell: Cell) bool {
    const ch = charAt(cell);
    return ch != '#' and ch != 'c' and ch != 'C';
}

pub const Site = enum(u8) { a, b };

pub fn siteAt(p: Vec3) ?Site {
    return switch (charAt(cellAt(p))) {
        'A' => .a,
        'B' => .b,
        else => null,
    };
}

/// Collect all cells with the given legend character.
pub fn cellsOf(ch: u8, out: []Cell) usize {
    var n: usize = 0;
    for (0..H) |r| {
        for (0..W) |c| {
            if (layout[r][c] == ch and n < out.len) {
                out[n] = .{ .c = @intCast(c), .r = @intCast(r) };
                n += 1;
            }
        }
    }
    return n;
}

// ---------------------------------------------------------------------------
// A* over the walkable grid, 8-connected without corner cutting.

const N = W * H;

fn idx(c: Cell) usize {
    return @intCast(c.r * W + c.c);
}

fn heuristic(a: Cell, b: Cell) f32 {
    const dx: f32 = @floatFromInt(@abs(a.c - b.c));
    const dy: f32 = @floatFromInt(@abs(a.r - b.r));
    return @max(dx, dy) + 0.41421 * @min(dx, dy);
}

const HeapItem = struct { f: f32, i: u16 };

fn astar(from: Cell, to: Cell, out: []Cell) usize {
    if (!walkable(from) or !walkable(to)) return 0;
    var g: [N]f32 = @splat(std.math.inf(f32));
    var parent: [N]u16 = @splat(0xffff);
    var closed: [N]bool = @splat(false);
    var heap: [N * 4]HeapItem = undefined;
    var hn: usize = 0;

    const start = idx(from);
    const goal = idx(to);
    g[start] = 0;
    heap[0] = .{ .f = heuristic(from, to), .i = @intCast(start) };
    hn = 1;

    while (hn > 0) {
        // pop min
        const top = heap[0];
        hn -= 1;
        heap[0] = heap[hn];
        var k: usize = 0;
        while (true) {
            const l = 2 * k + 1;
            const r = l + 1;
            var s = k;
            if (l < hn and heap[l].f < heap[s].f) s = l;
            if (r < hn and heap[r].f < heap[s].f) s = r;
            if (s == k) break;
            const t = heap[k];
            heap[k] = heap[s];
            heap[s] = t;
            k = s;
        }
        const cur: usize = top.i;
        if (closed[cur]) continue;
        closed[cur] = true;
        if (cur == goal) break;
        const cc: Cell = .{ .c = @intCast(cur % W), .r = @intCast(cur / W) };
        const dirs = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 }, .{ 1, 1 }, .{ 1, -1 }, .{ -1, 1 }, .{ -1, -1 } };
        for (dirs) |d| {
            const nb: Cell = .{ .c = cc.c + d[0], .r = cc.r + d[1] };
            if (!walkable(nb)) continue;
            const diag = d[0] != 0 and d[1] != 0;
            if (diag and (!walkable(.{ .c = cc.c + d[0], .r = cc.r }) or !walkable(.{ .c = cc.c, .r = cc.r + d[1] }))) continue;
            const ni = idx(nb);
            if (closed[ni]) continue;
            const ng = g[cur] + (if (diag) @as(f32, 1.41421) else 1.0);
            if (ng < g[ni]) {
                g[ni] = ng;
                parent[ni] = @intCast(cur);
                if (hn < heap.len) {
                    // push
                    var j = hn;
                    heap[j] = .{ .f = ng + heuristic(nb, to), .i = @intCast(ni) };
                    hn += 1;
                    while (j > 0) {
                        const p = (j - 1) / 2;
                        if (heap[p].f <= heap[j].f) break;
                        const t = heap[p];
                        heap[p] = heap[j];
                        heap[j] = t;
                        j = p;
                    }
                }
            }
        }
    }
    if (!closed[goal]) return 0;
    // reconstruct backwards, then reverse
    var n: usize = 0;
    var cur: usize = goal;
    while (cur != start and n < out.len) {
        out[n] = .{ .c = @intCast(cur % W), .r = @intCast(cur / W) };
        n += 1;
        cur = parent[cur];
    }
    std.mem.reverse(Cell, out[0..n]);
    return n;
}

test "layout dimensions" {
    for (layout) |row| try std.testing.expectEqual(@as(usize, W), row.len);
}

test "path between spawns exists" {
    var out: [256]Cell = undefined;
    const n = astar(.{ .c = 20, .r = 32 }, .{ .c = 20, .r = 2 }, &out);
    try std.testing.expect(n > 10);
}

test "paths to both sites" {
    var out: [256]Cell = undefined;
    try std.testing.expect(astar(.{ .c = 20, .r = 32 }, .{ .c = 6, .r = 7 }, &out) > 0);
    try std.testing.expect(astar(.{ .c = 20, .r = 32 }, .{ .c = 33, .r = 7 }, &out) > 0);
}

test "map boxes build" {
    const map = Map.init();
    try std.testing.expect(map.num_boxes > 10 and map.num_boxes < MAX_BOXES);
}

test "no sightline from spawn to spawn" {
    // otherwise whoever looks down it first gets a free kill as the round starts
    const map = Map.init();
    var a: [512]Cell = undefined;
    var d: [512]Cell = undefined;
    const na = cellsOf('a', &a);
    const nd = cellsOf('d', &d);
    for (d[0..nd]) |dc| for (a[0..na]) |ac| {
        const p = cellCenter(dc).add(.{ .y = 1.5 });
        const q = cellCenter(ac).add(.{ .y = 1.5 });
        try std.testing.expect(map.segmentBlocked(p, q));
    };
}
