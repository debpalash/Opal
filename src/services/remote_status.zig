//! Now Playing projection for the web companion.
//!
//! The player owns many transient fields; this module turns one mutex-protected
//! snapshot into a stable, bounded JSON contract. Artwork source URLs remain
//! server-side because Plex/Jellyfin URLs can contain credentials.

const std = @import("std");
const state = @import("../core/state.zig");
const c = @import("../core/c.zig");
const io_g = @import("../core/io_global.zig");
const txt = @import("../core/text.zig");
const wire = @import("remote_http.zig");

/// Caller must hold `state.players_mutex` for the complete call.
pub fn build(buf: []u8) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    const party = @import("watch_party.zig");
    const casting = @import("cast.zig").is_casting.load(.acquire);
    const party_role = party.role;
    const party_peers = party.peerCount();
    if (state.app.active_player_idx >= state.app.players.items.len) {
        w.print("{{\"active\":false,\"pos\":0,\"dur\":0,\"vol\":0,\"paused\":true,\"loading\":false,\"buffering\":false,\"recovering\":false,\"error\":\"\",\"retryable\":false,\"title\":\"No media\",\"subtitle\":\"\",\"overview\":\"\",\"kind\":\"\",\"year\":\"\",\"extra\":\"\",\"rating\":0,\"source\":\"\",\"has_art\":false,\"art_key\":\"\",\"casting\":{s},\"party_role\":\"{s}\",\"party_peers\":{d}}}", .{
            if (casting) "true" else "false",
            @tagName(party_role),
            party_peers,
        }) catch return buf[0..0];
        return buf[0..w.end];
    }

    const player = state.app.players.items[state.app.active_player_idx];
    const playback = player.playbackSnapshot();

    // The player already mirrors the title into np_title / loading_title from
    // its event loop, and `title_source` only ever fell back to mpv when BOTH
    // were empty. Fetching it unconditionally therefore cost a blocking
    // mpv_get_property IPC inside players_mutex — a lock the render thread also
    // takes — once per second, per connected SSE client, purely to discard the
    // answer. Pay for the IPC only in the case that actually reads it.
    var mpv_title_buf: [512]u8 = undefined;
    const cached_title = if (player.np_title_len > 0)
        player.np_title[0..@min(player.np_title_len, player.np_title.len)]
    else if (player.loading_title_len > 0)
        player.loading_title[0..@min(player.loading_title_len, player.loading_title.len)]
    else
        "";
    var mpv_title: []const u8 = "No media";
    if (cached_title.len == 0) {
        var title_prop: [*c]u8 = null;
        _ = c.mpv.mpv_get_property(player.mpv_ctx, "media-title", c.mpv.MPV_FORMAT_STRING, @ptrCast(&title_prop));
        defer if (title_prop != null) c.mpv.mpv_free(@ptrCast(title_prop));
        if (title_prop != null) {
            const span = std.mem.span(title_prop);
            const n = @min(span.len, mpv_title_buf.len);
            @memcpy(mpv_title_buf[0..n], span[0..n]);
            mpv_title = mpv_title_buf[0..n];
        }
    }

    var title_copy: [512]u8 = undefined;
    const title = txt.safeUtf8Buf(if (cached_title.len > 0) cached_title else mpv_title, &title_copy);
    var subtitle_copy: [192]u8 = undefined;
    const subtitle = txt.safeUtf8Buf(player.np_subtitle[0..@min(player.np_subtitle_len, player.np_subtitle.len)], &subtitle_copy);
    var overview_copy: [400]u8 = undefined;
    const overview = txt.safeUtf8Buf(player.loading_overview[0..@min(player.loading_overview_len, player.loading_overview.len)], &overview_copy);
    var year_copy: [8]u8 = undefined;
    const year = txt.safeUtf8Buf(player.loading_year[0..@min(player.loading_year_len, player.loading_year.len)], &year_copy);
    var extra_copy: [96]u8 = undefined;
    const extra = txt.safeUtf8Buf(player.loading_extra[0..@min(player.loading_extra_len, player.loading_extra.len)], &extra_copy);

    const art_source = if (player.np_art_url_len > 0)
        player.np_art_url[0..@min(player.np_art_url_len, player.np_art_url.len)]
    else
        player.loading_art[0..@min(player.loading_art_len, player.loading_art.len)];
    const art_key = if (art_source.len > 0) std.hash.Wyhash.hash(0, art_source) else 0;
    const has_context = player.loading_title_len > 0 or player.loading_art_len > 0 or player.loading_overview_len > 0;
    const kind = if (has_context)
        @tagName(@import("../core/loading_pure.zig").MediaKind.fromInt(player.loading_kind))
    else
        "";

    const now = io_g.milliTimestamp();
    const recovering = player.last_error_time > 0 and now >= player.last_error_time and now - player.last_error_time <= 5000;
    const loading = player.is_loading or (player.is_torrent and !player.torrent_is_ready);
    const buffering = playback.paused_for_cache or player.is_buffering_paused;
    const active = player.current_url_len > 0 or player.plugin_retry_pending or loading or !std.mem.eql(u8, title, "No media");
    const raw_rating: f64 = @floatCast(player.loading_rating);
    const rating = std.math.clamp(finite(raw_rating, 0), 0, 10);
    const load_error = txt.safeUtf8(player.load_error[0..@min(player.load_error_len, player.load_error.len)]);
    const retryable = load_error.len > 0 and !player.missingEpisode() and (player.current_url_len > 0 or player.plugin_retry_pending);

    w.print("{{\"active\":{s},\"pos\":{d:.1},\"dur\":{d:.1},\"vol\":{d:.0},\"paused\":{s},\"loading\":{s},\"buffering\":{s},\"recovering\":{s},\"error\":\"", .{
        if (active) "true" else "false",
        @max(0, finite(playback.time_pos, 0)),
        @max(0, finite(playback.duration, 0)),
        @max(0, finite(playback.volume, 0)),
        if (playback.paused) "true" else "false",
        if (loading) "true" else "false",
        if (buffering) "true" else "false",
        if (recovering) "true" else "false",
    }) catch return buf[0..0];
    wire.writeJsonString(&w, load_error);
    w.print("\",\"retryable\":{s},\"title\":\"", .{if (retryable) "true" else "false"}) catch return buf[0..0];
    // Playback stages expose actionable progress without revealing URLs.
    wire.writeJsonString(&w, title);
    const stage: []const u8 = if (load_error.len > 0) "Stopped" else if (player.plugin_retry_pending and loading) "Resolving source" else if (buffering) "Buffering" else if (loading) "Connecting" else if (playback.paused) "Paused" else "Playing";
    w.print("\",\"podcast\":{s},\"alternate_label\":\"", .{if (player.playback_origin == .podcast) "true" else "false"}) catch return buf[0..0];
    wire.writeJsonString(&w, player.alternateLabel());
    w.print("\",\"can_choose_source\":{s},\"source_fallback\":{s},\"stage\":\"{s}", .{ if (player.source_search_query_len > 0) "true" else "false", if (player.allow_source_fallback) "true" else "false", stage }) catch return buf[0..0];
    w.writeAll("\",\"source_query\":\"") catch return buf[0..0];
    wire.writeJsonString(&w, player.source_search_query[0..player.source_search_query_len]);
    w.writeAll("\",\"subtitle\":\"") catch return buf[0..0];
    wire.writeJsonString(&w, subtitle);
    w.writeAll("\",\"overview\":\"") catch return buf[0..0];
    wire.writeJsonString(&w, overview);
    w.writeAll("\",\"kind\":\"") catch return buf[0..0];
    wire.writeJsonString(&w, kind);
    w.writeAll("\",\"year\":\"") catch return buf[0..0];
    wire.writeJsonString(&w, year);
    w.writeAll("\",\"extra\":\"") catch return buf[0..0];
    wire.writeJsonString(&w, extra);
    w.print("\",\"rating\":{d:.1},\"source\":\"{s}\",\"video_width\":{d},\"video_height\":{d},\"stream_height\":{d},\"has_art\":{s},\"art_key\":\"{x:0>16}\",\"casting\":{s},\"party_role\":\"{s}\",\"party_peers\":{d}}}", .{
        rating,
        if (player.is_torrent) "torrent" else "direct",
        @max(0, player.cached_video_width),
        @max(0, player.cached_video_height),
        player.youtube_active_height,
        if (art_source.len > 0) "true" else "false",
        art_key,
        if (casting) "true" else "false",
        @tagName(party_role),
        party_peers,
    }) catch return buf[0..0];
    return buf[0..w.end];
}

fn finite(value: f64, fallback: f64) f64 {
    return if (std.math.isNan(value) or std.math.isInf(value)) fallback else value;
}
