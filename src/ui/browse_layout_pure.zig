//! The page shell owns the one global title-search input. Provider browsing
//! keeps local filters and configuration; legacy layouts retain local search.
const std = @import("std");
pub fn showLocalSearch(page_shell_enabled: bool) bool {
    return !page_shell_enabled;
}
pub fn toolbarHeight(body_font_size: f32) f32 {
    return @max(40, body_font_size * 1.5 + 16);
}
test "browse toolbar height retains room for large-font controls" {
    try std.testing.expectEqual(@as(f32, 40), toolbarHeight(14));
    try std.testing.expect(toolbarHeight(24) >= 24 * 1.5 + 16);
}
test "page shell has one title search and legacy browse retains local search" {
    try std.testing.expect(!showLocalSearch(true));
    try std.testing.expect(showLocalSearch(false));
}

// ── Phone browse policy ──
// iPhone (portrait 402pt wide, ~340–402pt of content) used the desktop column
// math: a 160–320pt target width fit once, so every grid showed ONE giant
// poster per row. Phones get a fixed density instead; desktop and tablets
// keep their policy untouched (callers pass `mobile` = platform_pure.mobile).
const card_pure = @import("media_card_pure.zig");
pub const Columns = card_pure.Columns;
/// Content narrower than this on a mobile build is a phone grid.
pub const PHONE_MAX_W: f32 = 480;
/// Below this, poster/square grids drop from three to two columns.
pub const PHONE_TWO_COL_BELOW: f32 = 330;
/// Below this, 16:9 channel grids drop from two columns to one.
pub const PHONE_WIDE_ONE_COL_BELOW: f32 = 300;
/// A device whose SHORT side is under this is a phone (in either
/// orientation); iPads start at 744pt.
pub const PHONE_SHORT_SIDE_MAX: f32 = 500;

/// Phone-sized touch device (drives compact footers and 44pt card actions).
pub fn phoneDevice(mobile: bool, window_w: f32, window_h: f32) bool {
    if (!mobile) return false;
    const short = @min(window_w, window_h);
    return short > 1 and short < PHONE_SHORT_SIDE_MAX;
}
/// Phone column policy applies to this grid width (0 = first paint → no).
pub fn phoneGrid(mobile: bool, content_w: f32) bool {
    return mobile and content_w > 1 and content_w < PHONE_MAX_W;
}
pub fn phoneColumnCount(aspect: card_pure.Aspect, content_w: f32) usize {
    return switch (aspect) {
        .poster, .square => if (content_w < PHONE_TWO_COL_BELOW) 2 else 3,
        .wide => if (content_w < PHONE_WIDE_ONE_COL_BELOW) 1 else 2,
    };
}
/// `count` cards filling `avail_w` exactly, margins included.
pub fn fill(avail_w: f32, count: usize, margin: f32) Columns {
    const n: usize = @max(1, count);
    const nf: f32 = @floatFromInt(n);
    return .{ .count = n, .card_w = @max(1, (avail_w - nf * 2 * margin) / nf) };
}
/// Every catalog grid: phone density on phones, `media_card_pure.columns` otherwise.
pub fn gridColumns(phone: bool, aspect: card_pure.Aspect, avail_w: f32, target_w: f32, margin: f32, min_count: usize, max_count: usize) Columns {
    if (phone) return fill(avail_w, phoneColumnCount(aspect, avail_w), margin);
    return card_pure.columns(avail_w, target_w, margin, min_count, max_count);
}
/// Video results stay a one-column 16:9 list on phones.
pub fn videoColumns(phone: bool, avail_w: f32, target_w: f32, margin: f32, min_count: usize, max_count: usize) Columns {
    if (phone) return fill(avail_w, 1, margin);
    return card_pure.columns(avail_w, target_w, margin, min_count, max_count);
}
/// Movies & TV gallery. Desktop: the user's size preference sets the density
/// (6–8 columns cap on wide pages, two columns once two 160pt cards fit).
pub fn posterGallery(phone: bool, avail_w: f32, target_pref: f32, gutter: f32) Columns {
    if (phone) return fill(avail_w, phoneColumnCount(.poster, avail_w), gutter / 2);
    const target_w: f32 = @max(160, target_pref);
    const column_cap: usize = @max(6, @min(8, @as(usize, @intFromFloat(1440.0 / target_w))));
    const min_cols: usize = if (avail_w >= 2 * (160 + gutter)) 2 else 1;
    const cols: usize = @max(min_cols, @min(column_cap, @as(usize, @intFromFloat(@max(0, (avail_w + gutter) / (target_w + gutter))))));
    return .{ .count = cols, .card_w = @max(1, (avail_w - @as(f32, @floatFromInt(cols)) * gutter) / @as(f32, @floatFromInt(cols))) };
}
/// Phone cards: two-line title + one meta line; the cover tap is the action
/// and secondary actions live in the long-press menu.
pub fn cardFooter(phone: bool, desktop: card_pure.Footer) card_pure.Footer {
    return if (phone) .{ .title_lines = @min(desktop.title_lines, 2), .meta_lines = 1 } else desktop;
}

test "regression: phone movie grid is not one giant poster per row" {
    // Today's content beside the rail (340 → 332 usable) and the tab-bar
    // layout (402 → 394), with the Large size preference that used to win.
    for ([_]f32{ 332, 372, 394 }) |w| {
        const g = posterGallery(true, w, 320, 8);
        try std.testing.expectEqual(@as(usize, 3), g.count);
        try std.testing.expect(g.card_w * 3 + 3 * 8 <= w + 0.01);
        try std.testing.expect(g.card_w >= 96);
    }
    try std.testing.expectEqual(@as(usize, 2), posterGallery(true, 320, 160, 8).count);
    // Desktop keeps its rule (a 332pt desktop window is one column, as before).
    try std.testing.expectEqual(@as(usize, 1), posterGallery(false, 332, 320, 8).count);
    try std.testing.expectEqual(@as(usize, 7), posterGallery(false, 1200, 160, 8).count);
    try std.testing.expectEqual(@as(usize, 2), posterGallery(false, 400, 320, 8).count);
}
test "regression: phone radio and catalog grids are not one giant square per row" {
    const g = gridColumns(true, .square, 332, 170, 4, 1, 12);
    try std.testing.expectEqual(@as(usize, 3), g.count);
    try std.testing.expectApproxEqAbs(@as(f32, 332), g.card_w * 3 + 3 * 8, 0.01);
    try std.testing.expectEqual(@as(usize, 2), gridColumns(true, .poster, 300, 150, 4, 1, 12).count);
    // Desktop: identical to media_card_pure.columns.
    const d = gridColumns(false, .square, 332, 170, 4, 1, 12);
    const want = card_pure.columns(332, 170, 4, 1, 12);
    try std.testing.expectEqual(want.count, d.count);
    try std.testing.expectEqual(want.card_w, d.card_w);
}
test "phone Live TV shows two 16:9 channels and video stays a one-column list" {
    try std.testing.expectEqual(@as(usize, 2), gridColumns(true, .wide, 380, 170, 4, 1, 12).count);
    try std.testing.expectEqual(@as(usize, 1), gridColumns(true, .wide, 280, 170, 4, 1, 12).count);
    try std.testing.expectEqual(@as(usize, 1), videoColumns(true, 394, 280, 4, 1, 12).count);
    try std.testing.expectEqual(card_pure.columns(1200, 280, 4, 1, 12).count, videoColumns(false, 1200, 280, 4, 1, 12).count);
}
test "phone policy never reaches desktop or tablet layouts" {
    try std.testing.expect(!phoneGrid(false, 332));
    try std.testing.expect(phoneGrid(true, 332));
    try std.testing.expect(!phoneGrid(true, 0)); // first paint
    try std.testing.expect(!phoneGrid(true, 744)); // iPad portrait
    try std.testing.expect(phoneDevice(true, 402, 874));
    try std.testing.expect(phoneDevice(true, 874, 402)); // landscape phone
    try std.testing.expect(!phoneDevice(true, 744, 1133));
    try std.testing.expect(!phoneDevice(false, 402, 874));
}
test "phone card footer is a two-line title plus one meta line" {
    const desk: card_pure.Footer = .{ .title_lines = 2, .action_row = true };
    const f = cardFooter(true, desk);
    try std.testing.expect(!f.action_row and f.title_lines == 2 and f.meta_lines == 1);
    try std.testing.expectEqual(desk, cardFooter(false, desk));
    const m: card_pure.Metrics = .{ .title_line = 15, .meta_line = 13 };
    try std.testing.expect(card_pure.footerHeight(f, m) < card_pure.footerHeight(.{ .title_lines = 2, .meta_lines = 1, .action_row = true }, m));
}
