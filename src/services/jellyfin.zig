const std = @import("std");
const dvui = @import("dvui");
const state = @import("../core/state.zig");
const player = @import("../player/player.zig");
const workers = @import("../core/workers.zig");

const alloc = @import("../core/alloc.zig").allocator;

var store_mutex: @import("../core/sync.zig").Mutex = .{};
var publication_gen: u64 = 0;
var auth_request: @import("../core/latest_request.zig").Gate = .{};

const RecoveryRequest = struct {
    item_id: [64]u8 = std.mem.zeroes([64]u8),
    item_id_len: usize = 0,
    identity: [128]u8 = std.mem.zeroes([128]u8),
    identity_len: usize = 0,
    player_idx: usize = 0,
};

var recovery_active = std.atomic.Value(bool).init(false);
var recovery_ready = std.atomic.Value(bool).init(false);
var recovery_player_idx: usize = 0;
var recovery_identity: [128]u8 = std.mem.zeroes([128]u8);
var recovery_identity_len: usize = 0;
var recovery_url: [4096]u8 = std.mem.zeroes([4096]u8);
var recovery_url_len: usize = 0;
var recovery_error: [128]u8 = std.mem.zeroes([128]u8);
var recovery_error_len: usize = 0;

pub const PresentationItem = struct {
    id: [64]u8,
    id_len: usize,
    name: [256]u8,
    name_len: usize,
    media_type: [32]u8,
    media_type_len: usize,
    year: u16,
    overview: [512]u8,
    overview_len: usize,
    is_folder: bool,
    has_image: bool,
    runtime_ticks: i64,
    played_ticks: i64,
    is_favorite: bool,
    is_played: bool,
};

pub const RemoteItem = PresentationItem;

fn copyPresentationItem(item: state.JfItem) PresentationItem {
    return .{
        .id = item.id,
        .id_len = @min(item.id_len, item.id.len),
        .name = item.name,
        .name_len = @min(item.name_len, item.name.len),
        .media_type = item.media_type,
        .media_type_len = @min(item.media_type_len, item.media_type.len),
        .year = item.year,
        .overview = item.overview,
        .overview_len = @min(item.overview_len, item.overview.len),
        .is_folder = item.is_folder,
        .has_image = item.has_image,
        .runtime_ticks = item.runtime_ticks,
        .played_ticks = item.played_ticks,
        .is_favorite = item.is_favorite,
        .is_played = item.is_played,
    };
}

pub const DesktopSnapshot = struct {
    generation: u64,
    connected: bool,
    loading: bool,
    resume_loaded: bool,
    view: state.JfView,
    server: [256]u8,
    server_len: usize,
    login_error: [128]u8,
    login_error_len: usize,
    parent_name: [128]u8,
    parent_name_len: usize,
    libraries: [16]state.JfLibrary,
    library_count: usize,
    items: [320]PresentationItem,
    item_count: usize,
    resume_items: [16]PresentationItem,
    resume_count: usize,
};

/// Desktop presentation value. No GPU handle, heap slice, or pointer into a
/// worker-owned buffer crosses the feature-store boundary.
pub fn desktopSnapshot() DesktopSnapshot {
    store_mutex.lock();
    defer store_mutex.unlock();
    var out: DesktopSnapshot = undefined;
    out.generation = publication_gen;
    out.connected = state.app.jf.connected;
    out.loading = state.app.jf.is_loading.load(.acquire);
    out.resume_loaded = state.app.jf.resume_loaded.load(.acquire);
    out.view = state.app.jf.view;
    out.server = state.app.jf.server_url;
    out.server_len = @min(state.app.jf.server_url_len, out.server.len);
    out.login_error = state.app.jf.login_error;
    out.login_error_len = @min(state.app.jf.login_error_len, out.login_error.len);
    out.parent_name = state.app.jf.parent_name;
    out.parent_name_len = @min(state.app.jf.parent_name_len, out.parent_name.len);
    out.libraries = state.app.jf.libraries;
    out.library_count = @min(state.app.jf.library_count, out.libraries.len);
    out.item_count = @min(state.app.jf.item_count, out.items.len);
    for (0..out.item_count) |i| out.items[i] = copyPresentationItem(state.app.jf.items[i]);
    out.resume_count = @min(state.app.jf.resume_count, out.resume_items.len);
    for (0..out.resume_count) |i| out.resume_items[i] = copyPresentationItem(state.app.jf.resume_items[i]);
    return out;
}

pub const RemoteSnapshot = struct {
    generation: u64,
    connected: bool,
    loading: bool,
    error_text: [128]u8,
    error_len: usize,
    libraries: [16]state.JfLibrary,
    library_count: usize,
    items: [320]RemoteItem,
    item_count: usize,
};

/// Copy a presentation-safe snapshot. GPU handles and pixel slices never cross
/// this boundary, so HTTP readers cannot retain worker-mutated pointers.
pub fn remoteSnapshot() RemoteSnapshot {
    store_mutex.lock();
    defer store_mutex.unlock();
    var out: RemoteSnapshot = undefined;
    out.generation = publication_gen;
    out.connected = state.app.jf.connected;
    out.loading = state.app.jf.is_loading.load(.acquire);
    out.error_text = state.app.jf.login_error;
    out.error_len = @min(state.app.jf.login_error_len, out.error_text.len);
    out.libraries = state.app.jf.libraries;
    out.library_count = @min(state.app.jf.library_count, out.libraries.len);
    out.item_count = @min(state.app.jf.item_count, out.items.len);
    for (0..out.item_count) |i| {
        const item = state.app.jf.items[i];
        out.items[i] = copyPresentationItem(item);
    }
    return out;
}

pub const ConnectionSnapshot = struct {
    connected: bool,
    server: [256]u8,
    server_len: usize,
    token: [256]u8,
    token_len: usize,
    user_id: [64]u8,
    user_id_len: usize,
};

pub fn connectionSnapshot() ConnectionSnapshot {
    store_mutex.lock();
    defer store_mutex.unlock();
    return .{
        .connected = state.app.jf.connected,
        .server = state.app.jf.server_url,
        .server_len = @min(state.app.jf.server_url_len, state.app.jf.server_url.len),
        .token = state.app.jf.token,
        .token_len = @min(state.app.jf.token_len, state.app.jf.token.len),
        .user_id = state.app.jf.user_id,
        .user_id_len = @min(state.app.jf.user_id_len, state.app.jf.user_id.len),
    };
}

/// Build an authenticated poster URL from a locked credential snapshot. The
/// returned bytes live only in the caller's buffer and never expose a slice of
/// mutable feature state.
pub fn primaryImageUrl(item_id: []const u8, out: *[512]u8) ?[]const u8 {
    const connection = connectionSnapshot();
    if (!connection.connected) return null;
    return @import("jellyfin_pure.zig").primaryImageUrl(
        connection.server[0..connection.server_len],
        item_id,
        connection.token[0..connection.token_len],
        out,
    );
}

pub fn openSearch() void {
    store_mutex.lock();
    defer store_mutex.unlock();
    state.app.jf.view = .Search;
    publication_gen +%= 1;
}

pub fn searchFor(query: []const u8) void {
    store_mutex.lock();
    @memset(&state.app.jf.search_buf, 0);
    const n = @min(query.len, state.app.jf.search_buf.len - 1);
    @memcpy(state.app.jf.search_buf[0..n], query[0..n]);
    store_mutex.unlock();
    searchItems();
}

pub fn openLibrary(id: []const u8, name: []const u8) void {
    store_mutex.lock();
    state.app.jf.nav_depth = 0;
    const n = @min(name.len, state.app.jf.parent_name.len);
    @memcpy(state.app.jf.parent_name[0..n], name[0..n]);
    state.app.jf.parent_name_len = n;
    state.app.jf.view = .Browse;
    publication_gen +%= 1;
    store_mutex.unlock();
    fetchItems(id);
}

pub fn openFolder(id: []const u8, name: []const u8) void {
    pushNav();
    store_mutex.lock();
    const n = @min(name.len, state.app.jf.parent_name.len);
    @memcpy(state.app.jf.parent_name[0..n], name[0..n]);
    state.app.jf.parent_name_len = n;
    publication_gen +%= 1;
    store_mutex.unlock();
    fetchItems(id);
}

// On refetch/disconnect the old JfItems own a GPU poster_tex + heap
// poster_pixels that resetting item_count alone would leak. dvui.textureDestroyLater
// is UI-thread only, so workers (parseItemsResponse) and the possibly-off-UI-thread
// disconnect() queue the old textures here; fetchPoster (UI thread) drains them.
var pending_tex_free: [512]dvui.Texture = undefined;
var pending_tex_free_count: usize = 0;
var pending_pix_free: [512][]u8 = undefined;
var pending_pix_free_count: usize = 0;
var pending_tex_free_mutex: @import("../core/sync.zig").Mutex = .{};

fn queueJfTexFree(tex: dvui.Texture) void {
    pending_tex_free_mutex.lock();
    defer pending_tex_free_mutex.unlock();
    if (pending_tex_free_count < pending_tex_free.len) {
        pending_tex_free[pending_tex_free_count] = tex;
        pending_tex_free_count += 1;
    }
}

fn queueJfPixFree(px: []u8) void {
    pending_tex_free_mutex.lock();
    defer pending_tex_free_mutex.unlock();
    if (pending_pix_free_count < pending_pix_free.len) {
        pending_pix_free[pending_pix_free_count] = px;
        pending_pix_free_count += 1;
    }
}

/// Destroy queued poster textures + free queued pixel buffers. UI-THREAD ONLY.
fn drainJfTexFrees() void {
    pending_tex_free_mutex.lock();
    defer pending_tex_free_mutex.unlock();
    for (pending_tex_free[0..pending_tex_free_count]) |t| dvui.textureDestroyLater(t);
    pending_tex_free_count = 0;
    for (pending_pix_free[0..pending_pix_free_count]) |px| alloc.free(px);
    pending_pix_free_count = 0;
}

/// Queue an item's GPU texture AND its pixel buffer for UI-thread freeing.
/// Called from the fetch WORKER thread, so neither can be freed here: the UI
/// thread may be mid-read of poster_pixels in textureCreate (use-after-free
/// otherwise). Queue both; the UI drains them in drainJfTexFrees next pass.
fn freeItemPoster(item: *state.JfItem) void {
    if (item.poster_tex) |t| {
        queueJfTexFree(t);
        item.poster_tex = null;
    }
    if (item.poster_pixels) |px| {
        queueJfPixFree(px);
        item.poster_pixels = null;
    }
}

fn escapeJsonStr(input: []const u8, out: *[256]u8) []const u8 {
    var o: usize = 0;
    for (input) |ch| {
        if (o + 2 > out.len) break;
        if (ch == '\\') {
            out[o] = '\\';
            out[o + 1] = '\\';
            o += 2;
        } else if (ch == '"') {
            out[o] = '\\';
            out[o + 1] = '"';
            o += 2;
        } else {
            out[o] = ch;
            o += 1;
        }
    }
    return out[0..o];
}

// ══════════════════════════════════════════════════════════
// Authentication
// ══════════════════════════════════════════════════════════

pub fn configureLogin(server: []const u8, username: []const u8, password: []const u8) void {
    store_mutex.lock();
    auth_request.cancel(&state.app.jf.is_loading);
    defer store_mutex.unlock();
    const slen = @min(server.len, state.app.jf.server_url.len);
    @memcpy(state.app.jf.server_url[0..slen], server[0..slen]);
    state.app.jf.server_url_len = slen;
    @memset(&state.app.jf.login_user_buf, 0);
    const ulen = @min(username.len, state.app.jf.login_user_buf.len - 1);
    @memcpy(state.app.jf.login_user_buf[0..ulen], username[0..ulen]);
    @memset(&state.app.jf.login_pass_buf, 0);
    const plen = @min(password.len, state.app.jf.login_pass_buf.len - 1);
    @memcpy(state.app.jf.login_pass_buf[0..plen], password[0..plen]);
}

pub fn authenticate() void {
    if (state.app.jf.is_loading.load(.acquire)) return;
    const generation = auth_request.begin(&state.app.jf.is_loading);
    state.app.jf.login_error_len = 0;

    workers.spawn(struct {
        fn worker(my_gen: u32) void {
            defer {
                auth_request.finish(my_gen, &state.app.jf.is_loading);
            }

            // Snapshot the server URL + credentials into worker-local buffers
            // BEFORE the network call. is_loading only prevents a re-spawn — it
            // does NOT stop the UI thread from editing server_url/login_user_buf/
            // login_pass_buf (the user typing in the login fields) while this
            // worker reads them mid-request. Reading them directly during the
            // HTTP call is a torn read; copy the bytes up-front and use only the
            // local copies for the rest of the request.
            var server_buf: [256]u8 = undefined;
            store_mutex.lock();
            if (!auth_request.isCurrent(my_gen)) {
                store_mutex.unlock();
                return;
            }
            const server_len = @min(state.app.jf.server_url_len, server_buf.len);
            @memcpy(server_buf[0..server_len], state.app.jf.server_url[0..server_len]);
            var user_buf_local: [128]u8 = undefined;
            @memcpy(&user_buf_local, &state.app.jf.login_user_buf);
            var pass_buf_local: [128]u8 = undefined;
            @memcpy(&pass_buf_local, &state.app.jf.login_pass_buf);
            @memset(&state.app.jf.login_pass_buf, 0);
            store_mutex.unlock();
            defer @memset(&pass_buf_local, 0);
            const server = server_buf[0..server_len];

            if (server.len == 0) {
                setLoginErrorExpected(my_gen, "Server URL is empty");
                return;
            }

            // Get username (null-terminated -> slice) from the local snapshot.
            const user = blk: {
                const idx = std.mem.indexOfScalar(u8, &user_buf_local, 0) orelse user_buf_local.len;
                break :blk user_buf_local[0..idx];
            };
            const pass = blk: {
                const idx = std.mem.indexOfScalar(u8, &pass_buf_local, 0) orelse pass_buf_local.len;
                break :blk pass_buf_local[0..idx];
            };

            if (user.len == 0) {
                setLoginErrorExpected(my_gen, "Username is empty");
                return;
            }

            // Build POST body: {"Username": "xxx", "Pw": "yyy"}
            var safe_user: [256]u8 = undefined;
            var safe_pass: [256]u8 = undefined;
            const su = escapeJsonStr(user, &safe_user);
            const sp = escapeJsonStr(pass, &safe_pass);
            var body_buf: [512]u8 = undefined;
            const body = std.fmt.bufPrint(&body_buf, "{{\"Username\":\"{s}\",\"Pw\":\"{s}\"}}", .{ su, sp }) catch {
                setLoginErrorExpected(my_gen, "Failed to build request");
                return;
            };

            var url_buf: [512]u8 = undefined;
            const url = std.fmt.bufPrint(&url_buf, "{s}/Users/AuthenticateByName", .{server}) catch return;

            var auth_hdr: [256]u8 = undefined;
            const device_id = if (state.app.install_id[0] != 0) state.app.install_id[0..] else "opal";
            const auth_val = std.fmt.bufPrint(&auth_hdr, "Authorization: MediaBrowser Client=\"Opal\", Device=\"Desktop\", DeviceId=\"{s}\", Version=\"{s}\"", .{ device_id, @import("../core/app_meta.zig").version }) catch return;

            var resp_buf: [16384]u8 = undefined;
            var response_status: ?std.http.Status = null;
            @import("../core/rate_limit.zig").acquireUrl(url, 20.0);
            const resp = @import("../core/http.zig").fetch(url, &resp_buf, .{
                .method = .POST,
                .payload = body,
                .content_type = "application/json",
                .auth_header = auth_val,
                .timeout_secs = 10,
                .cancel_epoch = .{ .epoch32 = .{ .value = &auth_request.generation, .expected = my_gen } },
                .status_out = &response_status,
            }) orelse {
                if (response_status) |status| {
                    if (@import("jellyfin_pure.zig").authRejected(@backingInt(status))) {
                        setLoginErrorExpected(my_gen, "Sign-in rejected — check credentials");
                        return;
                    }
                }
                setLoginErrorExpected(my_gen, "Server unavailable — check address and network");
                return;
            };

            // Extract AccessToken
            const token = extractJsonString(resp, "\"AccessToken\":\"") orelse {
                setLoginErrorExpected(my_gen, "Auth failed — check credentials");
                return;
            };

            // Extract User.Id (nested inside "User":{...,"Id":"xxx"})
            // The first "Id" is the session Id, so we need to find the one after "User":
            const uid = blk: {
                const user_key = "\"User\":";
                const user_idx = std.mem.indexOf(u8, resp, user_key) orelse {
                    // Fallback: try first "Id" if no "User" found
                    break :blk extractJsonString(resp, "\"Id\":\"") orelse {
                        setLoginErrorExpected(my_gen, "Could not parse user ID");
                        return;
                    };
                };
                break :blk extractJsonString(resp[user_idx..], "\"Id\":\"") orelse {
                    setLoginErrorExpected(my_gen, "Could not parse user ID");
                    return;
                };
            };

            // Store credentials
            store_mutex.lock();
            if (!auth_request.isCurrent(my_gen)) {
                store_mutex.unlock();
                return;
            }
            const tlen = @min(token.len, state.app.jf.token.len);
            @memcpy(state.app.jf.token[0..tlen], token[0..tlen]);
            state.app.jf.token_len = tlen;

            const ulen = @min(uid.len, state.app.jf.user_id.len);
            @memcpy(state.app.jf.user_id[0..ulen], uid[0..ulen]);
            state.app.jf.user_id_len = ulen;

            state.app.jf.connected = true;
            publication_gen +%= 1;
            store_mutex.unlock();
            state.markConfigDirty();

            // Immediately fetch libraries
            fetchLibrariesSync();
        }
    }.worker, .{generation}) catch {
        auth_request.finish(generation, &state.app.jf.is_loading);
    };
}

// ══════════════════════════════════════════════════════════
// Library / Item Fetching
// ══════════════════════════════════════════════════════════

pub fn fetchLibraries() void {
    if (state.app.jf.is_loading.load(.acquire) or !state.app.jf.connected) return;
    state.app.jf.is_loading.store(true, .release);

    workers.spawn(struct {
        fn worker() void {
            defer {
                state.app.jf.is_loading.store(false, .release);
            }
            fetchLibrariesSync();
        }
    }.worker, .{}) catch {
        state.app.jf.is_loading.store(false, .release);
    };
}

fn fetchLibrariesSync() void {
    const server = state.app.jf.server_url[0..state.app.jf.server_url_len];
    const uid = state.app.jf.user_id[0..state.app.jf.user_id_len];

    var url_buf: [512]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "{s}/Users/{s}/Views", .{ server, uid }) catch return;

    const body = jfGet(url) orelse return;
    defer alloc.free(body);

    // Parse Items array
    store_mutex.lock();
    defer store_mutex.unlock();
    state.app.jf.library_count = 0;
    var pos: usize = 0;
    while (pos < body.len and state.app.jf.library_count < 16) {
        const item_start = std.mem.indexOf(u8, body[pos..], "{\"Name\":\"") orelse break;
        const abs_start = pos + item_start;

        const lib = &state.app.jf.libraries[state.app.jf.library_count];

        // Extract Name
        if (extractJsonStringAt(body, abs_start, "\"Name\":\"")) |name| {
            const nlen = @min(name.len, lib.name.len);
            @memcpy(lib.name[0..nlen], name[0..nlen]);
            lib.name_len = nlen;
        }

        // Extract Id
        if (extractJsonStringAt(body, abs_start, "\"Id\":\"")) |id| {
            const ilen = @min(id.len, lib.id.len);
            @memcpy(lib.id[0..ilen], id[0..ilen]);
            lib.id_len = ilen;
        }

        // Extract CollectionType
        if (extractJsonStringAt(body, abs_start, "\"CollectionType\":\"")) |ct| {
            const clen = @min(ct.len, lib.collection_type.len);
            @memcpy(lib.collection_type[0..clen], ct[0..clen]);
            lib.collection_type_len = clen;
        }

        state.app.jf.library_count += 1;
        pos = abs_start + 10;
    }
    publication_gen +%= 1;
}

pub fn fetchItems(parent_id: []const u8) void {
    if (state.app.jf.is_loading.load(.acquire) or !state.app.jf.connected) return;
    state.app.jf.is_loading.store(true, .release);

    // Store parent_id
    const plen = @min(parent_id.len, state.app.jf.parent_id.len);
    @memcpy(state.app.jf.parent_id[0..plen], parent_id[0..plen]);
    state.app.jf.parent_id_len = plen;

    // New browse context: snapshot the ParentId loadMore() will re-issue at
    // the next StartIndex, reset infinite-scroll pagination, and bump
    // paging_gen so an append in flight for the PREVIOUS library/search is
    // dropped rather than landing in this grid.
    current_source = .browse;
    const qlen = @min(plen, current_query.len);
    @memcpy(current_query[0..qlen], parent_id[0..qlen]);
    current_query_len = qlen;
    more_available = true;
    const my_gen = paging_gen.fetchAdd(1, .acq_rel) + 1;

    workers.spawn(struct {
        fn worker(gen: u32) void {
            defer {
                state.app.jf.is_loading.store(false, .release);
            }
            fetchItemsSync(state.app.jf.parent_id[0..state.app.jf.parent_id_len], false, gen, false);
        }
    }.worker, .{my_gen}) catch {
        state.app.jf.is_loading.store(false, .release);
    };
}

pub fn searchItems() void {
    if (state.app.jf.is_loading.load(.acquire) or !state.app.jf.connected) return;

    const qlen = std.mem.indexOfScalar(u8, &state.app.jf.search_buf, 0) orelse 0;
    if (qlen == 0) return;

    state.app.jf.is_loading.store(true, .release);

    // New search context: snapshot the query (search_buf is the live
    // textEntry the user can keep typing into) and reset pagination +
    // generation so an append in flight for the PREVIOUS search/library is
    // dropped.
    current_source = .search;
    const cqlen = @min(qlen, current_query.len);
    @memcpy(current_query[0..cqlen], state.app.jf.search_buf[0..cqlen]);
    current_query_len = cqlen;
    more_available = true;
    const my_gen = paging_gen.fetchAdd(1, .acq_rel) + 1;

    workers.spawn(struct {
        fn worker(gen: u32) void {
            defer {
                state.app.jf.is_loading.store(false, .release);
            }
            searchItemsSync(current_query[0..current_query_len], gen, false);
        }
    }.worker, .{my_gen}) catch {
        state.app.jf.is_loading.store(false, .release);
    };
}

/// One StartIndex/Limit window of a Jellyfin Search fetch. `append=false`
/// (fresh search) rewrites items[] from 0; `append=true` (loadMore) writes
/// starting at the current item_count. `my_gen` is checked against
/// `paging_gen` right before touching shared state so a search superseded by
/// a newer search/browse is dropped instead of corrupting the current grid.
fn searchItemsSync(query: []const u8, my_gen: u32, append: bool) void {
    const server = state.app.jf.server_url[0..state.app.jf.server_url_len];
    const uid = state.app.jf.user_id[0..state.app.jf.user_id_len];

    var enc_buf: [256]u8 = undefined;
    const enc = urlEncode(query, &enc_buf);

    const start_index: usize = if (append) state.app.jf.item_count else 0;
    var url_buf: [1024]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "{s}/Users/{s}/Items?SearchTerm={s}&Recursive=true&Limit={d}&StartIndex={d}&Fields=Overview,Path,MediaSources&IncludeItemTypes=Movie,Series,Episode,Audio,MusicAlbum", .{ server, uid, enc, JF_SEARCH_LIMIT, start_index }) catch return;

    const body = jfGet(url) orelse return;
    defer alloc.free(body);

    if (paging_gen.load(.acquire) != my_gen) return; // superseded by a newer search/browse

    const landed = parseItemsResponse(body, append);
    more_available = landed >= JF_SEARCH_LIMIT and state.app.jf.item_count < state.app.jf.items.len;
}

/// One StartIndex/Limit window of a Jellyfin library Browse fetch.
/// `append=false` (fresh ParentId open) rewrites items[] from 0;
/// `append=true` (loadMore) writes starting at the current item_count.
/// `my_gen` is checked against `paging_gen` right before touching shared
/// state so a fetch superseded by a newer browse/search is dropped instead
/// of corrupting the current grid.
fn fetchItemsSync(parent_id: []const u8, recursive: bool, my_gen: u32, append: bool) void {
    const server = state.app.jf.server_url[0..state.app.jf.server_url_len];
    const uid = state.app.jf.user_id[0..state.app.jf.user_id_len];

    var url_buf: [1024]u8 = undefined;
    const rec_str: []const u8 = if (recursive) "&Recursive=true" else "";
    const start_index: usize = if (append) state.app.jf.item_count else 0;
    const url = std.fmt.bufPrint(&url_buf, "{s}/Users/{s}/Items?ParentId={s}&Fields=Overview,Path,MediaSources&Limit={d}&StartIndex={d}{s}", .{ server, uid, parent_id, JF_PAGE_LIMIT, start_index, rec_str }) catch return;

    const body = jfGet(url) orelse return;
    defer alloc.free(body);

    if (paging_gen.load(.acquire) != my_gen) return; // superseded by a newer browse/search

    const landed = parseItemsResponse(body, append);
    more_available = landed >= JF_PAGE_LIMIT and state.app.jf.item_count < state.app.jf.items.len;
}

/// Parse one Jellyfin /Items response window into state.app.jf.items[].
/// `append=false`: frees the OLD result set's poster textures/pixels first
/// (resetting item_count alone would leak them) and writes from index 0.
/// `append=true` (infinite-scroll loadMore): writes starting at the current
/// item_count and never clears — items[] is a fixed [320]JfItem (state.zig),
/// so already-rendered cards' poster_tex/poster_pixels pointers stay valid
/// across the append (no realloc). item_count is only published once, at the
/// end, rather than incrementally per item — narrows the (pre-existing,
/// unsynchronized) window where the UI thread could read a count ahead of a
/// still-being-filled item. Returns the number of items landed in THIS
/// window: the caller compares it against the request Limit to decide
/// whether `more_available` should clear.
fn parseItemsResponse(body: []const u8, append: bool) usize {
    store_mutex.lock();
    defer store_mutex.unlock();
    const cap = state.app.jf.items.len;
    var count: usize = 0;
    if (append) {
        count = state.app.jf.item_count;
    } else {
        for (state.app.jf.items[0..state.app.jf.item_count]) |*old| freeItemPoster(old);
        count = 0;
    }
    const base = count;
    var pos: usize = 0;

    while (pos < body.len and count < cap) {
        // Find next item object by looking for "Id":"
        const id_key = "\"Id\":\"";
        const next_id = std.mem.indexOf(u8, body[pos..], id_key) orelse break;
        const abs = pos + next_id;

        // Find the enclosing object start
        const obj_start = blk: {
            var s = abs;
            while (s > 0) : (s -= 1) {
                if (body[s] == '{') break :blk s;
            }
            break :blk abs;
        };

        // Find obj end (simple brace counting)
        const obj_end = findObjEnd(body, obj_start);

        const obj = body[obj_start..obj_end];
        const item = &state.app.jf.items[count];
        item.* = std.mem.zeroes(state.JfItem);

        // Id
        if (extractJsonString(obj, "\"Id\":\"")) |id| {
            const ilen = @min(id.len, item.id.len);
            @memcpy(item.id[0..ilen], id[0..ilen]);
            item.id_len = ilen;
        }
        if (@import("jellyfin_pure.zig").firstMediaSourceId(obj)) |source_id| {
            const slen = @min(source_id.len, item.media_source_id.len);
            @memcpy(item.media_source_id[0..slen], source_id[0..slen]);
            item.media_source_id_len = slen;
        }

        // Name
        if (extractJsonString(obj, "\"Name\":\"")) |name| {
            const nlen = @min(name.len, item.name.len);
            @memcpy(item.name[0..nlen], name[0..nlen]);
            item.name_len = nlen;
        }

        // Type
        if (extractJsonString(obj, "\"Type\":\"")) |mt| {
            const mlen = @min(mt.len, item.media_type.len);
            @memcpy(item.media_type[0..mlen], mt[0..mlen]);
            item.media_type_len = mlen;

            // Folders: Series, Season, CollectionFolder, Folder, MusicAlbum
            item.is_folder = std.mem.eql(u8, mt, "Series") or
                std.mem.eql(u8, mt, "Season") or
                std.mem.eql(u8, mt, "CollectionFolder") or
                std.mem.eql(u8, mt, "Folder") or
                std.mem.eql(u8, mt, "MusicAlbum") or
                std.mem.eql(u8, mt, "BoxSet");
        }

        // ProductionYear
        if (extractJsonInt(obj, "\"ProductionYear\":")) |y| {
            item.year = @intCast(@min(y, 9999));
        }

        // Overview
        if (extractJsonString(obj, "\"Overview\":\"")) |ov| {
            const olen = @min(ov.len, item.overview.len);
            @memcpy(item.overview[0..olen], ov[0..olen]);
            item.overview_len = olen;
        }

        // RunTimeTicks
        if (extractJsonInt(obj, "\"RunTimeTicks\":")) |t| {
            item.runtime_ticks = t;
        }
        if (std.mem.indexOf(u8, obj, "\"UserData\":")) |ud_start| {
            const ud = obj[ud_start..];
            if (extractJsonInt(ud, "\"PlaybackPositionTicks\":")) |ticks|
                item.played_ticks = ticks;
            item.is_favorite = extractJsonBool(ud, "\"IsFavorite\":") orelse false;
            item.is_played = extractJsonBool(ud, "\"Played\":") orelse false;
        }

        // Primary image presence: Jellyfin serializes `"ImageTags":{"Primary":…}`
        // on items that have cover art. Scope the "Primary" lookup to the
        // ImageTags object so an unrelated field can't false-positive.
        if (std.mem.indexOf(u8, obj, "\"ImageTags\":{")) |it_at| {
            const it_start = it_at + "\"ImageTags\":".len;
            const it_end = findObjEnd(obj, it_start);
            item.has_image = std.mem.indexOf(u8, obj[it_start..it_end], "\"Primary\"") != null;
        }

        count += 1;
        pos = obj_end;
    }
    state.app.jf.item_count = count;
    publication_gen +%= 1;
    return count - base;
}

// ══════════════════════════════════════════════════════════
// Playback
// ══════════════════════════════════════════════════════════

const transcode_profile =
    \\{"EnableDirectPlay":false,"EnableDirectStream":false,"EnableTranscoding":true,"AllowVideoStreamCopy":true,"AllowAudioStreamCopy":true,"DeviceProfile":{"Name":"Opal compatibility","MaxStreamingBitrate":120000000,"TranscodingProfiles":[{"Container":"ts","Type":"Video","VideoCodec":"h264","AudioCodec":"aac","Protocol":"hls","Context":"Streaming","MaxAudioChannels":"8","MinSegments":1,"BreakOnNonKeyFrames":true}]}}
;

/// Begin a server-generated HLS fallback after both immediate direct-play URLs
/// failed. Normal playback never waits for this request.
pub fn requestTranscodeRecovery(identity: []const u8, player_idx: usize) bool {
    const prefix = "opal://jellyfin/video/";
    if (!std.mem.startsWith(u8, identity, prefix) or player_idx >= state.app.players.items.len) return false;
    const item_id = identity[prefix.len..];
    if (!@import("jellyfin_pure.zig").validItemId(item_id)) return false;
    if (recovery_active.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return false;

    var request: RecoveryRequest = .{ .player_idx = player_idx };
    request.item_id_len = item_id.len;
    @memcpy(request.item_id[0..item_id.len], item_id);
    request.identity_len = @min(identity.len, request.identity.len);
    @memcpy(request.identity[0..request.identity_len], identity[0..request.identity_len]);
    recovery_ready.store(false, .release);

    workers.spawn(struct {
        fn worker(req: RecoveryRequest) void {
            var connection = connectionSnapshot();
            defer @memset(&connection.token, 0);
            var user_id: [64]u8 = undefined;
            var user_id_len: usize = 0;
            store_mutex.lock();
            user_id_len = @min(state.app.jf.user_id_len, user_id.len);
            @memcpy(user_id[0..user_id_len], state.app.jf.user_id[0..user_id_len]);
            store_mutex.unlock();

            var url_buf: [512]u8 = undefined;
            var auth_buf: [600]u8 = undefined;
            defer @memset(&auth_buf, 0);
            var resolved_buf: [4096]u8 = undefined;
            var resolved: []const u8 = "";
            var failure: []const u8 = "Jellyfin could not provide a compatible stream";
            var response_status: ?std.http.Status = null;

            if (connection.connected and connection.server_len > 0 and connection.token_len > 0 and
                @import("jellyfin_pure.zig").validItemId(user_id[0..user_id_len]))
            request_block: {
                const url = std.fmt.bufPrint(&url_buf, "{s}/Items/{s}/PlaybackInfo?UserId={s}", .{
                    connection.server[0..connection.server_len],
                    req.item_id[0..req.item_id_len],
                    user_id[0..user_id_len],
                }) catch break :request_block;
                const device_id = if (state.app.install_id[0] != 0) state.app.install_id[0..] else "opal";
                const auth = std.fmt.bufPrint(&auth_buf, "Authorization: MediaBrowser Client=\"Opal\", Device=\"Desktop\", DeviceId=\"{s}\", Version=\"{s}\", Token=\"{s}\"", .{
                    device_id,
                    @import("../core/app_meta.zig").version,
                    connection.token[0..connection.token_len],
                }) catch break :request_block;
                const response_buf = alloc.alloc(u8, 256 * 1024) catch break :request_block;
                defer {
                    @memset(response_buf, 0);
                    alloc.free(response_buf);
                }
                @import("../core/rate_limit.zig").acquireUrl(url, 20.0);
                const response = @import("../core/http.zig").fetch(url, response_buf, .{
                    .method = .POST,
                    .payload = transcode_profile,
                    .content_type = "application/json",
                    .accept = "application/json",
                    .auth_header = auth,
                    .timeout_secs = 12,
                    .status_out = &response_status,
                }) orelse {
                    if (response_status) |status| if (@import("jellyfin_pure.zig").authRejected(@backingInt(status))) {
                        expireAuthSession();
                        failure = "Jellyfin session expired — reconnect to play";
                    };
                    break :request_block;
                };
                resolved = @import("jellyfin_pure.zig").transcodingUrl(connection.server[0..connection.server_len], response, &resolved_buf) orelse break :request_block;
            }

            recovery_player_idx = req.player_idx;
            recovery_identity_len = req.identity_len;
            @memcpy(recovery_identity[0..req.identity_len], req.identity[0..req.identity_len]);
            recovery_url_len = @min(resolved.len, recovery_url.len);
            if (recovery_url_len > 0) @memcpy(recovery_url[0..recovery_url_len], resolved[0..recovery_url_len]);
            recovery_error_len = if (recovery_url_len == 0) @min(failure.len, recovery_error.len) else 0;
            if (recovery_error_len > 0) @memcpy(recovery_error[0..recovery_error_len], failure[0..recovery_error_len]);
            recovery_ready.store(true, .release);
            state.wakeUi();
        }
    }.worker, .{request}) catch {
        recovery_active.store(false, .release);
        return false;
    };
    return true;
}

/// UI-thread publication point for the bounded recovery worker.
pub fn drainTranscodeRecovery() void {
    if (!recovery_ready.swap(false, .acq_rel)) return;
    defer recovery_active.store(false, .release);
    if (recovery_player_idx >= state.app.players.items.len) return;
    const p = state.app.players.items[recovery_player_idx];
    if (!std.mem.eql(u8, p.history_identity[0..p.history_identity_len], recovery_identity[0..recovery_identity_len])) return;
    if (recovery_url_len > 0) {
        p.applyServerRecovery(recovery_url[0..recovery_url_len]);
        state.showToast("Using Jellyfin compatible stream");
    } else {
        p.failServerRecovery(if (recovery_error_len > 0) recovery_error[0..recovery_error_len] else "Jellyfin playback negotiation failed");
    }
}

pub fn playItem(item_id: []const u8) void {
    playItemWithMetadata(item_id, "", cachedItemResume(item_id));
}

pub fn playItemWithMetadata(item_id: []const u8, selected_title: []const u8, resume_secs: ?f64) void {
    const jp = @import("jellyfin_pure.zig");
    if (!jp.validItemId(item_id)) return;
    const server = state.app.jf.server_url[0..state.app.jf.server_url_len];
    const token = state.app.jf.token[0..state.app.jf.token_len];

    if (server.len == 0 or token.len == 0) return;

    // Direct play starts immediately. When browse metadata identified a
    // preferred media version, target it first and retain the server-selected
    // generic stream as a one-shot pre-load fallback.
    var url_buf: [1024]u8 = undefined;
    var source_buf: [64]u8 = undefined;
    const source_id = cachedMediaSourceId(item_id, &source_buf);
    const url = jp.videoStreamUrl(server, item_id, source_id, &url_buf) orelse return;
    var fallback_buf: [1024]u8 = undefined;
    const fallback = if (source_id.len > 0) (jp.videoStreamUrl(server, item_id, "", &fallback_buf) orelse "") else "";
    var auth_buffer: [512]u8 = undefined;
    const authorization = @import("jellyfin_pure.zig").authorizationValue(&auth_buffer, token) orelse return;
    const headers = [_]player.HttpHeader{.{ .name = "Authorization", .value = authorization }};

    var deep_buf: [128]u8 = undefined;
    const deep = std.fmt.bufPrint(&deep_buf, "opal://jellyfin/video/{s}", .{item_id}) catch return;
    var title_buf: [256]u8 = undefined;
    const title = if (selected_title.len > 0) selected_title else cachedItemName(item_id, &title_buf);
    var art_buf: [512]u8 = undefined;
    const art = jp.primaryImageUrl(server, item_id, token, &art_buf) orelse "";
    @import("browser.zig").playDirect(.{
        .url = url,
        .fallback_url = fallback,
        .history_identity = deep,
        .restore_target = deep,
        .art_url = art,
        .title = title,
        .resume_position_secs = resume_secs,
        .headers = &headers,
    });
    state.showToast("Playing from Jellyfin");
}

fn cachedMediaSourceId(item_id: []const u8, out: []u8) []const u8 {
    store_mutex.lock();
    defer store_mutex.unlock();
    const groups = .{ state.app.jf.items[0..state.app.jf.item_count], state.app.jf.resume_items[0..state.app.jf.resume_count] };
    inline for (groups) |items| for (items) |item| {
        if (!std.mem.eql(u8, item.id[0..item.id_len], item_id) or item.media_source_id_len == 0) continue;
        const n = @min(item.media_source_id_len, out.len);
        @memcpy(out[0..n], item.media_source_id[0..n]);
        return out[0..n];
    };
    return "";
}

pub fn playAudioItem(item_id: []const u8) void {
    if (!@import("jellyfin_pure.zig").validItemId(item_id)) return;
    const server = state.app.jf.server_url[0..state.app.jf.server_url_len];
    const token = state.app.jf.token[0..state.app.jf.token_len];

    if (server.len == 0 or token.len == 0) return;

    var url_buf: [1024]u8 = undefined;
    const url = @import("opal-fmt").bufPrintZ(&url_buf, "{s}/Audio/{s}/universal?UserId={s}", .{
        server,
        item_id,
        state.app.jf.user_id[0..state.app.jf.user_id_len],
    }) catch return;
    var auth_buffer: [512]u8 = undefined;
    const authorization = @import("jellyfin_pure.zig").authorizationValue(&auth_buffer, token) orelse return;
    const headers = [_]player.HttpHeader{.{ .name = "Authorization", .value = authorization }};

    var deep_buf: [128]u8 = undefined;
    const deep = std.fmt.bufPrint(&deep_buf, "opal://jellyfin/audio/{s}", .{item_id}) catch return;
    var title_buf: [256]u8 = undefined;
    const title = cachedItemName(item_id, &title_buf);
    @import("browser.zig").playDirect(.{
        .url = url,
        .history_identity = deep,
        .restore_target = deep,
        .title = title,
        .resume_position_secs = cachedItemResume(item_id),
        .headers = &headers,
    });
    state.showToast("Playing audio from Jellyfin");
}

fn cachedItemName(item_id: []const u8, out: []u8) []const u8 {
    store_mutex.lock();
    defer store_mutex.unlock();
    const groups = .{ state.app.jf.items[0..state.app.jf.item_count], state.app.jf.resume_items[0..state.app.jf.resume_count] };
    inline for (groups) |items| for (items) |item| {
        if (std.mem.eql(u8, item.id[0..item.id_len], item_id)) {
            const n = @min(item.name_len, out.len);
            @memcpy(out[0..n], item.name[0..n]);
            return out[0..n];
        }
    };
    return "Jellyfin";
}

fn cachedItemResume(item_id: []const u8) ?f64 {
    store_mutex.lock();
    defer store_mutex.unlock();
    const groups = .{ state.app.jf.items[0..state.app.jf.item_count], state.app.jf.resume_items[0..state.app.jf.resume_count] };
    inline for (groups) |items| for (items) |item| {
        if (!std.mem.eql(u8, item.id[0..item.id_len], item_id)) continue;
        const position = @as(f64, @floatFromInt(item.played_ticks)) / 10_000_000.0;
        const duration = @as(f64, @floatFromInt(item.runtime_ticks)) / 10_000_000.0;
        if (@import("../player/watch_history_pure.zig").resumeEligible(position, duration)) return position;
    };
    return null;
}

/// Disconnect from Jellyfin
pub fn disconnect() void {
    store_mutex.lock();
    auth_request.cancel(&state.app.jf.is_loading);
    // Free poster textures/pixels before clearing — item_count=0 alone leaks them.
    for (state.app.jf.items[0..state.app.jf.item_count]) |*old| freeItemPoster(old);
    state.app.jf.connected = false;
    state.app.jf.token_len = 0;
    state.app.jf.user_id_len = 0;
    state.app.jf.item_count = 0;
    state.app.jf.library_count = 0;
    state.app.jf.view = .Libraries;
    // Retire the infinite-scroll context too — a stray loadMore() after
    // disconnect (already blocked by the `connected` guard) shouldn't also
    // find a stale browse/search query lying around.
    current_source = .none;
    current_query_len = 0;
    more_available = false;
    _ = paging_gen.fetchAdd(1, .acq_rel); // drop any append still in flight
    publication_gen +%= 1;
    store_mutex.unlock();
    state.markConfigDirty();
}

/// Navigate back to libraries view
pub fn goToLibraries() void {
    store_mutex.lock();
    defer store_mutex.unlock();
    state.app.jf.view = .Libraries;
    state.app.jf.parent_id_len = 0;
    state.app.jf.parent_name_len = 0;
    publication_gen +%= 1;
}

// ══════════════════════════════════════════════════════════
// Poster Thumbnails
// ══════════════════════════════════════════════════════════

pub fn fetchPoster(item: *state.JfItem) void {
    // fetchPoster is only ever called from the Jellyfin render (UI thread) for
    // cards lacking a poster, so it is the reliable UI-thread drain point for
    // textures a prior parseItemsResponse/disconnect queued on a worker thread.
    drainJfTexFrees();
    if (item.id_len == 0 or item.poster_fetching) return;
    // Global poster-fetch cap (shared with all providers) — over the cap, leave
    // poster_fetching false so the card retries next frame.
    if (!@import("../core/poster.zig").tryClaimSlot()) return;
    item.poster_fetching = true;

    workers.spawn(struct {
        fn worker(ptr: *state.JfItem) void {
            defer ptr.poster_fetching = false;
            defer @import("../core/poster.zig").releaseSlot();

            const poster = @import("../core/poster.zig");
            const server = state.app.jf.server_url[0..state.app.jf.server_url_len];
            const token = state.app.jf.token[0..state.app.jf.token_len];
            const item_id = ptr.id[0..ptr.id_len];

            const jp = @import("jellyfin_pure.zig");
            var url_buf: [512]u8 = undefined;
            const url = jp.primaryImageUrl(server, item_id, token, &url_buf) orelse return;

            // Cache key EXCLUDES the api_key — a token rotation must not
            // orphan every cached Jellyfin poster.
            var key_buf: [512]u8 = undefined;
            const cache_url = jp.primaryImageCacheKey(server, item_id, &key_buf) orelse return;

            const cached = poster.cacheLoadForUrl(cache_url);
            defer if (cached) |cb| poster.cacheFreeEncoded(cb);

            var img_buf: ?[]u8 = null;
            defer if (img_buf) |ib| alloc.free(ib);

            var pixels: [*c]u8 = null;
            var w: c_int = 0;
            var h: c_int = 0;
            var attempt: u8 = 0;
            while (attempt < 2) : (attempt += 1) {
                const used_cache = attempt == 0 and cached != null;
                const img: []const u8 = if (used_cache) cached.? else blk: {
                    if (img_buf == null) img_buf = alloc.alloc(u8, 512 * 1024) catch return;
                    @import("../core/rate_limit.zig").acquireUrl(url, 20.0);
                    break :blk @import("../core/http.zig").fetch(url, img_buf.?, .{ .timeout_secs = 8 }) orelse return;
                };

                w = 0;
                h = 0;
                if (poster.decodeCover(img)) |cover| {
                    pixels = cover.pixels;
                    w = cover.width;
                    h = cover.height;
                    if (!used_cache) poster.cacheStoreForUrl(cache_url, img, @intCast(w), @intCast(h));
                    break;
                }
                if (used_cache) poster.cacheDeleteForUrl(cache_url) else return;
            }
            if (pixels == null) return;
            defer dvui.c.stbi_image_free(pixels);
            const p_len = @import("../core/image_limits_pure.zig").coverRgbaBytes(w, h) orelse return;
            const p_slice = alloc.alloc(u8, p_len) catch return;
            @memcpy(p_slice, pixels[0..p_len]);

            ptr.poster_w = @intCast(w);
            ptr.poster_h = @intCast(h);
            ptr.poster_pixels = p_slice;
        }
    }.worker, .{item}) catch {
        item.poster_fetching = false;
        @import("../core/poster.zig").releaseSlot(); // spawn failed — release the slot
    };
}

// ══════════════════════════════════════════════════════════
// Continue Watching (Resume)
// ══════════════════════════════════════════════════════════

pub fn fetchResume() void {
    if (state.app.jf.is_loading.load(.acquire) or !state.app.jf.connected) return;

    workers.spawn(struct {
        fn worker() void {
            const server = state.app.jf.server_url[0..state.app.jf.server_url_len];
            const uid = state.app.jf.user_id[0..state.app.jf.user_id_len];

            var url_buf: [512]u8 = undefined;
            const url = std.fmt.bufPrint(&url_buf, "{s}/Users/{s}/Items/Resume?Limit=16&Fields=Overview,MediaSources&MediaTypes=Video", .{ server, uid }) catch return;

            const body = jfGet(url) orelse return;
            defer alloc.free(body);

            // Parse into a worker-private generation, then publish the complete
            // set in one locked swap so desktop/HTTP snapshots cannot observe a
            // half-filled resume rail.
            var next_items: [16]state.JfItem = std.mem.zeroes([16]state.JfItem);
            var next_count: usize = 0;
            var pos: usize = 0;

            while (pos < body.len and next_count < next_items.len) {
                const id_key = "\"Id\":\"";
                const next_id = std.mem.indexOf(u8, body[pos..], id_key) orelse break;
                const abs = pos + next_id;

                const obj_start = blk: {
                    var s = abs;
                    while (s > 0) : (s -= 1) {
                        if (body[s] == '{') break :blk s;
                    }
                    break :blk abs;
                };

                const obj_end = findObjEnd(body, obj_start);
                const obj = body[obj_start..obj_end];
                const item = &next_items[next_count];

                if (extractJsonString(obj, "\"Id\":\"")) |id| {
                    const ilen = @min(id.len, item.id.len);
                    @memcpy(item.id[0..ilen], id[0..ilen]);
                    item.id_len = ilen;
                }
                if (@import("jellyfin_pure.zig").firstMediaSourceId(obj)) |source_id| {
                    const slen = @min(source_id.len, item.media_source_id.len);
                    @memcpy(item.media_source_id[0..slen], source_id[0..slen]);
                    item.media_source_id_len = slen;
                }
                if (extractJsonString(obj, "\"Name\":\"")) |name| {
                    const nlen = @min(name.len, item.name.len);
                    @memcpy(item.name[0..nlen], name[0..nlen]);
                    item.name_len = nlen;
                }
                if (extractJsonString(obj, "\"Type\":\"")) |mt| {
                    const mlen = @min(mt.len, item.media_type.len);
                    @memcpy(item.media_type[0..mlen], mt[0..mlen]);
                    item.media_type_len = mlen;
                }
                if (extractJsonInt(obj, "\"RunTimeTicks\":")) |t| {
                    item.runtime_ticks = t;
                }
                // UserData.PlaybackPositionTicks for progress
                if (std.mem.indexOf(u8, obj, "\"UserData\":")) |ud_start| {
                    const ud = obj[ud_start..];
                    if (extractJsonInt(ud, "\"PlaybackPositionTicks\":")) |pt| {
                        item.played_ticks = pt;
                    }
                    item.is_favorite = extractJsonBool(ud, "\"IsFavorite\":") orelse false;
                    item.is_played = extractJsonBool(ud, "\"Played\":") orelse false;
                }

                next_count += 1;
                pos = obj_end;
            }
            if (workers.isQuitting()) return;
            store_mutex.lock();
            state.app.jf.resume_items = next_items;
            state.app.jf.resume_count = next_count;
            state.app.jf.resume_loaded.store(true, .release);
            publication_gen +%= 1;
            store_mutex.unlock();
        }
    }.worker, .{}) catch {};
}

/// Push current browse state onto nav stack before navigating deeper
pub fn pushNav() void {
    store_mutex.lock();
    defer store_mutex.unlock();
    if (state.app.jf.nav_depth >= 8) return;
    var entry = &state.app.jf.nav_stack[state.app.jf.nav_depth];
    const plen = state.app.jf.parent_id_len;
    @memcpy(entry.parent_id[0..plen], state.app.jf.parent_id[0..plen]);
    entry.parent_id_len = plen;
    const nlen = state.app.jf.parent_name_len;
    @memcpy(entry.name[0..nlen], state.app.jf.parent_name[0..nlen]);
    entry.name_len = nlen;
    state.app.jf.nav_depth += 1;
    publication_gen +%= 1;
}

/// Pop nav stack and navigate back
pub fn popNav() void {
    store_mutex.lock();
    if (state.app.jf.nav_depth == 0) {
        store_mutex.unlock();
        goToLibraries();
        return;
    }
    state.app.jf.nav_depth -= 1;
    const entry = &state.app.jf.nav_stack[state.app.jf.nav_depth];
    const plen = entry.parent_id_len;
    @memcpy(state.app.jf.parent_id[0..plen], entry.parent_id[0..plen]);
    state.app.jf.parent_id_len = plen;
    const nlen = entry.name_len;
    @memcpy(state.app.jf.parent_name[0..nlen], entry.name[0..nlen]);
    state.app.jf.parent_name_len = nlen;
    var parent: [64]u8 = undefined;
    @memcpy(parent[0..plen], state.app.jf.parent_id[0..plen]);
    publication_gen +%= 1;
    store_mutex.unlock();
    fetchItems(parent[0..plen]);
}

// ══════════════════════════════════════════════════════════
// HTTP + JSON Helpers
// ══════════════════════════════════════════════════════════

fn jfGet(url: []const u8) ?[]u8 {
    const token = state.app.jf.token[0..state.app.jf.token_len];

    var auth_buf: [600]u8 = undefined;
    const device_id = if (state.app.install_id[0] != 0) state.app.install_id[0..] else "opal";
    const auth = std.fmt.bufPrint(&auth_buf, "Authorization: MediaBrowser Client=\"Opal\", Device=\"Desktop\", DeviceId=\"{s}\", Version=\"{s}\", Token=\"{s}\"", .{ device_id, @import("../core/app_meta.zig").version, token }) catch return null;

    const resp_buf = alloc.alloc(u8, 256 * 1024) catch return null;
    defer alloc.free(resp_buf);
    var response_status: ?std.http.Status = null;
    @import("../core/rate_limit.zig").acquireUrl(url, 20.0);
    const resp = @import("../core/http.zig").fetch(url, resp_buf, .{
        .timeout_secs = 15,
        .accept = "application/json",
        .auth_header = auth,
        .status_out = &response_status,
    }) orelse {
        if (response_status) |status| {
            if (@import("jellyfin_pure.zig").authRejected(@backingInt(status))) expireAuthSession();
        }
        return null;
    };

    const resp_len = resp.len;

    const result = alloc.alloc(u8, resp_len) catch return null;
    @memcpy(result, resp_buf[0..resp_len]);
    return result;
}

fn expireAuthSession() void {
    store_mutex.lock();
    if (!state.app.jf.connected) {
        store_mutex.unlock();
        return;
    }
    state.app.jf.connected = false;
    @memset(&state.app.jf.token, 0);
    state.app.jf.token_len = 0;
    @memset(&state.app.jf.user_id, 0);
    state.app.jf.user_id_len = 0;
    const message = "Session expired — sign in again";
    @memcpy(state.app.jf.login_error[0..message.len], message);
    state.app.jf.login_error_len = message.len;
    state.app.jf.view = .Libraries;
    for (state.app.jf.items[0..state.app.jf.item_count]) |*old| freeItemPoster(old);
    for (state.app.jf.resume_items[0..state.app.jf.resume_count]) |*old| freeItemPoster(old);
    state.app.jf.library_count = 0;
    state.app.jf.item_count = 0;
    state.app.jf.resume_count = 0;
    state.app.jf.nav_depth = 0;
    state.app.jf.resume_loaded.store(false, .release);
    publication_gen +%= 1;
    store_mutex.unlock();
    current_source = .none;
    current_query_len = 0;
    more_available = false;
    _ = paging_gen.fetchAdd(1, .acq_rel);
    state.markConfigDirty();
    state.wakeUi();
}

fn extractJsonString(json: []const u8, key: []const u8) ?[]const u8 {
    const idx = std.mem.indexOf(u8, json, key) orelse return null;
    const val_start = idx + key.len;
    if (val_start >= json.len) return null;

    // Find closing quote (handle escaped quotes)
    var end = val_start;
    while (end < json.len) : (end += 1) {
        if (json[end] == '"' and (end == val_start or json[end - 1] != '\\')) break;
    }
    if (end <= val_start) return null;
    return json[val_start..end];
}

fn extractJsonStringAt(json: []const u8, start: usize, key: []const u8) ?[]const u8 {
    if (start >= json.len) return null;
    return extractJsonString(json[start..], key);
}

fn extractJsonInt(json: []const u8, key: []const u8) ?i64 {
    const idx = std.mem.indexOf(u8, json, key) orelse return null;
    const val_start = idx + key.len;
    if (val_start >= json.len) return null;

    var end = val_start;
    while (end < json.len and (json[end] >= '0' and json[end] <= '9')) : (end += 1) {}

    if (end == val_start) return null;
    return std.fmt.parseInt(i64, json[val_start..end], 10) catch null;
}

fn extractJsonBool(json: []const u8, key: []const u8) ?bool {
    const idx = std.mem.indexOf(u8, json, key) orelse return null;
    const value = std.mem.trimStart(u8, json[idx + key.len ..], " \t\r\n");
    if (std.mem.startsWith(u8, value, "true")) return true;
    if (std.mem.startsWith(u8, value, "false")) return false;
    return null;
}

pub const UserDataAction = enum { favorite, played };

const UserDataMutation = struct {
    item_id: [64]u8 = std.mem.zeroes([64]u8),
    item_id_len: usize = 0,
    action: UserDataAction,
    enabled: bool,
    previous: bool,
    generation: u32,
};

/// Update Jellyfin-owned user state without blocking the UI or remote server
/// thread. The snapshot changes optimistically; a rejected request rolls back
/// only if no newer action has superseded it.
pub fn setUserData(item_id: []const u8, action: UserDataAction, enabled: bool) bool {
    if (!@import("jellyfin_pure.zig").validItemId(item_id)) return false;
    var request: UserDataMutation = .{ .action = action, .enabled = enabled, .previous = false, .generation = 0 };
    request.item_id_len = @min(item_id.len, request.item_id.len);
    @memcpy(request.item_id[0..request.item_id_len], item_id[0..request.item_id_len]);

    store_mutex.lock();
    var found = false;
    for (state.app.jf.items[0..state.app.jf.item_count]) |*item| {
        if (!std.mem.eql(u8, item.id[0..item.id_len], item_id)) continue;
        request.previous = if (action == .favorite) item.is_favorite else item.is_played;
        item.user_data_gen +%= 1;
        request.generation = item.user_data_gen;
        if (action == .favorite) item.is_favorite = enabled else item.is_played = enabled;
        found = true;
        break;
    }
    if (found) publication_gen +%= 1;
    store_mutex.unlock();
    if (!found) return false;

    workers.spawn(runUserDataMutation, .{request}) catch {
        rollbackUserDataMutation(request);
        return false;
    };
    state.wakeUi();
    return true;
}

fn rollbackUserDataMutation(request: UserDataMutation) void {
    store_mutex.lock();
    defer store_mutex.unlock();
    for (state.app.jf.items[0..state.app.jf.item_count]) |*item| {
        if (item.user_data_gen != request.generation or
            !std.mem.eql(u8, item.id[0..item.id_len], request.item_id[0..request.item_id_len])) continue;
        if (request.action == .favorite) item.is_favorite = request.previous else item.is_played = request.previous;
        publication_gen +%= 1;
        state.wakeUi();
        return;
    }
}

fn runUserDataMutation(request: UserDataMutation) void {
    var connection = connectionSnapshot();
    defer @memset(&connection.token, 0);
    if (!connection.connected or connection.user_id_len == 0) {
        rollbackUserDataMutation(request);
        return;
    }
    const collection = if (request.action == .favorite) "FavoriteItems" else "PlayedItems";
    var url_buf: [768]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "{s}/Users/{s}/{s}/{s}", .{
        connection.server[0..connection.server_len], connection.user_id[0..connection.user_id_len],
        collection,                                  request.item_id[0..request.item_id_len],
    }) catch {
        rollbackUserDataMutation(request);
        return;
    };
    var auth_buf: [600]u8 = undefined;
    const device_id = if (state.app.install_id[0] != 0) state.app.install_id[0..] else "opal";
    const auth = std.fmt.bufPrint(&auth_buf, "Authorization: MediaBrowser Client=\"Opal\", Device=\"Desktop\", DeviceId=\"{s}\", Version=\"{s}\", Token=\"{s}\"", .{
        device_id, @import("../core/app_meta.zig").version, connection.token[0..connection.token_len],
    }) catch {
        rollbackUserDataMutation(request);
        return;
    };
    var response_buf: [4096]u8 = undefined;
    var status: ?std.http.Status = null;
    @import("../core/rate_limit.zig").acquireUrl(url, 20.0);
    _ = @import("../core/http.zig").fetch(url, &response_buf, .{
        .method = if (request.enabled) .POST else .DELETE,
        .auth_header = auth,
        .timeout_secs = 10,
        .status_out = &status,
    }) orelse {
        if (status) |code| if (@import("jellyfin_pure.zig").authRejected(@backingInt(code))) expireAuthSession();
        rollbackUserDataMutation(request);
        return;
    };
}

fn findObjEnd(json: []const u8, start: usize) usize {
    var depth: i32 = 0;
    var i = start;
    var in_string = false;
    while (i < json.len) : (i += 1) {
        if (json[i] == '"' and (i == 0 or json[i - 1] != '\\')) {
            in_string = !in_string;
        } else if (!in_string) {
            if (json[i] == '{') depth += 1;
            if (json[i] == '}') {
                depth -= 1;
                if (depth == 0) return i + 1;
            }
        }
    }
    return json.len;
}

fn urlEncode(input: []const u8, buf: *[256]u8) []const u8 {
    return @import("url_encode_pure.zig").encode(input, buf, .form).bytes;
}

// ══════════════════════════════════════════════════════════
// Infinite scroll (StartIndex/Limit paging)
// ══════════════════════════════════════════════════════════
//
// Jellyfin's /Users/{uid}/Items paginates via StartIndex+Limit. `items[]` is
// a fixed [320]JfItem (see state.zig) specifically so an append never
// reallocates — lazy-poster pointers/textures handed to already-rendered
// cards stay valid across a loadMore() append.
//
// `current_source` + `current_query` remember whether the grid on screen is
// a library Browse (ParentId) or a Search (SearchTerm), and the exact
// id/term, so loadMore() can re-issue the SAME query at the next StartIndex.
// The query is snapshotted here rather than read live off
// state.app.jf.search_buf, because that buffer is the live textEntry the
// user can keep typing into after a search lands.
//
// `paging_gen` is bumped every time fetchItems()/searchItems() starts a NEW
// context; loadMore()'s worker checks it before writing so a stale in-flight
// append for a library/search the user has since navigated away from is
// dropped instead of corrupting the current grid.
//
// `more_available` clears once a window returns fewer than its request Limit
// or items[] fills. `loading_more` serializes append fetches so a single
// near-bottom scroll can't spawn a burst (mirrors services/drama.zig).
const JfPageSource = enum { none, browse, search };
var current_source: JfPageSource = .none;
var current_query: [256]u8 = undefined;
var current_query_len: usize = 0;
pub var more_available: bool = true;
pub var loading_more: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var paging_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

/// Per-window item cap for a library Browse fetch (unchanged from the
/// original single-page Limit).
const JF_PAGE_LIMIT: usize = 64;
/// Per-window item cap for a Search fetch (unchanged from the original
/// single-page Limit).
const JF_SEARCH_LIMIT: usize = 50;

/// Infinite-scroll appender: fetch the NEXT StartIndex window for whichever
/// context (library ParentId or search SearchTerm) is currently on screen,
/// and append it onto items[] starting at item_count. Guarded by
/// loading_more + the main is_loading so a near-bottom scroll can't spawn a
/// burst; runs under the current paging_gen so switching library or issuing
/// a new search drops a stale in-flight append. No-op once more_available
/// clears (short window or items[] full). Mirrors services/drama.zig's
/// loadMore.
pub fn loadMore() void {
    if (!more_available) return;
    if (!state.app.jf.connected) return;
    if (state.app.jf.is_loading.load(.acquire)) return;
    if (loading_more.load(.acquire)) return;
    if (state.app.jf.item_count == 0) return;
    if (state.app.jf.item_count >= state.app.jf.items.len) {
        more_available = false;
        return;
    }
    if (current_source == .none) return;
    if (loading_more.swap(true, .acq_rel)) return; // lost the race — another append in flight

    const my_gen = paging_gen.load(.acquire); // stay within the current browse/search context
    const src = current_source;

    // struct{var} pattern (CLAUDE.md): copy the query + context into statics
    // BEFORE spawning — current_query could otherwise be rewritten by a
    // concurrent fetchItems()/searchItems() call starting a new context.
    const S = struct {
        var query_buf: [256]u8 = undefined;
        var query_len: usize = 0;
        var gen: u32 = 0;
        var source: JfPageSource = .none;

        fn worker() void {
            defer loading_more.store(false, .release);
            const q = @This().query_buf[0..@This().query_len];
            switch (@This().source) {
                .browse => fetchItemsSync(q, false, @This().gen, true),
                .search => searchItemsSync(q, @This().gen, true),
                .none => {},
            }
        }
    };
    S.query_len = @min(current_query_len, S.query_buf.len);
    @memcpy(S.query_buf[0..S.query_len], current_query[0..S.query_len]);
    S.gen = my_gen;
    S.source = src;

    workers.spawn(S.worker, .{}) catch {
        loading_more.store(false, .release);
    };
}

fn setLoginErrorExpected(generation: u32, msg: []const u8) void {
    store_mutex.lock();
    defer store_mutex.unlock();
    if (!auth_request.isCurrent(generation)) return;
    const len = @min(msg.len, state.app.jf.login_error.len);
    @memcpy(state.app.jf.login_error[0..len], msg[0..len]);
    state.app.jf.login_error_len = len;
    publication_gen +%= 1;
}

fn setLoginError(msg: []const u8) void {
    store_mutex.lock();
    defer store_mutex.unlock();
    const len = @min(msg.len, state.app.jf.login_error.len);
    @memcpy(state.app.jf.login_error[0..len], msg[0..len]);
    state.app.jf.login_error_len = len;
    publication_gen +%= 1;
}
