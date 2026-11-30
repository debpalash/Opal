//! Native macOS menu actions. Objective-C only queues small action codes;
//! application state is changed here on the UI thread during appFrame.

const builtin = @import("builtin");
const std = @import("std");
const c = @import("../core/c.zig");
const state = @import("../core/state.zig");

const enabled = builtin.os.tag == .macos and !@import("build_options").headless;

extern fn opal_app_identity_init() void;
extern fn opal_app_menu_init(logo: [*]const u8, logo_len: usize) void;
extern fn opal_app_menu_poll() c_int;
extern fn opal_app_menu_set_wake(callback: *const fn () callconv(.c) void) void;
extern fn opal_app_menu_test_new_tab() void;
extern fn opal_app_menu_browser_context(active: c_int) void;
extern fn opal_app_close_window() void;
extern fn opal_window_unify_titlebar(sdl_window: ?*anyopaque) f64;

/// Opt-in unified title bar; returns the traffic-light inset (pt), 0 if off.
pub fn unifyTitlebar(sdl_window: ?*anyopaque) f32 {
    if (!enabled) return 0;
    return @floatCast(opal_window_unify_titlebar(sdl_window));
}

pub fn initIdentity() void {
    if (enabled) opal_app_identity_init();
}

pub fn init() void {
    if (enabled) {
        opal_app_menu_set_wake(wake);
        const logo = @embedFile("../ui/opal_logo_64.png");
        opal_app_menu_init(logo.ptr, logo.len);
    }
}

fn wake() callconv(.c) void {
    state.wakeUi();
}

pub fn verifyWakeForTest() !void {
    if (comptime !enabled or !builtin.is_test) return;
    const Probe = struct {
        var called: std.atomic.Value(bool) = .init(false);
        fn callback() callconv(.c) void {
            called.store(true, .release);
        }
    };
    while (opal_app_menu_poll() != 0) {}
    Probe.called.store(false, .release);
    opal_app_menu_set_wake(Probe.callback);
    defer opal_app_menu_set_wake(wake);
    opal_app_menu_test_new_tab();
    try std.testing.expect(Probe.called.load(.acquire));
    try std.testing.expectEqual(@as(c_int, 11), opal_app_menu_poll());
    try std.testing.expectEqual(@as(c_int, 0), opal_app_menu_poll());
}

pub fn frameTick() void {
    if (!enabled) return;
    const browser_active = state.app.router.current == .browse and state.app.browse_source == .Web and @import("../ui/browser_hub.zig").browsing();
    opal_app_menu_browser_context(@intFromBool(browser_active));
    var budget: u8 = 8;
    while (budget > 0) : (budget -= 1) {
        switch (opal_app_menu_poll()) {
            0 => return,
            1 => @import("../ui/ui.zig").triggerFileOpen(),
            2 => state.app.router.navigate(.settings),
            3 => state.app.router.navigate(.home),
            4 => state.app.router.navigate(.search),
            5 => state.app.router.navigate(.browse),
            6 => if (activePlayer()) |p| p.togglePause(),
            7 => seekRelative(-10),
            8 => seekRelative(10),
            9 => {
                if (state.app.players.items.len > 0) {
                    state.app.fullscreen_player_idx = if (state.app.fullscreen_player_idx == null)
                        state.app.active_player_idx
                    else
                        null;
                }
            },
            10 => {
                state.app.settings_tab = .About;
                state.app.router.navigate(.settings);
            },
            11 => {
                @import("../services/browser.zig").newTab("");
                state.navigateToTabNow(.Web);
            },
            12 => {
                if (state.app.router.current == .browse and state.app.browse_source == .Web and @import("../ui/browser_hub.zig").browsing()) {
                    const tabs = @import("../services/browser.zig").tabsView();
                    @import("../services/browser.zig").closeTab(tabs.items[tabs.active].id);
                } else opal_app_close_window();
            },
            else => {},
        }
        state.wakeUi();
    }
}

fn activePlayer() ?*@import("../player/player.zig").MediaPlayer {
    if (state.app.active_player_idx >= state.app.players.items.len) return null;
    return state.app.players.items[state.app.active_player_idx];
}

fn seekRelative(seconds: i8) void {
    const p = activePlayer() orelse return;
    var buf: [32]u8 = undefined;
    const cmd = @import("opal-fmt").bufPrintZ(&buf, "seek {d}", .{seconds}) catch return;
    _ = c.mpv.mpv_command_string(p.mpv_ctx, cmd.ptr);
}
