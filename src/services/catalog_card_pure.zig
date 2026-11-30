//! Quiet-card decisions shared by the Live TV and Radio grids — PURE, tested.
//!
//! Premium pass rule 3: a card's secondary actions (record / favourite) are
//! hidden at rest and appear on hover or keyboard focus, and the stream-health
//! dot only speaks up when something is wrong (a live stream is the norm).

const std = @import("std");
const Status = @import("link_health_pure.zig").Status;

/// Alpha multiplier for a card's secondary action icon. The icon always
/// renders (it stays a keyboard tab stop); it is invisible at rest, fully lit
/// when `lit` (card hovered, or one of its actions holds keyboard focus), and
/// an `active` toggle (a starred channel) stays visible so the state reads at
/// a glance.
/// Touch builds have no hover, so actions stay visible there.
pub fn actionAlpha(lit: bool, active: bool) f32 {
    // Same rule as core/platform_pure.mobile (a pure test cannot import
    // across the src/ module boundary).
    const builtin = @import("builtin");
    const touch = builtin.os.tag == .ios or builtin.abi.isAndroid();
    return actionAlphaFor(touch, lit, active);
}

pub fn actionAlphaFor(touch: bool, lit: bool, active: bool) f32 {
    return if (touch or lit or active) 1 else 0;
}

/// Only problem states earn a dot: slow (yellow) / dead (red). Live is the
/// expected state and unknown means no probe has landed yet.
pub fn showStatusDot(s: Status) bool {
    return s == .slow or s == .dead;
}

test "card actions are hidden at rest and lit on hover or focus" {
    try std.testing.expectEqual(@as(f32, 0), actionAlpha(false, false));
    try std.testing.expectEqual(@as(f32, 1), actionAlpha(true, false));
}

test "regression: touch has no hover, so card actions never hide on phones" {
    try std.testing.expectEqual(@as(f32, 1), actionAlphaFor(true, false, false));
    try std.testing.expectEqual(@as(f32, 0), actionAlphaFor(false, false, false));
}

test "an active favourite star stays visible at rest" {
    try std.testing.expectEqual(@as(f32, 1), actionAlpha(false, true));
}

test "status dot only for slow or dead streams" {
    try std.testing.expect(!showStatusDot(.unknown));
    try std.testing.expect(!showStatusDot(.live));
    try std.testing.expect(showStatusDot(.slow));
    try std.testing.expect(showStatusDot(.dead));
}
