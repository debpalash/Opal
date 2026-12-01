//! Geometry for the shared media card (media_card.zig).
//!
//! Every catalog card — Movies & TV, Continue, podcasts, music, Jellyfin, Plex,
//! YouTube — is a cover plus a measured footer. Galleries virtualize on a
//! fixed row pitch, so card height, skeleton tiles and spacer math must all
//! come from the same numbers. Before this module each screen carried its own
//! hard-coded footer constant (38, 46, 76, 152 …) and the footers clipped or
//! left dead bands whenever fonts changed.
const std = @import("std");

pub const Aspect = enum { poster, square, wide };

/// Space between the cover and the title.
pub const TITLE_GAP: f32 = 6;
/// One row of 14px icon actions (4px padding each side) plus a 4px top gap.
pub const ACTION_ROW_H: f32 = 26;
/// Rounding headroom so fractional font metrics never clip the last line.
pub const SLACK: f32 = 2;
/// Default outer margin on every side of a card.
pub const MARGIN: f32 = 4;

pub fn coverHeight(width: f32, aspect: Aspect) f32 {
    return switch (aspect) {
        .poster => width * 1.5,
        .square => width,
        .wide => width * 9.0 / 16.0,
    };
}

pub const Footer = struct {
    title_lines: u8 = 1,
    meta_lines: u8 = 0,
    action_row: bool = false,
};

/// Line heights of the live title/meta fonts (they follow UI scale/theme), and
/// the action-row height (`actionRowHeight`: taller on phones).
pub const Metrics = struct { title_line: f32, meta_line: f32, action_row: f32 = ACTION_ROW_H };

// ── Card actions: 14pt icon in a 22pt hit box on desktop; on phones the same
// icon sits in a 44pt touch target (Apple HIG; = mobile_layout_pure.MIN_TOUCH).
pub const ACTION_ICON: f32 = 14;
pub const ACTION_PAD: f32 = 4;
pub const TOUCH_TARGET: f32 = 44;
pub fn actionPad(touch: bool) f32 {
    return if (touch) (TOUCH_TARGET - ACTION_ICON) / 2 else ACTION_PAD;
}
pub fn actionWidth(touch: bool) f32 {
    return ACTION_ICON + 2 * actionPad(touch);
}
/// Action row = one action plus the 4pt gap above it.
pub fn actionRowHeight(touch: bool) f32 {
    return actionWidth(touch) + (ACTION_ROW_H - actionWidth(false));
}
/// Row-text budgets are written as `card_w - <room for desktop actions>`;
/// on phones the same actions are twice as wide, so the reserved room scales.
pub fn touchTextBudget(card_w: f32, max_w: f32, touch: bool) f32 {
    if (!touch) return max_w;
    const reserved = @max(0, card_w - max_w);
    return @max(0, card_w - reserved * actionWidth(true) / actionWidth(false));
}

/// Lines a wrapped title occupies (1..lines). The footer still reserves
/// `lines`; only the title box shrinks so the meta line follows it directly.
pub fn titleLinesUsed(wrapped: []const u8, lines: u8) u8 {
    const most: usize = @max(1, lines);
    return @intCast(@min(most, std.mem.count(u8, wrapped, "\n") + 1));
}

pub fn footerHeight(footer: Footer, metrics: Metrics) f32 {
    const title = metrics.title_line * @as(f32, @floatFromInt(footer.title_lines));
    const meta = metrics.meta_line * @as(f32, @floatFromInt(footer.meta_lines));
    const row: f32 = if (footer.action_row) metrics.action_row else 0;
    return @ceil(TITLE_GAP + title + meta + row + SLACK);
}

/// Outer height of one card including its top and bottom margins — the
/// virtualized gallery's row pitch.
pub fn rowPitch(cover_h: f32, footer_h: f32, margin: f32) f32 {
    return cover_h + footer_h + 2 * margin;
}

pub const Columns = struct { count: usize, card_w: f32 };

/// Responsive columns: as many `target_w` cards as fit (at least `min_count`),
/// then stretch them to fill the width exactly, margins included.
pub fn columns(avail_w: f32, target_w: f32, margin: f32, min_count: usize, max_count: usize) Columns {
    const gutter = 2 * margin;
    const fit: usize = if (avail_w <= 0 or target_w <= 0) 1 else @intFromFloat(@max(1, @floor(avail_w / (target_w + gutter))));
    const count = std.math.clamp(fit, @max(1, min_count), @max(@max(1, min_count), max_count));
    const n: f32 = @floatFromInt(count);
    return .{ .count = count, .card_w = @max(1, (avail_w - n * gutter) / n) };
}

test "cover aspects" {
    try std.testing.expectEqual(@as(f32, 150), coverHeight(100, .poster));
    try std.testing.expectEqual(@as(f32, 100), coverHeight(100, .square));
    try std.testing.expectEqual(@as(f32, 90), coverHeight(160, .wide));
}

test "footer fits every requested line plus the action row (clipped-footer regression)" {
    const m: Metrics = .{ .title_line = 15.2, .meta_line = 12.6 };
    // Poster: two-line title + one action row.
    const poster = footerHeight(.{ .title_lines = 2, .action_row = true }, m);
    try std.testing.expect(poster >= TITLE_GAP + 2 * 15.2 + ACTION_ROW_H);
    try std.testing.expectEqual(@floor(poster), poster);
    // Square: one title line + one meta line, no actions.
    const square = footerHeight(.{ .title_lines = 1, .meta_lines = 1 }, m);
    try std.testing.expect(square >= TITLE_GAP + 15.2 + 12.6);
    try std.testing.expect(square < poster);
}

test "phone card actions meet the 44pt touch target and the footer reserves them" {
    try std.testing.expect(actionWidth(true) >= TOUCH_TARGET);
    try std.testing.expectEqual(ACTION_ROW_H, actionRowHeight(false));
    try std.testing.expectEqual(@as(f32, 22), actionWidth(false));
    try std.testing.expect(actionRowHeight(true) >= TOUCH_TARGET);
    const footer: Footer = .{ .title_lines = 2, .action_row = true };
    const desk = footerHeight(footer, .{ .title_line = 15, .meta_line = 13 });
    const touch = footerHeight(footer, .{ .title_line = 15, .meta_line = 13, .action_row = actionRowHeight(true) });
    try std.testing.expect(touch >= TITLE_GAP + 30 + TOUCH_TARGET);
    try std.testing.expectEqual(desk, footerHeight(footer, .{ .title_line = 15, .meta_line = 13 }));
    // A budget that left room for two desktop actions leaves room for two touch ones.
    try std.testing.expectEqual(@as(f32, 120 - 48), touchTextBudget(120, 120 - 48, false));
    try std.testing.expectEqual(@as(f32, 120 - 96), touchTextBudget(120, 120 - 48, true));
    try std.testing.expectEqual(@as(f32, 0), touchTextBudget(60, 0, true));
}

test "row pitch includes both margins" {
    try std.testing.expectEqual(@as(f32, 150 + 80 + 8), rowPitch(150, 80, 4));
}

test "columns fill the width and honour bounds" {
    const c = columns(900, 160, 4, 2, 8);
    try std.testing.expectEqual(@as(usize, 5), c.count);
    try std.testing.expectApproxEqAbs(@as(f32, 900), c.card_w * 5 + 5 * 8, 0.01);
    // Narrow pages still keep the minimum count.
    try std.testing.expectEqual(@as(usize, 2), columns(200, 160, 4, 2, 8).count);
    // Very wide pages stop at the cap.
    try std.testing.expectEqual(@as(usize, 8), columns(4000, 160, 4, 2, 8).count);
    // Degenerate input never divides by zero.
    try std.testing.expect(columns(0, 0, 4, 1, 4).card_w >= 1);
}

test "regression: a one-line title leaves no blank line above the meta line" {
    try std.testing.expectEqual(@as(u8, 1), titleLinesUsed("Heat", 2));
    try std.testing.expectEqual(@as(u8, 2), titleLinesUsed("The Lord of the\nRings", 2));
    try std.testing.expectEqual(@as(u8, 2), titleLinesUsed("a\nb\nc", 2));
    try std.testing.expectEqual(@as(u8, 1), titleLinesUsed("", 0));
}
