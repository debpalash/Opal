//! Phone Settings: ONE pane. A list of sections (icon + label + chevron, 44pt
//! rows) pushes one section full-width with a back control. Desktop and
//! tablets keep the two-pane layout (section nav column + content).
//!
//! Before this, phones got the desktop "compact" layout: an icon-only section
//! rail beside the content, next to the app's own navigation — two rails of
//! icons and ~280pt left for segmented controls.
const std = @import("std");

/// A mobile Settings region narrower than this uses the phone layout
/// (iPhone portrait ~340–402pt, landscape ~750pt; iPad portrait 744pt+ wide
/// with its own nav column keeps two panes only above this).
pub const PHONE_MAX_W: f32 = 600;
/// Section rows and the back control (>= mobile_layout_pure.MIN_TOUCH).
pub const ROW_H: f32 = 44;

/// `region_w` is 0 on the first paint; fall back to the window width so a
/// phone never flashes the two-pane layout.
pub fn phoneMode(mobile: bool, region_w: f32, window_w: f32) bool {
    if (!mobile) return false;
    const w = if (region_w > 1) region_w else window_w;
    return w > 1 and w < PHONE_MAX_W;
}

/// The second, icon-only section rail exists only in the two-pane layout.
pub fn showSectionRail(phone: bool) bool {
    return !phone;
}

/// Phone navigation state (UI thread). `tab` is the SettingsTab backing int.
pub const Nav = struct { seen: bool = false, detail: bool = false, tab: u32 = 0 };

/// Per-frame update. `fresh`: Settings was not on screen last frame.
/// - first visit, or coming back to the tab last shown → the section list;
/// - the tab was changed from outside (a deep link "open Settings › Network",
///   or a link inside a section) → that section.
pub fn frame(nav: Nav, fresh: bool, tab: u32) Nav {
    if (!nav.seen) return .{ .seen = true, .detail = false, .tab = tab };
    if (tab != nav.tab) return .{ .seen = true, .detail = true, .tab = tab };
    if (fresh) return .{ .seen = true, .detail = false, .tab = tab };
    return nav;
}

/// Tapping a section row.
pub fn open(tab: u32) Nav {
    return .{ .seen = true, .detail = true, .tab = tab };
}

/// The back control returns to the section list.
pub fn back(nav: Nav) Nav {
    return .{ .seen = true, .detail = false, .tab = nav.tab };
}

test "regression: phone settings has no second section rail" {
    try std.testing.expect(phoneMode(true, 340, 402));
    try std.testing.expect(phoneMode(true, 394, 402));
    try std.testing.expect(!showSectionRail(phoneMode(true, 340, 402)));
    // Desktop (any width) and iPad keep the two-pane layout with its rail.
    try std.testing.expect(!phoneMode(false, 340, 402));
    try std.testing.expect(showSectionRail(phoneMode(false, 340, 402)));
    try std.testing.expect(!phoneMode(true, 820, 1024));
    // First paint (region 0) on a phone is already the phone layout.
    try std.testing.expect(phoneMode(true, 0, 402));
    try std.testing.expect(!phoneMode(true, 0, 0));
}

test "phone settings: list, push a section, back to the list" {
    var nav = frame(.{}, true, 0);
    try std.testing.expect(!nav.detail); // first visit lands on the list
    nav = open(3);
    nav = frame(nav, false, 3);
    try std.testing.expect(nav.detail and nav.tab == 3);
    nav = back(nav);
    nav = frame(nav, false, 3);
    try std.testing.expect(!nav.detail);
}

test "phone settings: re-entering shows the list, a deep link opens its section" {
    var nav = frame(open(2), false, 2);
    try std.testing.expect(nav.detail);
    // Left Settings and came back to the same tab → list.
    nav = frame(nav, true, 2);
    try std.testing.expect(!nav.detail);
    // Someone navigated to Settings › tab 5 → that section, fresh or not.
    try std.testing.expect(frame(nav, true, 5).detail);
    try std.testing.expect(frame(nav, false, 5).detail);
}

test "phone settings rows meet the 44pt touch target" {
    try std.testing.expect(ROW_H >= 44);
}
