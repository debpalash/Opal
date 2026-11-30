//! Reusable muted inline media player, isolated from watch history and queues.
const std = @import("std");
const dvui = @import("dvui");
const c = @import("../core/c.zig").mpv;
const sdl = @import("../core/c.zig").sdl;
const alloc = @import("../core/alloc.zig").allocator;
const workers = @import("../core/workers.zig");
fn destroyHandle(handle: *c.mpv_handle) void {
    c.mpv_terminate_destroy(handle);
}
var initializations: usize = 0;
pub fn initializationCountForTest() usize {
    return initializations;
}
pub const Player = struct {
    handle: ?*c.mpv_handle = null,
    renderer: ?*c.mpv_render_context = null,
    pixels: ?[]u8 = null,
    texture: ?dvui.Texture = null,
    ready: bool = false,
    failed: bool = false,
    paused: bool = false,
    const width: u32 = 1280;
    const height: u32 = 720;
    pub fn start(self: *Player, url: []const u8, referer: []const u8) bool {
        if (comptime @import("build_options").headless) return false;
        if (self.handle != null and self.renderer != null and self.pixels != null) {
            self.stop();
            var ref: [2049]u8 = undefined;
            const value = @import("opal-fmt").bufPrintZ(&ref, "{s}", .{referer}) catch return false;
            _ = c.mpv_set_property_string(self.handle.?, "options/referrer", value);
            return @import("../player/player.zig").loadDetached(self.handle.?, .{ .url = url });
        }
        self.deinit();
        self.handle = c.mpv_create() orelse {
            self.failed = true;
            return false;
        };
        const handle = self.handle.?;
        const opts = [_][2][*:0]const u8{
            .{ "config", "no" },                .{ "terminal", "no" },        .{ "load-scripts", "no" }, .{ "vo", "libmpv" },
            .{ "audio", "no" },                 .{ "loop-file", "inf" },      .{ "keep-open", "yes" },   .{ "idle", "yes" },
            .{ "save-position-on-quit", "no" }, .{ "resume-playback", "no" }, .{ "sub-auto", "no" },     .{ "input-default-bindings", "no" },
            .{ "network-timeout", "12" },       .{ "ytdl", "no" },
        };
        for (opts) |opt| _ = c.mpv_set_option_string(handle, opt[0], opt[1]);
        // Same decoder choice as the main player (hardware with copy-back):
        // a looping 720p preview decoded in software kept a CPU core busy.
        _ = c.mpv_set_option_string(handle, "hwdec", @import("../player/hwdec_feedback_pure.zig").optionValue(@import("../core/state.zig").app.hwdec_enabled, @import("builtin").abi.isAndroid(), true));
        var ref: [2049]u8 = undefined;
        if (referer.len > 0) if (@import("opal-fmt").bufPrintZ(&ref, "{s}", .{referer})) |z| {
            _ = c.mpv_set_option_string(handle, "referrer", z);
        } else |_| {};
        if (c.mpv_initialize(handle) < 0) {
            self.failed = true;
            return false;
        }
        if (@import("builtin").is_test) initializations += 1;
        var params = [_]c.mpv_render_param{
            .{ .type = c.MPV_RENDER_PARAM_API_TYPE, .data = @constCast(c.MPV_RENDER_API_TYPE_SW) },
            .{ .type = c.MPV_RENDER_PARAM_INVALID, .data = null },
        };
        if (c.mpv_render_context_create(&self.renderer, handle, &params) < 0) {
            self.failed = true;
            return false;
        }
        self.pixels = alloc.alloc(u8, width * height * 4) catch {
            self.failed = true;
            return false;
        };
        if (!@import("../player/player.zig").loadDetached(handle, .{ .url = url })) {
            self.failed = true;
            return false;
        }
        return true;
    }
    /// Reuse the decoder, render context and streaming texture while browsing.
    pub fn stop(self: *Player) void {
        if (self.handle) |handle| {
            var args = [_][*c]const u8{ "stop", null };
            _ = c.mpv_command_async(handle, 0, &args);
            var unpaused: c_int = 0;
            _ = c.mpv_set_property(handle, "pause", c.MPV_FORMAT_FLAG, &unpaused);
        }
        self.ready = false;
        self.failed = false;
        self.paused = false;
    }
    pub fn togglePause(self: *Player) void {
        const handle = self.handle orelse return;
        var paused: c_int = if (self.paused) 0 else 1;
        if (c.mpv_set_property(handle, "pause", c.MPV_FORMAT_FLAG, &paused) >= 0) self.paused = !self.paused;
    }
    pub fn draw(self: *Player, w: f32, h: f32) bool {
        if (comptime @import("build_options").headless) return false;
        const handle = self.handle orelse return false;
        for (0..16) |_| {
            const event = c.mpv_wait_event(handle, 0);
            if (event == null or event.*.event_id == c.MPV_EVENT_NONE) break;
            if (event.*.event_id == c.MPV_EVENT_START_FILE) {
                self.failed = false;
                self.ready = false;
            }
            if (event.*.event_id == c.MPV_EVENT_END_FILE) {
                const end: *const c.mpv_event_end_file = @ptrCast(@alignCast(event.*.data));
                if (end.reason == c.MPV_END_FILE_REASON_ERROR) self.failed = true;
            }
        }
        const ctx = self.renderer orelse return false;
        const pixels = self.pixels orelse return false;
        if (c.mpv_render_context_update(ctx) & c.MPV_RENDER_UPDATE_FRAME != 0) {
            const size = [2]c_int{ width, height };
            const stride: usize = width * 4;
            const blocking: c_int = 0;
            var params = [_]c.mpv_render_param{
                .{ .type = c.MPV_RENDER_PARAM_SW_SIZE, .data = @constCast(&size) },
                .{ .type = c.MPV_RENDER_PARAM_SW_FORMAT, .data = @constCast("rgb0") },
                .{ .type = c.MPV_RENDER_PARAM_SW_STRIDE, .data = @constCast(&stride) },
                .{ .type = c.MPV_RENDER_PARAM_SW_POINTER, .data = pixels.ptr },
                .{ .type = c.MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, .data = @constCast(&blocking) },
                .{ .type = c.MPV_RENDER_PARAM_INVALID, .data = null },
            };
            if (c.mpv_render_context_render(ctx, &params) >= 0) {
                if (self.texture == null) {
                    const renderer: *sdl.SDL_Renderer = @ptrCast(@alignCast(dvui.currentWindow().backend.impl.renderer));
                    if (sdl.SDL_CreateTexture(renderer, sdl.SDL_PIXELFORMAT_RGBX32, sdl.SDL_TEXTUREACCESS_STREAMING, width, height)) |tex| {
                        _ = sdl.SDL_SetTextureBlendMode(tex, sdl.SDL_BLENDMODE_NONE);
                        _ = sdl.SDL_SetTextureScaleMode(tex, if (@import("../core/platform_pure.zig").sdl3) sdl.SDL_SCALEMODE_LINEAR else sdl.SDL_ScaleModeLinear);
                        self.texture = .{ .ptr = tex, .width = width, .height = height, .format = .rgbx_32, .interpolation = .linear, .wrap_u = .clamp, .wrap_v = .clamp };
                    }
                }
                if (self.texture) |tex| self.ready = @import("../core/sdl_result_pure.zig").succeeded(sdl.SDL_UpdateTexture(@ptrCast(@alignCast(tex.ptr)), null, pixels.ptr, width * 4));
            }
        }
        // Muted ambient preview: 30 Hz covers 24/25/30 fps sources and halves
        // the full-window repaints a 60 Hz poll cost (policy floors it further).
        if (!self.paused and !self.failed) @import("components.zig").animatedRefresh(33_333);
        if (self.ready) if (self.texture) |tex| {
            _ = dvui.image(@src(), .{ .source = .{ .texture = tex } }, .{ .gravity_x = 0.5, .gravity_y = 0.5, .min_size_content = .{ .w = w, .h = h }, .max_size_content = .{ .w = w, .h = h } });
            return true;
        };
        return false;
    }
    pub fn deinit(self: *Player) void {
        if (self.renderer) |ctx| c.mpv_render_context_free(ctx);
        // Network teardown can wait on provider I/O. The render context and
        // texture stay on their owner thread; retire only the mpv core off it.
        if (self.handle) |handle| workers.spawn(destroyHandle, .{handle}) catch destroyHandle(handle);
        if (self.pixels) |pixels| alloc.free(pixels);
        var none: ?[]u8 = null;
        @import("../core/poster.zig").deinitPoster(&none, &self.texture);
        self.* = .{};
    }
};
