//! Touch auto-hide for the collapsed sidebar rail (iOS). The rail gives its
//! width back to the content while the user reads, and returns the moment
//! they look for navigation — the same contract as Safari's toolbars:
//!  • finger drags UP (content scrolls down)  → hide after `threshold` pt;
//!  • finger drags DOWN (content scrolls up)  → show after `threshold` pt;
//!  • a touch that starts at the left edge    → show (edge reveal);
//!  • any route change                        → show (new page, re-orient).
//! Opposite motion resets the accumulator so jitter never toggles it.
const std = @import("std");

pub const threshold: f32 = 28;
/// Left-edge strip (pt) whose touch brings the rail back.
pub const edge: f32 = 20;
/// Desktop: top strip (pt) where the pointer brings the header back.
pub const top_edge: f32 = 12;

pub const State = struct {
    visible: bool = true,
    drag: f32 = 0,
};

pub const Input = union(enum) {
    /// Finger down at x (pt from the left edge of the shell).
    press: f32,
    /// Finger moved vertically by dy (pt; positive = down).
    motion: f32,
    route_changed,
    /// Desktop wheel/trackpad scroll of the content by `delta` pt (positive =
    /// reading further down). Same hysteresis as touch motion.
    scroll: f32,
    /// Desktop pointer position (pt from the shell's top-left): resting on the
    /// left or top edge reveals hidden chrome — no click needed.
    pointer: struct { x: f32, y: f32 },
};

pub fn update(s: *State, input: Input) void {
    switch (input) {
        .press => |x| {
            s.drag = 0;
            if (x <= edge) s.visible = true;
        },
        .motion => |dy| {
            if ((s.drag > 0 and dy < 0) or (s.drag < 0 and dy > 0)) s.drag = 0;
            s.drag += dy;
            if (s.drag <= -threshold) {
                s.visible = false;
                s.drag = 0;
            } else if (s.drag >= threshold) {
                s.visible = true;
                s.drag = 0;
            }
        },
        .route_changed => {
            s.visible = true;
            s.drag = 0;
        },
        .scroll => |delta| update(s, .{ .motion = -delta }),
        .pointer => |p| {
            if (p.x <= edge or p.y <= top_edge) {
                s.visible = true;
                s.drag = 0;
            }
        },
    }
}

test "desktop: scrolling down hides chrome, scrolling up or an edge pointer shows it" {
    var s: State = .{};
    update(&s, .{ .scroll = 12 });
    try std.testing.expect(s.visible);
    update(&s, .{ .scroll = 20 });
    try std.testing.expect(!s.visible);
    update(&s, .{ .pointer = .{ .x = 400, .y = 300 } });
    try std.testing.expect(!s.visible);
    update(&s, .{ .pointer = .{ .x = 400, .y = 4 } });
    try std.testing.expect(s.visible);
    update(&s, .{ .scroll = 40 });
    try std.testing.expect(!s.visible);
    update(&s, .{ .scroll = -30 });
    try std.testing.expect(s.visible);
}

/// Desktop overlay reveal while reading has folded the chrome away: resting
/// the pointer on the top (or left) edge opens a peek of the top bar (or the
/// sidebar) floating over the content, so nothing reflows. The peek stays
/// open while the pointer is inside the peeked strip (`top_h` / `left_w` pt),
/// or while it holds keyboard focus (`keep_*`), and closes when it leaves.
pub const Peek = struct { top: bool = false, left: bool = false };

pub fn peekFor(prev: Peek, x: f32, y: f32, top_h: f32, left_w: f32, keep_top: bool, keep_left: bool) Peek {
    return .{
        .top = y <= top_edge or (prev.top and (y <= top_h or keep_top)),
        .left = x <= edge or (prev.left and (x <= left_w or keep_left)),
    };
}

test "peek: an edge opens an overlay that stays while the pointer is inside it" {
    var p: Peek = .{};
    p = peekFor(p, 400, 300, 44, 220, false, false);
    try std.testing.expect(!p.top and !p.left);
    p = peekFor(p, 400, 4, 44, 220, false, false); // top edge
    try std.testing.expect(p.top);
    p = peekFor(p, 400, 30, 44, 220, false, false); // inside the bar
    try std.testing.expect(p.top);
    p = peekFor(p, 400, 300, 44, 220, false, false); // left it
    try std.testing.expect(!p.top);
    p = peekFor(p, 6, 300, 44, 220, false, false); // left edge → sidebar
    try std.testing.expect(p.left and !p.top);
    p = peekFor(p, 900, 300, 44, 220, false, true); // typing in it keeps it
    try std.testing.expect(p.left);
}

test "reading (scrolling down) hides the rail; scrolling back up shows it" {
    var s: State = .{};
    update(&s, .{ .press = 200 });
    update(&s, .{ .motion = -10 });
    try std.testing.expect(s.visible); // below threshold: a tap's wobble
    update(&s, .{ .motion = -25 });
    try std.testing.expect(!s.visible);
    update(&s, .{ .press = 200 });
    update(&s, .{ .motion = 30 });
    try std.testing.expect(s.visible);
}

test "jitter in alternating directions never toggles the rail" {
    var s: State = .{};
    for (0..20) |i| update(&s, .{ .motion = if (i % 2 == 0) -20 else 20 });
    try std.testing.expect(s.visible);
}

test "left-edge touch and navigation bring a hidden rail back" {
    var s: State = .{ .visible = false };
    update(&s, .{ .press = 200 });
    try std.testing.expect(!s.visible);
    update(&s, .{ .press = 8 });
    try std.testing.expect(s.visible);
    s.visible = false;
    update(&s, .route_changed);
    try std.testing.expect(s.visible);
}
