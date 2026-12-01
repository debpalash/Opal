//! Phone navigation (mobile builds, phone-sized screens): a bottom tab bar
//! replaces the left icon rail, and Browse / More open full-screen hubs.
//! Pure decisions only — which layout applies, which tab is lit for a route,
//! what a tap does to the hub, and when the bar shows. Routes are passed by
//! tag name so this file stays free of the router/state imports.
const std = @import("std");

pub const Tab = enum(u3) { home, search, library, browse, more };
pub const tabs = [_]Tab{ .home, .search, .library, .browse, .more };

/// Full-screen destination hub opened from a tab (none = the route's page).
pub const Hub = enum(u2) { none, browse, more };

/// Short side (pt) below which a mobile screen is a phone. iPad mini's short
/// side is 744, the largest phone's 440.
pub const PHONE_SHORT_SIDE_MAX: f32 = 600;
/// Bar content height: a 44pt touch target plus room for the label.
pub const BAR_HEIGHT: f32 = 50;
pub const MIN_TOUCH: f32 = @import("mobile_layout_pure.zig").MIN_TOUCH;
pub const ICON: f32 = 22;
/// The home indicator sits in the bottom ~13pt of its safe inset; the bar's
/// fill runs under it while labels stay above it.
pub const HOME_INDICATOR_BAND: f32 = 14;
/// A touch this close (pt) to the bottom edge brings a hidden bar back.
pub const BOTTOM_EDGE: f32 = 24;

pub fn usePhoneNav(mobile: bool, width: f32, height: f32) bool {
    if (!mobile) return false;
    const short = @min(width, height);
    return std.math.isFinite(short) and short > 0 and short < PHONE_SHORT_SIDE_MAX;
}

/// Tab lit for `route` (a router.Route tag name). Scoped search results belong
/// to their content destination (Browse), like the desktop rail. Player and
/// unknown routes light nothing.
pub fn activeTab(route: []const u8, scoped_search: bool, hub: Hub) ?Tab {
    switch (hub) {
        .browse => return .browse,
        .more => return .more,
        .none => {},
    }
    if (eq(route, "home")) return .home;
    if (eq(route, "search")) return if (scoped_search) .browse else .search;
    if (eq(route, "library") or eq(route, "connect")) return .library;
    if (eq(route, "browse") or eq(route, "watching")) return .browse;
    if (eq(route, "player")) return null;
    for ([_][]const u8{ "downloads", "queue", "history", "assistant", "settings", "plugins", "system", "agents" }) |r| {
        if (eq(route, r)) return .more;
    }
    return null;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Hub after tapping `tab`: Browse / More toggle their hub; every other tab
/// closes it (and navigates).
pub fn hubAfterTap(tab: Tab, hub: Hub) Hub {
    return switch (tab) {
        .browse => if (hub == .browse) .none else .browse,
        .more => if (hub == .more) .none else .more,
        else => .none,
    };
}

pub const Visibility = struct {
    on_player: bool = false,
    immersive_reader: bool = false,
    keyboard_open: bool = false,
    /// Scroll auto-hide state (rail_autohide_pure.State.visible).
    scroll_visible: bool = true,
    hub_open: bool = false,
};

/// The bar hides on the Player route, in full-screen readers, under the
/// keyboard, and while reading (scrolling down) — but never over an open hub,
/// which is navigation itself.
pub fn barVisible(v: Visibility) bool {
    if (v.on_player or v.keyboard_open) return false;
    if (v.hub_open) return true;
    return !v.immersive_reader and v.scroll_visible;
}

/// Padding below the bar's content: the safe inset minus the indicator band,
/// so the fill reaches the edge and the labels clear the home indicator.
pub fn bottomPad(safe_bottom: f32) f32 {
    if (!std.math.isFinite(safe_bottom)) return 0;
    return std.math.clamp(safe_bottom - HOME_INDICATOR_BAND, 0, 40);
}

/// A touch press at `y_from_bottom` pt above the screen's bottom edge reveals
/// a hidden bar (Safari-style toolbar reveal).
pub fn revealsBar(y_from_bottom: f32) bool {
    return y_from_bottom >= 0 and y_from_bottom <= BOTTOM_EDGE;
}

test "phone layout: mobile phones only, both orientations; tablets and desktop keep the rail" {
    try std.testing.expect(usePhoneNav(true, 402, 874));
    try std.testing.expect(usePhoneNav(true, 874, 402));
    try std.testing.expect(usePhoneNav(true, 320, 568));
    try std.testing.expect(!usePhoneNav(true, 744, 1133)); // iPad mini
    try std.testing.expect(!usePhoneNav(true, 1366, 1024));
    try std.testing.expect(!usePhoneNav(false, 402, 874)); // narrow desktop window
    try std.testing.expect(!usePhoneNav(true, 0, 0));
}

test "active tab follows the route; scoped search belongs to Browse; hubs win" {
    try std.testing.expectEqual(Tab.home, activeTab("home", false, .none).?);
    try std.testing.expectEqual(Tab.search, activeTab("search", false, .none).?);
    try std.testing.expectEqual(Tab.browse, activeTab("search", true, .none).?);
    try std.testing.expectEqual(Tab.library, activeTab("library", false, .none).?);
    try std.testing.expectEqual(Tab.library, activeTab("connect", false, .none).?);
    try std.testing.expectEqual(Tab.browse, activeTab("browse", false, .none).?);
    try std.testing.expectEqual(Tab.browse, activeTab("watching", false, .none).?);
    for ([_][]const u8{ "downloads", "queue", "history", "assistant", "settings", "plugins", "system", "agents" }) |r|
        try std.testing.expectEqual(Tab.more, activeTab(r, false, .none).?);
    try std.testing.expect(activeTab("player", false, .none) == null);
    try std.testing.expect(activeTab("nonexistent", false, .none) == null);
    try std.testing.expectEqual(Tab.browse, activeTab("home", false, .browse).?);
    try std.testing.expectEqual(Tab.more, activeTab("browse", false, .more).?);
}

test "Browse and More toggle their hub; other tabs close it" {
    try std.testing.expectEqual(Hub.browse, hubAfterTap(.browse, .none));
    try std.testing.expectEqual(Hub.none, hubAfterTap(.browse, .browse));
    try std.testing.expectEqual(Hub.browse, hubAfterTap(.browse, .more));
    try std.testing.expectEqual(Hub.more, hubAfterTap(.more, .browse));
    try std.testing.expectEqual(Hub.none, hubAfterTap(.more, .more));
    for ([_]Tab{ .home, .search, .library }) |t| {
        try std.testing.expectEqual(Hub.none, hubAfterTap(t, .browse));
        try std.testing.expectEqual(Hub.none, hubAfterTap(t, .none));
    }
}

test "bar hides on player, readers, keyboard and scroll-down; never over a hub" {
    try std.testing.expect(barVisible(.{}));
    try std.testing.expect(!barVisible(.{ .on_player = true }));
    try std.testing.expect(!barVisible(.{ .immersive_reader = true }));
    try std.testing.expect(!barVisible(.{ .keyboard_open = true }));
    try std.testing.expect(!barVisible(.{ .scroll_visible = false }));
    try std.testing.expect(barVisible(.{ .scroll_visible = false, .hub_open = true }));
    try std.testing.expect(!barVisible(.{ .hub_open = true, .keyboard_open = true }));
    try std.testing.expect(!barVisible(.{ .hub_open = true, .on_player = true }));
}

test "tab targets meet 44pt and labels clear the home indicator" {
    try std.testing.expect(BAR_HEIGHT >= MIN_TOUCH);
    // Five tabs on the narrowest phone (320pt) are still >= 44pt wide.
    try std.testing.expect(320.0 / @as(f32, tabs.len) >= MIN_TOUCH);
    try std.testing.expectEqual(@as(f32, 20), bottomPad(34)); // portrait Face ID
    try std.testing.expectEqual(@as(f32, 7), bottomPad(21)); // landscape
    try std.testing.expectEqual(@as(f32, 0), bottomPad(0)); // home button
    try std.testing.expectEqual(@as(f32, 0), bottomPad(std.math.nan(f32)));
    try std.testing.expect(revealsBar(10) and !revealsBar(200) and !revealsBar(-1));
}

/// Tallest the page body may be on a phone: the container's height minus
/// what sits above the body (its y) and the bars below it. Never negative;
/// unbounded before the first measured frame.
pub fn bodyMaxHeight(container_h: f32, body_y: f32, below_h: f32) f32 {
    if (!(container_h > 0) or !std.math.isFinite(container_h)) return std.math.floatMax(f32);
    return @max(0, container_h - @max(0, body_y) - @max(0, below_h));
}

test "regression: a page without a scroll area cannot push the tab bar off screen" {
    // 874pt screen, 60pt of top chrome, mini-player + tab bar = 130pt.
    try std.testing.expectEqual(@as(f32, 684), bodyMaxHeight(874, 60, 130));
    try std.testing.expectEqual(@as(f32, 0), bodyMaxHeight(100, 60, 130));
    try std.testing.expectEqual(std.math.floatMax(f32), bodyMaxHeight(0, 0, 0));
}

/// Gap between a phone bottom sheet and the screen edge (or keyboard).
pub const SHEET_GAP: f32 = 8;

pub const Origin = struct { x: f32, y: f32 };

/// Phones present dialogs as a floating bottom sheet: centred horizontally,
/// resting SHEET_GAP above the bottom edge — or above the keyboard while one
/// is up. A sheet taller than the room left pins to the top instead.
pub fn sheetOrigin(screen_w: f32, screen_h: f32, w: f32, h: f32, keyboard: f32) Origin {
    return .{
        .x = @max(0, (screen_w - w) / 2),
        .y = @max(0, screen_h - h - @max(0, keyboard) - SHEET_GAP),
    };
}

test "regression: phone dialogs sit at the bottom, not floating mid-screen" {
    const o = sheetOrigin(393, 852, 369, 300, 0);
    try std.testing.expectEqual(@as(f32, 12), o.x);
    try std.testing.expectEqual(@as(f32, 852 - 300 - SHEET_GAP), o.y);
    // Keyboard up: the sheet rides above it.
    try std.testing.expectEqual(@as(f32, 852 - 300 - 336 - SHEET_GAP), sheetOrigin(393, 852, 369, 300, 336).y);
    // Taller than the room left: pinned to the top, never off screen.
    try std.testing.expectEqual(@as(f32, 0), sheetOrigin(393, 852, 369, 900, 0).y);
}
