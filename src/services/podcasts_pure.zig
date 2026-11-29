//! Pure parsing for the Podcasts tab — no app-state / dvui imports, so the
//! logic ships tested (registered as `test_podcasts_pure` in build.zig).
//!
//! Two data sources:
//!   1. iTunes Search API JSON  → podcast shows {collectionName, feedUrl, artwork}
//!      (the /lookup endpoint returns the SAME result objects, so the Popular
//!      chart reuses parseItunes verbatim — see parseTopChartIds below)
//!   2. a show's RSS feed (XML) → episodes {title, audio enclosure url, date, duration}
//!
//! Both parsers write into caller-provided fixed-buffer slices and return the
//! number of entries filled — bounds-safe on a worker thread (a malformed feed
//! must never trip a slice panic → worker panics abort the whole app).

const std = @import("std");

/// The original Sixgun media host is gone. The public collection at
/// archive.org/details/linuxoutlaws retains the original numbered MP3 filenames.
pub fn archivedRecording(enclosure: []const u8, buf: []u8) ?[]const u8 {
    const host_path = if (std.mem.cutPrefix(u8, enclosure, "http://")) |rest| rest else std.mem.cutPrefix(u8, enclosure, "https://") orelse return null;
    const filename = std.mem.cutPrefix(u8, host_path, "content.sixgun.org/") orelse return null;
    const suffix = std.mem.cutPrefix(u8, filename, "linuxoutlaws") orelse return null;
    if (suffix.len != 7 or !std.mem.eql(u8, suffix[3..], ".mp3")) return null;
    for (suffix[0..3]) |ch| if (!std.ascii.isDigit(ch)) return null;
    const number = std.fmt.parseInt(u16, suffix[0..3], 10) catch return null;
    switch (number) {
        0, 49, 310...319, 352, 361, 368 => return null,
        else => if (number > 370) return null,
    }
    return std.fmt.bufPrint(buf, "https://archive.org/download/linuxoutlaws/{s}", .{filename}) catch null;
}

test "retired Linux Outlaws enclosures use the archived recording for the exact episode" {
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("https://archive.org/download/linuxoutlaws/linuxoutlaws370.mp3", archivedRecording("http://content.sixgun.org/linuxoutlaws370.mp3", &buf).?);
    for ([_][]const u8{
        "https://content.sixgun.org/linuxoutlaws368.mp3", // missing from the archive
        "https://content.sixgun.org/linuxoutlaws370a.mp3", // a different recording
        "http://content.sixgun.org/linuxoutlaws370.mp3?token=secret",
        "https://example.org/linuxoutlaws370.mp3",
    }) |url| try std.testing.expect(archivedRecording(url, &buf) == null);
}

// ── Fixed-buffer records (shared with state.zig; no dvui/atomics so std.mem.zeroes works). ──

pub const Podcast = struct {
    name: [160]u8 = std.mem.zeroes([160]u8),
    name_len: usize = 0,
    feed_url: [300]u8 = std.mem.zeroes([300]u8),
    feed_url_len: usize = 0,
    artwork: [300]u8 = std.mem.zeroes([300]u8),
    artwork_len: usize = 0,
    // Publisher ("artistName") — the card subtitle. Optional: a show with no
    // artist still renders, just without a subtitle line.
    artist: [96]u8 = std.mem.zeroes([96]u8),
    artist_len: usize = 0,
};

pub const max_enclosure_url = 8192;

pub const Episode = struct {
    fingerprint: [32]u8 = @splat(0),
    title: [200]u8 = std.mem.zeroes([200]u8),
    title_len: usize = 0,
    audio_url: [max_enclosure_url]u8 = @splat(0),
    audio_url_len: usize = 0,
    date: [40]u8 = std.mem.zeroes([40]u8),
    date_len: usize = 0,
    duration: [16]u8 = std.mem.zeroes([16]u8),
    duration_len: usize = 0,
    summary: [512]u8 = std.mem.zeroes([512]u8),
    summary_len: usize = 0,
};

/// Project decoded Apple rows without relying on key order or JSON spacing.
/// Invalid envelopes are distinct from a valid search with no matches.
pub fn parseItunesValue(root: std.json.Value, out: []Podcast) ?usize {
    if (root != .object) return null;
    const rows = root.object.get("results") orelse return null;
    if (rows != .array) return null;
    var count: usize = 0;
    for (rows.array.items) |entry| {
        if (count == out.len) break;
        if (entry != .object) continue;
        const feed = valueText(entry, "feedUrl");
        if (feed.len == 0 or feed.len > 300 or (!std.mem.startsWith(u8, feed, "https://") and !std.mem.startsWith(u8, feed, "http://"))) continue;
        var title = valueText(entry, "collectionName");
        if (title.len == 0) title = valueText(entry, "trackName");
        if (title.len == 0) continue;
        var row: Podcast = .{};
        copyValueText(title, &row.name, &row.name_len);
        copyValueText(feed, &row.feed_url, &row.feed_url_len);
        var art = valueText(entry, "artworkUrl600");
        if (art.len == 0) art = valueText(entry, "artworkUrl100");
        if (art.len <= row.artwork.len) copyValueText(art, &row.artwork, &row.artwork_len);
        copyValueText(valueText(entry, "artistName"), &row.artist, &row.artist_len);
        out[count] = row;
        count += 1;
    }
    return count;
}

fn valueText(value: std.json.Value, key: []const u8) []const u8 {
    const field = value.object.get(key) orelse return "";
    return if (field == .string) field.string else "";
}

fn copyValueText(src: []const u8, out: []u8, len: *usize) void {
    len.* = @min(src.len, out.len);
    while (len.* > 0 and !std.unicode.utf8ValidateSlice(src[0..len.*])) len.* -= 1;
    @memcpy(out[0..len.*], src[0..len.*]);
}

// ══════════════════════════════════════════════════════════
// Shared helpers
// ══════════════════════════════════════════════════════════

/// Decode the common JSON string escapes (\" \\ \/ \n \r \t \uXXXX) from `src`
/// into `dst`, returning bytes written (bounded by dst.len). iTunes escapes URL
/// slashes as "\/", which would otherwise leave a broken feed URL. Anything not
/// a recognized escape is copied verbatim (backslash kept) so we never corrupt.
pub fn jsonUnescape(src: []const u8, dst: []u8) usize {
    var out: usize = 0;
    var i: usize = 0;
    while (i < src.len and out < dst.len) {
        const ch = src[i];
        if (ch != '\\' or i + 1 >= src.len) {
            dst[out] = ch;
            out += 1;
            i += 1;
            continue;
        }
        switch (src[i + 1]) {
            '"' => {
                dst[out] = '"';
                out += 1;
                i += 2;
            },
            '\\' => {
                dst[out] = '\\';
                out += 1;
                i += 2;
            },
            '/' => {
                dst[out] = '/';
                out += 1;
                i += 2;
            },
            'n' => {
                dst[out] = '\n';
                out += 1;
                i += 2;
            },
            'r' => {
                dst[out] = '\r';
                out += 1;
                i += 2;
            },
            't' => {
                dst[out] = '\t';
                out += 1;
                i += 2;
            },
            'u' => {
                if (i + 6 <= src.len) {
                    if (std.fmt.parseInt(u21, src[i + 2 .. i + 6], 16)) |cp| {
                        var u8b: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &u8b) catch 0;
                        if (n > 0 and out + n <= dst.len) {
                            @memcpy(dst[out .. out + n], u8b[0..n]);
                            out += n;
                        }
                        i += 6;
                    } else |_| {
                        dst[out] = '\\';
                        out += 1;
                        i += 1;
                    }
                } else {
                    dst[out] = '\\';
                    out += 1;
                    i += 1;
                }
            },
            else => {
                dst[out] = '\\';
                out += 1;
                i += 1;
            },
        }
    }
    return out;
}

/// Find `"key":"` in `scope`, then read the JSON string value up to the next
/// unescaped `"`, decoding escapes into `dst`. Returns bytes written, or 0 if
/// the key is absent. Bounds-safe against a truncated/malformed value.
fn jsonStrField(scope: []const u8, key: []const u8, dst: []u8) usize {
    const at = std.mem.indexOf(u8, scope, key) orelse return 0;
    const start = at + key.len;
    var end = start;
    var esc = false;
    while (end < scope.len) : (end += 1) {
        if (esc) {
            esc = false;
        } else if (scope[end] == '\\') {
            esc = true;
        } else if (scope[end] == '"') {
            break;
        }
    }
    if (end > scope.len) return 0;
    return jsonUnescape(scope[start..@min(end, scope.len)], dst);
}

/// Extract the text between `open`/`close`, stripping a `<![CDATA[ … ]]>` wrapper
/// and surrounding whitespace. Returns null if the tags are absent.
fn xmlTag(block: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
    const s = (std.mem.indexOf(u8, block, open) orelse return null) + open.len;
    const e = std.mem.indexOfPos(u8, block, s, close) orelse return null;
    var inner = block[s..e];
    if (std.mem.indexOf(u8, inner, "<![CDATA[")) |ci| {
        const cs = ci + "<![CDATA[".len;
        const ce = std.mem.indexOfPos(u8, inner, cs, "]]>") orelse inner.len;
        inner = inner[cs..ce];
    }
    return std.mem.trim(u8, inner, " \t\r\n");
}

/// Pull an attribute value: finds `attr` (e.g. `url="`) inside `block` and reads
/// to the next `"`. Used for `<enclosure url="…">`.
fn xmlAttr(block: []const u8, attr: []const u8) ?[]const u8 {
    const key = std.mem.trimEnd(u8, attr, "=\"");
    var offset: usize = 0;
    while (std.mem.indexOfPos(u8, block, offset, key)) |at| {
        offset = at + key.len;
        if (at > 0 and !std.ascii.isWhitespace(block[at - 1])) continue;
        var rest = std.mem.trimStart(u8, block[offset..], " \t\r\n");
        if (rest.len == 0 or rest[0] != '=') continue;
        rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
        if (rest.len < 2 or (rest[0] != '\'' and rest[0] != '"')) continue;
        const end = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse return null;
        return rest[1..end];
    }
    return null;
}

fn xmlText(dst: []u8, src: []const u8) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < src.len and n < dst.len) {
        if (src[i] == '&') {
            if (std.mem.indexOfScalar(u8, src[i..][0..@min(src.len - i, 16)], ';')) |relative_end| {
                const end = i + relative_end;
                const entity = src[i + 1 .. end];
                const code: ?u21 = if (std.mem.eql(u8, entity, "amp")) '&' else if (std.mem.eql(u8, entity, "quot")) '"' else if (std.mem.eql(u8, entity, "apos")) '\'' else if (std.mem.eql(u8, entity, "lt")) '<' else if (std.mem.eql(u8, entity, "gt")) '>' else if (std.mem.startsWith(u8, entity, "#x")) std.fmt.parseInt(u21, entity[2..], 16) catch null else if (std.mem.startsWith(u8, entity, "#")) std.fmt.parseInt(u21, entity[1..], 10) catch null else null;
                if (code) |cp| {
                    var bytes: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &bytes) catch 0;
                    if (len > 0 and n + len <= dst.len) {
                        @memcpy(dst[n..][0..len], bytes[0..len]);
                        n += len;
                        i = end + 1;
                        continue;
                    }
                }
            }
        }
        dst[n] = src[i];
        n += 1;
        i += 1;
    }
    return n;
}

fn copyInto(dst: []u8, src: []const u8) usize {
    const n = @min(src.len, dst.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

// ══════════════════════════════════════════════════════════
// iTunes Search API → podcast shows
// https://itunes.apple.com/search?media=podcast&term=…
// {"resultCount":N,"results":[{ "collectionName":…, "feedUrl":…, "artworkUrl600":… }]}
// ══════════════════════════════════════════════════════════

/// Parse iTunes podcast search JSON into `out`. Each result object is delimited
/// by its `"collectionId":` marker (present once per podcast). Only rows that
/// carry a usable feedUrl are kept (a show with no RSS feed can't be played).
/// Returns the number of podcasts written (≤ out.len).
pub fn parseItunes(json: []const u8, out: []Podcast) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (pos < json.len and count < out.len) {
        const marker = "\"collectionId\":";
        const idx = std.mem.indexOfPos(u8, json, pos, marker) orelse break;
        const obj_start = idx + marker.len;

        var obj_end = json.len;
        if (std.mem.indexOfPos(u8, json, obj_start, marker)) |nidx| obj_end = nidx;
        const obj = json[obj_start..obj_end];
        pos = obj_end;

        var p = &out[count];
        p.* = .{};

        p.feed_url_len = jsonStrField(obj, "\"feedUrl\":\"", &p.feed_url);
        if (p.feed_url_len == 0) continue; // no RSS → unplayable, skip

        p.name_len = jsonStrField(obj, "\"collectionName\":\"", &p.name);
        if (p.name_len == 0) p.name_len = jsonStrField(obj, "\"trackName\":\"", &p.name);
        if (p.name_len == 0) continue;

        p.artwork_len = jsonStrField(obj, "\"artworkUrl600\":\"", &p.artwork);
        if (p.artwork_len == 0) p.artwork_len = jsonStrField(obj, "\"artworkUrl100\":\"", &p.artwork);

        p.artist_len = jsonStrField(obj, "\"artistName\":\"", &p.artist);

        count += 1;
    }
    return count;
}

// ══════════════════════════════════════════════════════════
// Popular chart → iTunes lookup (both keyless, both Apple)
//
// The Apple "Top Shows" chart (rss.marketingtools.apple.com) lists the current
// top podcasts but carries NO feedUrl, so its rows are unplayable on their own.
// The iTunes /lookup endpoint takes a comma-separated id list and answers with
// the exact same result objects as /search — so the chart supplies the ids and
// parseItunes (already tested above) does the parsing. No new API key, no new
// parser, no new HTTP path: the two-step is chart-ids → lookup → parseItunes.
// ══════════════════════════════════════════════════════════

/// Build the Apple "Top Shows" chart URL. `limit` is clamped to 1..100 so a bad
/// caller can't produce a rejected URL. Returns "" only if `dst` is too small.
pub fn buildTopChartUrl(limit: usize, dst: []u8) []const u8 {
    const n = std.math.clamp(limit, 1, 100);
    return std.fmt.bufPrint(
        dst,
        "https://rss.marketingtools.apple.com/api/v2/us/podcasts/top/{d}/podcasts.json",
        .{n},
    ) catch "";
}

/// Extract the numeric show ids from the Apple top-shows chart JSON, joined into
/// the comma-separated list the iTunes /lookup endpoint expects.
///
/// Scoped to the `"results":[…]` array so the feed's own `"id":"https://rss…"`
/// header field can't leak in, and a value is only accepted when it is entirely
/// digits followed by a closing quote (`"genreId":"1489"` doesn't even match the
/// `"id":"` key, but the digit check makes the extraction total anyway). Stops
/// cleanly when `dst` fills. Returns a slice of `dst` (empty on no/garbage input
/// — never panics on a truncated body from a worker thread).
pub fn parseTopChartIds(json: []const u8, dst: []u8) []const u8 {
    const results_at = std.mem.indexOf(u8, json, "\"results\":") orelse return dst[0..0];
    const key = "\"id\":\"";
    var pos = results_at;
    var out: usize = 0;
    while (std.mem.indexOfPos(u8, json, pos, key)) |at| {
        const s = at + key.len;
        var e = s;
        while (e < json.len and json[e] >= '0' and json[e] <= '9') : (e += 1) {}
        pos = @max(s, e); // e >= s always → the scan always advances past `at`
        if (e == s or e >= json.len or json[e] != '"') continue; // not a numeric id
        const id = json[s..e];
        const need = id.len + @as(usize, if (out == 0) 0 else 1);
        if (out + need > dst.len) break; // buffer full — keep what we have
        if (out != 0) {
            dst[out] = ',';
            out += 1;
        }
        @memcpy(dst[out .. out + id.len], id);
        out += id.len;
    }
    return dst[0..out];
}

/// Build the iTunes /lookup URL for a comma-separated id list. The ids are
/// digits+commas by construction (parseTopChartIds), so nothing here needs
/// percent-encoding. Returns "" for an empty list or an undersized `dst`.
pub fn buildLookupUrl(ids_csv: []const u8, dst: []u8) []const u8 {
    if (ids_csv.len == 0) return "";
    return std.fmt.bufPrint(
        dst,
        "https://itunes.apple.com/lookup?id={s}&entity=podcast",
        .{ids_csv},
    ) catch "";
}

// ══════════════════════════════════════════════════════════
// Podcast RSS feed → episodes
// <item><title>…</title><enclosure url="…" type="audio/…"/><pubDate>…</pubDate>
//   <itunes:duration>…</itunes:duration></item>
// ══════════════════════════════════════════════════════════

/// Parse a podcast RSS feed into `out`. Walks each `<item>…</item>` block and
/// keeps rows that have both a title and an audio enclosure URL. Returns the
/// number of episodes written (≤ out.len).
pub fn parseRssEpisodes(xml: []const u8, out: []Episode) usize {
    return parseRssEpisodePage(xml, out, 0).count;
}

pub const EpisodePage = struct { count: usize, total: usize };

/// A bounded window over all playable enclosures in the feed. The cursor counts
/// usable episodes, so missing enclosures do not create gaps or repeated pages.
pub fn parseRssEpisodePage(xml: []const u8, out: []Episode, offset: usize) EpisodePage {
    return scanEpisodes(xml, out, offset, null);
}

/// Signed enclosure URLs can rotate on each request. Resolve one unique
/// episode in the whole feed, including episodes beyond the first UI page.
pub fn findEpisode(xml: []const u8, fingerprint: [32]u8) ?Episode {
    var found: [1]Episode = undefined;
    return if (scanEpisodes(xml, &found, 0, fingerprint).total == 1) found[0] else null;
}

fn scanEpisodes(xml: []const u8, out: []Episode, offset: usize, wanted: ?[32]u8) EpisodePage {
    if (std.mem.indexOf(u8, xml, "<feed") != null and std.mem.indexOf(u8, xml, "<yt:videoId>") != null) return if (wanted == null) parseYouTubeEpisodePage(xml, out, offset) else .{ .count = 0, .total = 0 };
    var count: usize = 0;
    var total: usize = 0;
    var pos: usize = 0;
    while (pos < xml.len) {
        const item_start = std.mem.indexOfPos(u8, xml, pos, "<item") orelse break;
        const item_end = std.mem.indexOfPos(u8, xml, item_start, "</item>") orelse break;
        const block = xml[item_start..item_end];
        pos = item_end + "</item>".len;

        var episode: Episode = .{};
        const e = &episode;

        // Prefer declared audio; keep video-only podcasts playable in Opal.
        // Missing MIME remains a lower-priority compatibility fallback.
        var enclosure_pos: usize = 0;
        var selected_priority: u8 = 0;
        while (std.mem.indexOfPos(u8, block, enclosure_pos, "<enclosure")) |enc_at| {
            const enc_end = std.mem.indexOfScalarPos(u8, block, enc_at, '>') orelse break;
            enclosure_pos = enc_end + 1;
            const enc = block[enc_at..enclosure_pos];
            const mime = std.mem.trim(u8, xmlAttr(enc, "type=\"") orelse "", " \t\r\n");
            const priority: u8 = if (std.ascii.startsWithIgnoreCase(mime, "audio/") or std.ascii.eqlIgnoreCase(mime, "application/ogg")) 3 else if (std.ascii.startsWithIgnoreCase(mime, "video/")) 2 else if (mime.len == 0) 1 else 0;
            if (priority <= selected_priority) continue;
            const u = xmlAttr(enc, "url=\"") orelse continue;
            var candidate: [max_enclosure_url + 1]u8 = undefined;
            const candidate_len = xmlText(&candidate, u);
            if (candidate_len > max_enclosure_url or !isFeedUrl(candidate[0..candidate_len])) continue;
            @memcpy(e.audio_url[0..candidate_len], candidate[0..candidate_len]);
            e.audio_url_len = candidate_len;
            selected_priority = priority;
            if (priority == 3) break;
        }
        if (!isFeedUrl(e.audio_url[0..e.audio_url_len])) continue;

        if (xmlTag(block, "<title>", "</title>")) |t| e.title_len = xmlText(&e.title, t);
        if (e.title_len == 0) continue;

        if (xmlTag(block, "<pubDate>", "</pubDate>")) |d| e.date_len = xmlText(&e.date, d);
        if (xmlTag(block, "<itunes:duration>", "</itunes:duration>")) |d|
            e.duration_len = xmlText(&e.duration, d);
        if (xmlTag(block, "<description>", "</description>") orelse xmlTag(block, "<itunes:summary>", "</itunes:summary>")) |description|
            e.summary_len = plainXmlText(&e.summary, description);
        // Prefer the publisher's GUID (with or without isPermaLink).
        // Hash the entire raw fields so truncation of display text cannot
        // merge separate episodes. Never retain a GUID that embeds a URL.
        const guid = xmlTag(block, "<guid>", "</guid>") orelse blk: {
            const start = std.mem.indexOf(u8, block, "<guid ") orelse break :blk "";
            const end = std.mem.indexOfScalarPos(u8, block, start, '>') orelse break :blk "";
            break :blk xmlTag(block[end..], ">", "</guid>") orelse "";
        };
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        if (guid.len > 0) {
            hash.update("guid:");
            hash.update(guid);
        } else {
            hash.update("title:");
            hash.update(xmlTag(block, "<title>", "</title>") orelse "");
            hash.update("\x00");
            hash.update(xmlTag(block, "<pubDate>", "</pubDate>") orelse "");
        }
        const digest = hash.finalResult();
        e.fingerprint = std.fmt.bytesToHex(digest[0..16].*, .lower);
        if (wanted) |key| if (!std.mem.eql(u8, &key, &e.fingerprint)) continue;
        if (total >= offset and count < out.len) {
            out[count] = episode;
            count += 1;
        }
        total += 1;
    }
    return .{ .count = count, .total = total };
}

fn plainXmlText(out: []u8, html: []const u8) usize {
    var stripped: [1024]u8 = undefined;
    var count: usize = 0;
    var inside = false;
    for (html) |ch| {
        if (ch == '<') {
            inside = true;
            continue;
        }
        if (ch == '>') {
            inside = false;
            if (count > 0 and count < stripped.len and stripped[count - 1] != ' ') {
                stripped[count] = ' ';
                count += 1;
            }
            continue;
        }
        if (inside) continue;
        if (count == stripped.len) break;
        stripped[count] = ch;
        count += 1;
    }
    return xmlText(out, std.mem.trim(u8, stripped[0..count], " \t\r\n"));
}

// ══════════════════════════════════════════════════════════
// Tests
// ══════════════════════════════════════════════════════════

test "jsonUnescape decodes slashes/quotes/unicode" {
    var buf: [64]u8 = undefined;
    const n = jsonUnescape("https:\\/\\/a.com\\/x", &buf);
    try std.testing.expectEqualStrings("https://a.com/x", buf[0..n]);
    const m = jsonUnescape("a\\u0026b", &buf);
    try std.testing.expectEqualStrings("a&b", buf[0..m]);
}

test "parseItunes extracts name/feed/artwork" {
    const json =
        \\{"resultCount":2,"results":[
        \\{"collectionId":1,"collectionName":"The Daily","feedUrl":"https:\/\/feeds.x\/daily","artworkUrl600":"https:\/\/img\/600.jpg"},
        \\{"collectionId":2,"trackName":"Radiolab","feedUrl":"https:\/\/feeds.x\/radiolab","artworkUrl100":"https:\/\/img\/100.jpg"}
        \\]}
    ;
    var out: [8]Podcast = undefined;
    const n = parseItunes(json, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("The Daily", out[0].name[0..out[0].name_len]);
    try std.testing.expectEqualStrings("https://feeds.x/daily", out[0].feed_url[0..out[0].feed_url_len]);
    try std.testing.expectEqualStrings("https://img/600.jpg", out[0].artwork[0..out[0].artwork_len]);
    // Second falls back to trackName + artworkUrl100.
    try std.testing.expectEqualStrings("Radiolab", out[1].name[0..out[1].name_len]);
    try std.testing.expectEqualStrings("https://img/100.jpg", out[1].artwork[0..out[1].artwork_len]);
}

test "parseItunes extracts artistName as the card subtitle" {
    const json =
        \\{"results":[
        \\{"collectionId":1,"artistName":"The New York Times","collectionName":"The Daily","feedUrl":"https:\/\/f\/d"},
        \\{"collectionId":2,"collectionName":"No Publisher","feedUrl":"https:\/\/f\/n"}
        \\]}
    ;
    var out: [8]Podcast = undefined;
    const n = parseItunes(json, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("The New York Times", out[0].artist[0..out[0].artist_len]);
    // Missing artistName is not fatal — the show still parses, subtitle empty.
    try std.testing.expectEqual(@as(usize, 0), out[1].artist_len);
}

test "parseTopChartIds pulls the chart ids, skipping the feed header id" {
    const json =
        \\{"feed":{"title":"Top Shows","id":"https://rss.marketingtools.apple.com/x.json",
        \\"results":[
        \\{"artistName":"NYT","id":"1200361736","name":"The Daily","genres":[{"genreId":"1489","name":"News"}]},
        \\{"artistName":"Audiochuck","id":"1322200189","name":"Crime Junkie"}
        \\]}}
    ;
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("1200361736,1322200189", parseTopChartIds(json, &buf));
}

test "parseTopChartIds regression: malformed/empty input never panics" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", parseTopChartIds("", &buf));
    try std.testing.expectEqualStrings("", parseTopChartIds("{\"feed\":{\"id\":\"1\"}}", &buf)); // no results scope
    try std.testing.expectEqualStrings("", parseTopChartIds("{\"results\":[{\"id\":\"", &buf)); // truncated
    try std.testing.expectEqualStrings("", parseTopChartIds("{\"results\":[{\"id\":\"abc\"}]}", &buf)); // non-numeric
    // A tiny dst truncates at a whole id (never a half id / trailing comma).
    var small: [10]u8 = undefined;
    try std.testing.expectEqualStrings("1200361736", parseTopChartIds("{\"results\":[{\"id\":\"1200361736\"},{\"id\":\"1322200189\"}]}", &small));
}

test "buildTopChartUrl / buildLookupUrl" {
    var buf: [200]u8 = undefined;
    try std.testing.expectEqualStrings(
        "https://rss.marketingtools.apple.com/api/v2/us/podcasts/top/30/podcasts.json",
        buildTopChartUrl(30, &buf),
    );
    // limit clamped into 1..100.
    try std.testing.expectEqualStrings(
        "https://rss.marketingtools.apple.com/api/v2/us/podcasts/top/100/podcasts.json",
        buildTopChartUrl(9999, &buf),
    );
    try std.testing.expectEqualStrings(
        "https://itunes.apple.com/lookup?id=1,2&entity=podcast",
        buildLookupUrl("1,2", &buf),
    );
    try std.testing.expectEqualStrings("", buildLookupUrl("", &buf));
    // Undersized dst → "" rather than a truncated (wrong) URL.
    var tiny: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", buildLookupUrl("1,2", &tiny));
    try std.testing.expectEqualStrings("", buildTopChartUrl(30, &tiny));
}

test "parseItunes skips a result with no feedUrl" {
    const json =
        \\{"results":[
        \\{"collectionId":1,"collectionName":"No Feed"},
        \\{"collectionId":2,"collectionName":"Has Feed","feedUrl":"https:\/\/f\/x"}
        \\]}
    ;
    var out: [8]Podcast = undefined;
    const n = parseItunes(json, &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("Has Feed", out[0].name[0..out[0].name_len]);
}

test "parseItunes regression: malformed JSON never panics" {
    var out: [8]Podcast = undefined;
    try std.testing.expectEqual(@as(usize, 0), parseItunes("", &out));
    try std.testing.expectEqual(@as(usize, 0), parseItunes("{\"results\":[", &out));
    // Truncated value mid-string — must not read past end.
    _ = parseItunes("\"collectionId\":1,\"feedUrl\":\"https:\\/\\/", &out);
    _ = parseItunes("\"collectionId\":\"collectionId\":\"collectionId\":", &out);
}

test "parseRssEpisodes extracts title/enclosure/date/duration" {
    const xml =
        \\<rss><channel>
        \\<item><title>Episode One</title>
        \\<enclosure url="https://cdn.x/1.mp3" length="100" type="audio/mpeg"/>
        \\<pubDate>Mon, 01 Jan 2026 00:00:00 GMT</pubDate>
        \\<itunes:duration>32:10</itunes:duration></item>
        \\<item><title><![CDATA[Ep Two & More]]></title>
        \\<enclosure type="audio/mpeg" url="https://cdn.x/2.mp3"/></item>
        \\</channel></rss>
    ;
    var out: [8]Episode = undefined;
    const n = parseRssEpisodes(xml, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("Episode One", out[0].title[0..out[0].title_len]);
    try std.testing.expectEqualStrings("https://cdn.x/1.mp3", out[0].audio_url[0..out[0].audio_url_len]);
    try std.testing.expectEqualStrings("32:10", out[0].duration[0..out[0].duration_len]);
    // CDATA stripped; enclosure url attr found even when it follows `type`.
    try std.testing.expectEqualStrings("Ep Two & More", out[1].title[0..out[1].title_len]);
    try std.testing.expectEqualStrings("https://cdn.x/2.mp3", out[1].audio_url[0..out[1].audio_url_len]);
}

test "parseRssEpisodes regression: item without enclosure is skipped, malformed never panics" {
    const xml =
        \\<item><title>No Audio</title></item>
        \\<item><title>Good</title><enclosure url="https://cdn.x/g.mp3"/></item>
    ;
    var out: [8]Episode = undefined;
    try std.testing.expectEqual(@as(usize, 1), parseRssEpisodes(xml, &out));
    try std.testing.expectEqualStrings("Good", out[0].title[0..out[0].title_len]);
    // Truncated / garbage input.
    try std.testing.expectEqual(@as(usize, 0), parseRssEpisodes("", &out));
    _ = parseRssEpisodes("<item><enclosure url=\"", &out);
    _ = parseRssEpisodes("<item><item><item></item>", &out);
}

// ══════════════════════════════════════════════════════════
// Home deep link (library_items → reopen + resume an episode)
// ══════════════════════════════════════════════════════════
//
// Episode POSITION is already persisted by the generic mpv path
// (player.saveCurrentPosition → history.savePlaybackPosition → watch_history,
// keyed by the enclosure URL, and replayed by player.tryResumePosition). What a
// podcast lacked was IDENTITY in the unified read-model: this link carries the
// show/episode/artwork so `library_items` holds a real podcast row instead of an
// anonymous playback entry, and reopening it restores the now-playing card.

/// RSS commonly publishes an RFC date and duration as raw seconds.
pub fn displayDate(raw: []const u8) []const u8 {
    const date = std.mem.trim(u8, raw, " \t\r\n");
    if (date.len >= 10 and date[4] == '-' and date[7] == '-') {
        for (date[0..10], 0..) |c, i| {
            if (i != 4 and i != 7 and !std.ascii.isDigit(c)) break;
        } else return date[0..10];
    }
    const start = if (std.mem.indexOf(u8, date, ", ")) |i| i + 2 else 0;
    const rest = date[start..];
    var fields = std.mem.tokenizeScalar(u8, rest, ' ');
    const day = fields.next() orelse return date;
    const month = fields.next() orelse return date;
    const year = fields.next() orelse return date;
    if (day.len <= 2 and month.len == 3 and year.len == 4 and std.ascii.isDigit(year[0]))
        return rest[0..fields.index];
    return date;
}

pub fn displayDuration(raw: []const u8, out: []u8) []const u8 {
    var fields = std.mem.splitScalar(u8, std.mem.trim(u8, raw, " \t\r\n"), ':');
    var total: u32 = 0;
    var count: usize = 0;
    while (fields.next()) |part| {
        if (count >= 3 or part.len == 0 or part.len > 7) return "";
        for (part) |c| if (!std.ascii.isDigit(c)) return "";
        const n = std.fmt.parseInt(u32, part, 10) catch return "";
        if (count > 0 and n >= 60) return "";
        total = std.math.mul(u32, total, 60) catch return "";
        total = std.math.add(u32, total, n) catch return "";
        count += 1;
    }
    if (total == 0) return "";
    if (total < 60) return std.fmt.bufPrint(out, "{d} sec", .{total}) catch "";
    if (total < 3600) return std.fmt.bufPrint(out, "{d} min", .{total / 60}) catch "";
    const minutes = total / 60 % 60;
    if (minutes == 0) return std.fmt.bufPrint(out, "{d} hr", .{total / 3600}) catch "";
    return std.fmt.bufPrint(out, "{d} hr {d} min", .{ total / 3600, minutes }) catch "";
}

pub const feed_route_prefix = "opal://podcast/";
pub const max_feed_route = feed_route_prefix.len + 32 + 1 + 300;
pub const FeedRoute = struct { fingerprint: [32]u8, feed: []const u8 };

/// Only public feed URLs may cross the history / export boundary.
pub fn publicUrl(url: []const u8) bool {
    if (!isFeedUrl(url) or std.mem.indexOfAny(u8, url, "?#|") != null) return false;
    const uri = std.Uri.parse(url) catch return false;
    return uri.user == null and uri.password == null;
}

pub fn feedRoute(out: []u8, feed: []const u8, fingerprint: [32]u8) []const u8 {
    if (feed.len > 300 or !publicUrl(feed)) return "";
    return std.fmt.bufPrint(out, "{s}{s}/{s}", .{ feed_route_prefix, fingerprint, feed }) catch "";
}

pub fn parseFeedRoute(route: []const u8) ?FeedRoute {
    if (!std.mem.startsWith(u8, route, feed_route_prefix) or route.len > max_feed_route) return null;
    const rest = route[feed_route_prefix.len..];
    if (rest.len <= 33 or rest[32] != '/' or !publicUrl(rest[33..])) return null;
    for (rest[0..32]) |c| if (!std.ascii.isHex(c)) return null;
    return .{ .fingerprint = rest[0..32].*, .feed = rest[33..] };
}

/// The fields a home "Continue" row needs to reopen a podcast episode.
pub const PodcastLink = struct {
    url: []const u8, // audio enclosure URL — also the resume key mpv uses
    artwork: []const u8, // show artwork (now-playing card)
    show: []const u8, // show name → card subtitle
    title: []const u8, // episode title → card title
};

/// Encode a podcast deep link: `podcast|<url>|<artwork>|<show>|<title>`. The
/// episode title runs to the end so its own separators can't truncate it.
/// Empty slice when there's no URL to play or it won't fit.
pub fn formatDeepLink(out: []u8, url: []const u8, artwork: []const u8, show: []const u8, title: []const u8) []const u8 {
    if (url.len == 0) return out[0..0];
    return std.fmt.bufPrint(out, "podcast|{s}|{s}|{s}|{s}", .{ url, artwork, show, title }) catch out[0..0];
}

/// Decode a `podcast|…` deep link. Null when the prefix/field count is wrong, so
/// a foreign link can never be routed into the podcast player.
pub fn parseDeepLink(link: []const u8) ?PodcastLink {
    const prefix = "podcast|";
    if (!std.mem.startsWith(u8, link, prefix)) return null;
    var rest = link[prefix.len..];
    const i = std.mem.indexOfScalar(u8, rest, '|') orelse return null;
    const url = rest[0..i];
    if (url.len > max_enclosure_url or (!isFeedUrl(url) and parseFeedRoute(url) == null)) return null;
    rest = rest[i + 1 ..];
    const j = std.mem.indexOfScalar(u8, rest, '|') orelse return null;
    const artwork = rest[0..j];
    rest = rest[j + 1 ..];
    const k = std.mem.indexOfScalar(u8, rest, '|') orelse return null;
    return .{ .url = url, .artwork = artwork, .show = rest[0..k], .title = rest[k + 1 ..] };
}

test "podcast deep link: round-trips through format/parse" {
    var buf: [1024]u8 = undefined;
    const link = formatDeepLink(&buf, "https://cdn.x/ep12.mp3", "https://cdn.x/art.jpg", "The Show", "Episode 12");
    try std.testing.expectEqualStrings(
        "podcast|https://cdn.x/ep12.mp3|https://cdn.x/art.jpg|The Show|Episode 12",
        link,
    );
    const got = parseDeepLink(link).?;
    try std.testing.expectEqualStrings("https://cdn.x/ep12.mp3", got.url);
    try std.testing.expectEqualStrings("https://cdn.x/art.jpg", got.artwork);
    try std.testing.expectEqualStrings("The Show", got.show);
    try std.testing.expectEqualStrings("Episode 12", got.title);
}

test "podcast deep link: optional artwork/show still parse" {
    var buf: [1024]u8 = undefined;
    const link = formatDeepLink(&buf, "https://cdn.x/e.mp3", "", "", "Ep");
    const got = parseDeepLink(link).?;
    try std.testing.expectEqualStrings("", got.artwork);
    try std.testing.expectEqualStrings("", got.show);
    try std.testing.expectEqualStrings("Ep", got.title);
}

test "podcast deep link: rejects foreign links and malformed input" {
    try std.testing.expect(parseDeepLink("https://cdn.x/e.mp3") == null);
    try std.testing.expect(parseDeepLink("comic|https://x.tld/i|T") == null);
    try std.testing.expect(parseDeepLink("novel|wikisource||F") == null);
    try std.testing.expect(parseDeepLink("podcast|https://cdn.x/e.mp3|art") == null); // too few fields
    try std.testing.expect(parseDeepLink("podcast||art|show|T") == null); // no playable url
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("", formatDeepLink(&buf, "", "a", "s", "T"));
    var tiny: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", formatDeepLink(&tiny, "https://cdn.x/e.mp3", "", "", "T"));
}

test "podcast deep link: an episode title containing '|' survives" {
    var buf: [1024]u8 = undefined;
    const link = formatDeepLink(&buf, "https://cdn.x/e.mp3", "", "Show", "Ep 4 | Part 2");
    try std.testing.expectEqualStrings("Ep 4 | Part 2", parseDeepLink(link).?.title);
}

/// gpodder.net is an independent, keyless directory with direct RSS URLs.
pub fn parseGpodder(a: std.mem.Allocator, json: []const u8, out: []Podcast) usize {
    const doc = std.json.parseFromSlice(std.json.Value, a, json, .{}) catch return 0;
    defer doc.deinit();
    return parseGpodderValue(doc.value, out) orelse 0;
}

/// Independent directory adapter distinguishes a valid empty page from an
/// error/malformed top-level response, matching the Apple parser contract.
pub fn parseGpodderValue(root: std.json.Value, out: []Podcast) ?usize {
    if (root != .array) return null;
    var n: usize = 0;
    for (root.array.items) |row| {
        if (n == out.len) break;
        if (row != .object) continue;
        const title = jsonValueString(row.object.get("title"));
        const feed = jsonValueString(row.object.get("url"));
        if (title.len == 0 or !isFeedUrl(feed) or feed.len > out[n].feed_url.len) continue;
        out[n] = .{};
        out[n].name_len = copyInto(&out[n].name, title);
        out[n].feed_url_len = copyInto(&out[n].feed_url, feed);
        out[n].artist_len = copyInto(&out[n].artist, jsonValueString(row.object.get("author")));
        out[n].artwork_len = copyInto(&out[n].artwork, jsonValueString(row.object.get("logo_url")));
        n += 1;
    }
    return n;
}

test "gpodder universal search distinguishes empty directory from error JSON" {
    var rows: [2]Podcast = undefined;
    const empty = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "[]", .{});
    defer empty.deinit();
    try std.testing.expectEqual(@as(?usize, 0), parseGpodderValue(empty.value, &rows));
    const failure = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"error\":\"unavailable\"}", .{});
    defer failure.deinit();
    try std.testing.expect(parseGpodderValue(failure.value, &rows) == null);
}

/// fyyd.de — a third independent, keyless directory. `{"status":1,"data":[…]}`
/// with the RSS address in `xmlURL`. A non-1 status or a missing `data` array
/// is an error envelope (null), distinct from a valid empty search (0).
pub fn parseFyydValue(root: std.json.Value, out: []Podcast) ?usize {
    if (root != .object) return null;
    const status = root.object.get("status") orelse return null;
    if (status != .integer or status.integer != 1) return null;
    const rows = root.object.get("data") orelse return null;
    if (rows != .array) return null;
    var n: usize = 0;
    for (rows.array.items) |row| {
        if (n == out.len) break;
        if (row != .object) continue;
        const title = jsonValueString(row.object.get("title"));
        const feed = jsonValueString(row.object.get("xmlURL"));
        if (title.len == 0 or !isFeedUrl(feed) or feed.len > out[n].feed_url.len) continue;
        out[n] = .{};
        out[n].name_len = copyInto(&out[n].name, title);
        out[n].feed_url_len = copyInto(&out[n].feed_url, feed);
        out[n].artist_len = copyInto(&out[n].artist, jsonValueString(row.object.get("author")));
        var art = jsonValueString(row.object.get("imgURL"));
        if (art.len == 0 or art.len > out[n].artwork.len) art = jsonValueString(row.object.get("layoutImageURL"));
        if (art.len <= out[n].artwork.len) out[n].artwork_len = copyInto(&out[n].artwork, art);
        n += 1;
    }
    return n;
}

test "fyyd directory rows carry the RSS address and reject error envelopes" {
    // Captured 2026-11 from api.fyyd.de/0.2/search/podcast?title=dune&count=8 (trimmed).
    const body =
        \\{"status":1,"msg":"ok","meta":{"paging":{"count":8,"page":0}},"data":[
        \\{"title":"Dune: Prophecy The Official Podcast","id":87264,
        \\"xmlURL":"https:\/\/feeds.megaphone.fm\/WMHY9760727056","htmlURL":null,
        \\"imgURL":"https:\/\/megaphone.imgix.net\/podcasts\/b699cd60\/image\/cover.jpg",
        \\"layoutImageURL":"https:\/\/img-1.fyyd.de\/pd\/layout\/87264.jpg","author":"HBO"},
        \\{"title":"No feed","xmlURL":null}]}
    ;
    var rows: [4]Podcast = undefined;
    const ok = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer ok.deinit();
    try std.testing.expectEqual(@as(?usize, 1), parseFyydValue(ok.value, &rows));
    try std.testing.expectEqualStrings("https://feeds.megaphone.fm/WMHY9760727056", rows[0].feed_url[0..rows[0].feed_url_len]);
    try std.testing.expectEqualStrings("HBO", rows[0].artist[0..rows[0].artist_len]);
    try std.testing.expect(std.mem.startsWith(u8, rows[0].artwork[0..rows[0].artwork_len], "https://megaphone.imgix.net/"));
    const empty = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"status\":1,\"data\":[]}", .{});
    defer empty.deinit();
    try std.testing.expectEqual(@as(?usize, 0), parseFyydValue(empty.value, &rows));
    const failure = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"status\":0,\"msg\":\"error\"}", .{});
    defer failure.deinit();
    try std.testing.expect(parseFyydValue(failure.value, &rows) == null);
}

/// The keyless directories universal search asks, in publication order.
pub const Directory = enum {
    apple,
    gpodder,
    fyyd,

    pub fn label(self: Directory) []const u8 {
        return switch (self) {
            .apple => "Apple Podcasts",
            .gpodder => "gpodder",
            .fyyd => "fyyd",
        };
    }

    /// `encoded` is the percent-encoded query. Returns "" if `out` is too small.
    pub fn searchUrl(self: Directory, encoded: []const u8, limit: usize, out: []u8) []const u8 {
        return switch (self) {
            .apple => std.fmt.bufPrint(out, "https://itunes.apple.com/search?media=podcast&limit={d}&term={s}", .{ limit, encoded }),
            .gpodder => std.fmt.bufPrint(out, "https://gpodder.net/search.json?q={s}", .{encoded}),
            .fyyd => std.fmt.bufPrint(out, "https://api.fyyd.de/0.2/search/podcast?title={s}&count={d}", .{ encoded, limit }),
        } catch "";
    }

    pub fn parse(self: Directory, root: std.json.Value, out: []Podcast) ?usize {
        return switch (self) {
            .apple => parseItunesValue(root, out),
            .gpodder => parseGpodderValue(root, out),
            .fyyd => parseFyydValue(root, out),
        };
    }
};

/// Tally of the independent podcast providers one universal search asked
/// (directories and installed feeds alike).
pub const ProviderTally = struct {
    answered: usize = 0,
    failed: usize = 0,

    /// The Podcasts source is a transport failure only when NOTHING answered.
    /// One unreachable directory or one oversized installed feed used to mark
    /// the whole source `transport_failed`, although the others replied.
    pub fn transportFailed(self: ProviderTally) bool {
        return self.answered == 0 and self.failed > 0;
    }
};

/// Byte range requested when probing an installed feed for its show header.
/// Publisher feeds run 1-5 MB (Huberman Lab: 4.5 MB) but the title, author and
/// artwork sit before the first <item>, inside the first few KB.
pub const FEED_PROBE_RANGE = "0-131071";

/// Installed feeds probed per universal search. Each probe is a bounded
/// sequential request, so the count stays fixed; `feedProbeOrder` decides
/// which feeds spend it.
pub const FEED_PROBE_LIMIT: usize = 12;

/// True when a query word (3+ alphanumerics) appears in the installed source
/// id or its feed URL — "lex fridman" against `podcast-lex`.
pub fn feedLikelyMatches(id: []const u8, url: []const u8, query: []const u8) bool {
    var i: usize = 0;
    while (i < query.len) {
        while (i < query.len and !std.ascii.isAlphanumeric(query[i])) i += 1;
        const start = i;
        while (i < query.len and std.ascii.isAlphanumeric(query[i])) i += 1;
        const word = query[start..i];
        if (word.len < 3) continue;
        if (std.ascii.findIgnoreCase(id, word) != null or std.ascii.findIgnoreCase(url, word) != null) return true;
    }
    return false;
}

/// Feed indices to probe, likely matches first. Regression: with more than
/// twelve feeds installed only the first twelve were ever searched, so a show
/// installed later could never appear in universal search.
pub fn feedProbeOrder(likely: []const bool, out: []usize) usize {
    var n: usize = 0;
    for ([_]bool{ true, false }) |want| {
        for (likely, 0..) |hit, index| {
            if (n == out.len) return n;
            if (hit == want) {
                out[n] = index;
                n += 1;
            }
        }
    }
    return n;
}

test "feedProbeOrder: a matching feed past the bound is probed first" {
    var likely: [37]bool = @splat(false);
    likely[30] = feedLikelyMatches("podcast-lex", "https://lexfridman.com/feed/podcast/", "Lex Fridman");
    likely[5] = feedLikelyMatches("bbc-global-news", "https://podcasts.files.bbci.co.uk/p02nq0gn.rss", "lex");
    var order: [FEED_PROBE_LIMIT]usize = undefined;
    const n = feedProbeOrder(&likely, &order);
    try std.testing.expectEqual(FEED_PROBE_LIMIT, n);
    try std.testing.expectEqual(@as(usize, 30), order[0]);
    try std.testing.expectEqual(@as(usize, 0), order[1]);
    try std.testing.expectEqual(@as(usize, 10), order[11]);
    try std.testing.expect(!likely[5]);
}

test "feedProbeOrder: fewer feeds than the bound are all probed once" {
    const likely = [_]bool{ false, true, false };
    var order: [FEED_PROBE_LIMIT]usize = undefined;
    try std.testing.expectEqual(@as(usize, 3), feedProbeOrder(&likely, &order));
    try std.testing.expectEqualSlices(usize, &.{ 1, 0, 2 }, order[0..3]);
}

test "feedLikelyMatches: short words and punctuation never match everything" {
    try std.testing.expect(!feedLikelyMatches("podcast-lex", "https://a.test/feed", "a of"));
    try std.testing.expect(feedLikelyMatches("npr-up-first", "https://feeds.npr.org/510318/podcast.xml", "up first!"));
    try std.testing.expect(!feedLikelyMatches("x", "https://a.test/feed", ""));
}

/// Whether a (possibly head-truncated) feed body is a podcast show rather than
/// a general RSS/torrent feed. YouTube channel Atom feeds carry neither an
/// itunes namespace nor an audio enclosure, so they are accepted by address.
pub fn isPodcastFeedBody(xml: []const u8, url: []const u8) bool {
    if (isYouTubeFeed(url)) return std.mem.indexOf(u8, xml, "<feed") != null;
    return std.mem.indexOf(u8, xml, "itunes:") != null or
        std.mem.indexOf(u8, xml, "type=\"audio/") != null or
        std.mem.indexOf(u8, xml, "type='audio/") != null;
}

test "regression: one failed or empty podcast directory never fails the whole source" {
    // gpodder answered `[]` for "dune" while Apple had rows; four oversized
    // installed feeds had already been reported as transport failures.
    try std.testing.expect(!(ProviderTally{ .answered = 1, .failed = 4 }).transportFailed());
    try std.testing.expect(!(ProviderTally{ .answered = 3, .failed = 0 }).transportFailed());
    try std.testing.expect((ProviderTally{ .answered = 0, .failed = 2 }).transportFailed());
    try std.testing.expect(!(ProviderTally{}).transportFailed());
}

test "podcast directory URLs and labels" {
    var b: [256]u8 = undefined;
    try std.testing.expectEqualStrings("https://itunes.apple.com/search?media=podcast&limit=5&term=lex%20fridman", Directory.apple.searchUrl("lex%20fridman", 5, &b));
    try std.testing.expectEqualStrings("https://gpodder.net/search.json?q=dune", Directory.gpodder.searchUrl("dune", 5, &b));
    try std.testing.expectEqualStrings("https://api.fyyd.de/0.2/search/podcast?title=dune&count=5", Directory.fyyd.searchUrl("dune", 5, &b));
    var tiny: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", Directory.fyyd.searchUrl("dune", 5, &tiny));
    try std.testing.expectEqualStrings("fyyd", Directory.fyyd.label());
}

test "regression: a head-truncated publisher feed still yields its show, YouTube feeds count" {
    // First bytes of podcasts.files.bbci.co.uk/p02nq0gn.rss (1.1 MB; 2026-11), cut mid-item.
    const head =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><rss xmlns:itunes=\"http://www.itunes.com/dtds/podcast-1.0.dtd\" version=\"2.0\"><channel>" ++
        "<title>Global News Podcast</title><itunes:author>BBC World Service</itunes:author>" ++
        "<itunes:image href=\"https://ichef.bbci.co.uk/images/ic/3000x3000/p0lc6vkb.jpg\"/>" ++
        "<item><title>Truncated epis";
    const url = "https://podcasts.files.bbci.co.uk/p02nq0gn.rss";
    try std.testing.expect(isPodcastFeedBody(head, url));
    const show = parseFeedShow(head, url).?;
    try std.testing.expectEqualStrings("Global News Podcast", show.name[0..show.name_len]);
    try std.testing.expectEqualStrings("BBC World Service", show.artist[0..show.artist_len]);
    const yt = "https://www.youtube.com/feeds/videos.xml?channel_id=UCSHZKyawb77ixDdsGog4iWA";
    const atom = "<feed xmlns:yt=\"http://www.youtube.com/xml/schemas/2015\"><title>Lex Fridman</title><author><name>Lex Fridman</name></author><entry><yt:videoId>abcdefghijk</yt:videoId></entry></feed>";
    try std.testing.expect(isPodcastFeedBody(atom, yt));
    try std.testing.expectEqualStrings("Lex Fridman", parseFeedShow(atom, yt).?.name[0..parseFeedShow(atom, yt).?.name_len]);
    try std.testing.expect(!isPodcastFeedBody("<rss><channel><title>Torrents</title></channel></rss>", "https://tracker.test/rss"));
}

fn jsonValueString(value: ?std.json.Value) []const u8 {
    const v = value orelse return "";
    return if (v == .string) v.string else "";
}

pub fn isFeedUrl(url: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(url, "https://") and !std.ascii.startsWithIgnoreCase(url, "http://")) return false;
    for (url) |byte| if (byte <= 0x20 or byte == 0x7f) return false;
    if (!std.unicode.utf8ValidateSlice(url)) return false;
    const uri = std.Uri.parse(url) catch return false;
    return uri.host != null and !uri.host.?.isEmpty();
}

pub fn parseFeedShow(xml: []const u8, url: []const u8) ?Podcast {
    if (isYouTubeFeed(url) and std.mem.indexOf(u8, xml, "<feed") != null) {
        const header = xml[0 .. std.mem.indexOf(u8, xml, "<entry>") orelse xml.len];
        const title = xmlTag(header, "<title>", "</title>") orelse return null;
        var show: Podcast = .{};
        show.name_len = xmlText(&show.name, title);
        show.feed_url_len = copyInto(&show.feed_url, url);
        show.artist_len = xmlText(&show.artist, xmlTag(header, "<name>", "</name>") orelse "YouTube");
        if (xmlTag(xml, "<yt:videoId>", "</yt:videoId>")) |id| {
            if (validVideoId(id)) {
                const art = std.fmt.bufPrint(&show.artwork, "https://i.ytimg.com/vi/{s}/hqdefault.jpg", .{id}) catch "";
                show.artwork_len = art.len;
            }
        }
        return if (show.name_len > 0) show else null;
    }
    if (!isFeedUrl(url) or url.len > 300 or std.mem.indexOf(u8, xml, "<channel") == null) return null;
    const channel = xml[0 .. std.mem.indexOf(u8, xml, "<item") orelse xml.len];
    const title = xmlTag(channel, "<title>", "</title>") orelse return null;
    var show: Podcast = .{};
    show.name_len = xmlText(&show.name, title);
    show.feed_url_len = copyInto(&show.feed_url, url);
    if (xmlTag(channel, "<itunes:author>", "</itunes:author>")) |author| show.artist_len = xmlText(&show.artist, author);
    if (std.mem.indexOf(u8, channel, "<itunes:image")) |at| {
        const end = std.mem.indexOfScalarPos(u8, channel, at, '>') orelse channel.len;
        if (xmlAttr(channel[at..end], "href=\"")) |art| show.artwork_len = xmlText(&show.artwork, art);
    }
    return show;
}

/// Preserve directory order and deduplicate shows shared by multiple catalogs.
pub fn appendUnique(out: []Podcast, start: usize, incoming: []const Podcast) usize {
    var n = @min(start, out.len);
    rows: for (incoming) |row| {
        if (n == out.len) break;
        for (out[0..n]) |old| {
            if (std.mem.eql(u8, old.feed_url[0..old.feed_url_len], row.feed_url[0..row.feed_url_len])) continue :rows;
        }
        out[n] = row;
        n += 1;
    }
    return n;
}

test "independent podcast directory merges by feed URL and accepts direct RSS" {
    var rows: [3]Podcast = undefined;
    const n = parseGpodder(std.testing.allocator,
        \\[{"title":"Science","url":"https://example.test/rss","author":"Publisher"},{"title":"Bad","url":"file:///tmp/no"}]
    , &rows);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(usize, 1), appendUnique(&rows, n, rows[0..n]));
    const show = parseFeedShow("<rss><channel><title>Independent show</title><item><title>Episode</title></item></channel></rss>", "https://example.test/feed").?;
    try std.testing.expectEqualStrings("Independent show", show.name[0..show.name_len]);
    try std.testing.expectEqual(@as(usize, 2), appendUnique(&rows, n, &.{show}));
}

test "episode URLs preserve the full player limit and reject malformed or oversized addresses" {
    const start = "https://cdn.test/f?";
    const padding = try std.testing.allocator.alloc(u8, max_enclosure_url - start.len - 1);
    defer std.testing.allocator.free(padding);
    @memset(padding, 'x');
    const feed = try std.fmt.allocPrint(std.testing.allocator, "<rss><channel><item><title>Full</title><enclosure url='{s}{s}&amp;'/></item>" ++
        "<item><title>Oversize</title><enclosure url='{s}{s}xy'/></item>" ++
        "<item><title>Bad host</title><enclosure url='https://'/></item>" ++
        "<item><title>NUL</title><enclosure url='https://cdn.test/a&#0;.mp3'/></item>" ++
        "<item><enclosure url='http://cdn.test/missing-title.mp3'/></item></channel></rss>", .{ start, padding, start, padding });
    defer std.testing.allocator.free(feed);
    var episodes: [2]Episode = undefined;
    const page = parseRssEpisodePage(feed, &episodes, 0);
    try std.testing.expectEqual(@as(usize, 1), page.total);
    try std.testing.expectEqual(max_enclosure_url, episodes[0].audio_url_len);
    try std.testing.expectEqual(@as(u8, '&'), episodes[0].audio_url[max_enclosure_url - 1]);
    try std.testing.expect(parseDeepLink("podcast|https://|art|show|title") == null);
}

test "RSS enclosures decode XML entities and accept single quoted attributes" {
    var episodes: [2]Episode = undefined;
    const n = parseRssEpisodes("<rss><channel><item><title>Science &amp; Space</title><enclosure url='https://cdn.test/audio.mp3?a=1&amp;b=2' type='audio/mpeg'/></item></channel></rss>", &episodes);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("https://cdn.test/audio.mp3?a=1&b=2", episodes[0].audio_url[0..episodes[0].audio_url_len]);
    try std.testing.expectEqualStrings("Science & Space", episodes[0].title[0..episodes[0].title_len]);
}

test "RSS pages count usable items beyond 200 and have a truthful end" {
    const item = "<item><title>Episode</title><enclosure url='https://cdn.test/a.mp3'/></item>";
    const invalid = "<item><title>No enclosure</title></item>";
    const xml = "<rss><channel>" ++ @import("opal-repeat").bytes(item ++ invalid, 205) ++ "</channel></rss>";
    const rows = try std.testing.allocator.alloc(Episode, 200);
    defer std.testing.allocator.free(rows);
    const first = parseRssEpisodePage(xml, rows, 0);
    try std.testing.expectEqual(@as(usize, 200), first.count);
    try std.testing.expectEqual(@as(usize, 205), first.total);
    const last = parseRssEpisodePage(xml, rows, 200);
    try std.testing.expectEqual(@as(usize, 5), last.count);
    try std.testing.expectEqual(@as(usize, 205), last.total);
    try std.testing.expectEqual(@as(usize, 0), parseRssEpisodePage(xml, rows, 205).count);
}

test "RSS chooses playable audio enclosure instead of first nonaudio attachment" {
    var rows: [2]Episode = undefined;
    const feed = "<rss><channel><item><title>Episode</title><enclosure url='https://cdn.test/cover.jpg' type='image/jpeg'/><enclosure url='https://cdn.test/episode.mp3' type='audio/mpeg'/></item><item><title>Not audio</title><enclosure url='https://cdn.test/page.html' type='text/html'/></item></channel></rss>";
    const page = parseRssEpisodePage(feed, &rows, 0);
    try std.testing.expectEqual(@as(usize, 1), page.total);
    try std.testing.expectEqualStrings("https://cdn.test/episode.mp3", rows[0].audio_url[0..rows[0].audio_url_len]);
}

test "RSS video podcasts remain playable and mixed enclosures prefer audio" {
    var rows: [3]Episode = undefined;
    const feed = "<rss><channel><item><title>Video</title><enclosure type='video/mp4' url='https://cdn.test/episode.mp4'/></item><item><title>Mixed</title><enclosure type='video/mp4' url='https://cdn.test/mixed.mp4'/><enclosure type='audio/ogg' url='https://cdn.test/mixed.ogg'/></item><item><title>Ogg</title><enclosure type='application/ogg' url='https://cdn.test/episode.ogg'/></item></channel></rss>";
    const page = parseRssEpisodePage(feed, &rows, 0);
    try std.testing.expectEqual(@as(usize, 3), page.total);
    try std.testing.expectEqualStrings("https://cdn.test/episode.mp4", rows[0].audio_url[0..rows[0].audio_url_len]);
    try std.testing.expectEqualStrings("https://cdn.test/mixed.ogg", rows[1].audio_url[0..rows[1].audio_url_len]);
    try std.testing.expectEqualStrings("https://cdn.test/episode.ogg", rows[2].audio_url[0..rows[2].audio_url_len]);
}

/// A refresh keeps old rows until a provider supplies fresh rows; one slow
/// provider cannot delay publication or turn a successful sibling into failure.
pub const ProgressivePublication = struct {
    published: bool = false,
    succeeded: bool = false,
    pub fn accept(self: *ProgressivePublication, count: usize, ok: bool) bool {
        self.succeeded = self.succeeded or ok;
        const first = count > 0 and !self.published;
        self.published = self.published or count > 0;
        return first;
    }
    pub fn clearOnFinish(self: ProgressivePublication) bool {
        return self.succeeded and !self.published;
    }
};
pub fn titleMatches(title: []const u8, query: []const u8) bool {
    if (query.len == 0) return true;
    if (query.len > title.len) return false;
    for (0..title.len - query.len + 1) |index| {
        if (std.ascii.eqlIgnoreCase(title[index..][0..query.len], query)) return true;
    }
    return false;
}
test "progressive podcast publication paints fast sibling before slow completion" {
    var progress: ProgressivePublication = .{};
    try std.testing.expect(!progress.accept(0, false));
    try std.testing.expect(progress.accept(2, true));
    try std.testing.expect(!progress.accept(3, true));
    try std.testing.expect(!progress.clearOnFinish());
    var empty: ProgressivePublication = .{};
    _ = empty.accept(0, true);
    try std.testing.expect(empty.clearOnFinish());
    try std.testing.expect(!ProgressivePublication.clearOnFinish(.{}));
    try std.testing.expect(titleMatches("Independent science", "SCIENCE"));
    try std.testing.expect(!titleMatches("Science", "Drama"));
}

pub fn buildCountryChartUrl(limit: usize, country: []const u8, out: []u8) []const u8 {
    if (country.len != 2 or !std.ascii.isAlphabetic(country[0]) or !std.ascii.isAlphabetic(country[1])) return "";
    return std.fmt.bufPrint(out, "https://rss.marketingtools.apple.com/api/v2/{c}{c}/podcasts/top/{d}/podcasts.json", .{ std.ascii.toLower(country[0]), std.ascii.toLower(country[1]), std.math.clamp(limit, 1, 100) }) catch "";
}
test "podcast charts use the selected country" {
    var buf: [200]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, buildCountryChartUrl(30, "IN", &buf), "/in/podcasts/") != null);
    try std.testing.expectEqualStrings("", buildCountryChartUrl(30, "bad", &buf));
}

pub fn isYouTubeFeed(url: []const u8) bool {
    return (std.mem.startsWith(u8, url, "https://www.youtube.com/feeds/videos.xml?") or std.mem.startsWith(u8, url, "https://youtube.com/feeds/videos.xml?")) and url.len <= 300;
}
fn validVideoId(id: []const u8) bool {
    if (id.len != 11) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}
fn parseYouTubeEpisodePage(xml: []const u8, out: []Episode, offset: usize) EpisodePage {
    var count: usize = 0;
    var total: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, xml, pos, "<entry>")) |start| {
        const end = std.mem.indexOfPos(u8, xml, start, "</entry>") orelse break;
        pos = end + 8;
        const entry = xml[start..end];
        const id = xmlTag(entry, "<yt:videoId>", "</yt:videoId>") orelse continue;
        if (!validVideoId(id)) continue;
        const title = xmlTag(entry, "<title>", "</title>") orelse continue;
        total += 1;
        if (total <= offset or count == out.len) continue;
        var episode: Episode = .{};
        episode.title_len = xmlText(&episode.title, title);
        const url = std.fmt.bufPrint(&episode.audio_url, "https://www.youtube.com/watch?v={s}", .{id}) catch continue;
        episode.audio_url_len = url.len;
        if (xmlTag(entry, "<published>", "</published>")) |date| episode.date_len = xmlText(&episode.date, date);
        if (xmlTag(entry, "<media:description>", "</media:description>")) |description| episode.summary_len = xmlText(&episode.summary, description);
        out[count] = episode;
        count += 1;
    }
    return .{ .count = count, .total = total };
}
test "YouTube podcast Atom feed exposes real video identities and pages" {
    const xml = "<feed><title>Podcast</title><author><name>Creator</name></author><entry><yt:videoId>abcdefghijk</yt:videoId><title>Interview &amp; more</title><published>2026-10-29</published></entry><entry><yt:videoId>bad</yt:videoId><title>Invalid</title></entry></feed>";
    const show = parseFeedShow(xml, "https://www.youtube.com/feeds/videos.xml?channel_id=UCtest").?;
    try std.testing.expectEqualStrings("Podcast", show.name[0..show.name_len]);
    var rows: [2]Episode = undefined;
    const page = parseRssEpisodePage(xml, &rows, 0);
    try std.testing.expectEqual(@as(usize, 1), page.total);
    try std.testing.expectEqualStrings("https://www.youtube.com/watch?v=abcdefghijk", rows[0].audio_url[0..rows[0].audio_url_len]);
    try std.testing.expectEqual(@as(usize, 0), parseRssEpisodePage(xml, &rows, 1).count);
}

test "a rotating enclosure resolves only one matching episode, independent of order" {
    const first = "<item><guid isPermaLink='false'>ep1</guid><title>Original</title><enclosure url='https://a.test/old?sig=old'/></item>";
    const refreshed = "<item><guid>ep1</guid><title>Renamed</title><enclosure url='https://b.test/new?sig=new'/></item>";
    const other = "<item><title>Original</title><enclosure url='https://a.test/other'/></item>";
    var episodes: [1]Episode = undefined;
    try std.testing.expectEqual(@as(usize, 1), parseRssEpisodes(first, &episodes));
    const key = episodes[0].fingerprint;
    const found = findEpisode(other ++ refreshed, key).?;
    try std.testing.expectEqualStrings("https://b.test/new?sig=new", found.audio_url[0..found.audio_url_len]);
    try std.testing.expect(findEpisode(refreshed ++ refreshed, key) == null);
    try std.testing.expect(findEpisode(other, key) == null);
    var buf: [max_feed_route]u8 = undefined;
    const route = feedRoute(&buf, "https://pod.test/show", key);
    try std.testing.expectEqualStrings("https://pod.test/show", parseFeedRoute(route).?.feed);
    try std.testing.expectEqualStrings(&key, &parseFeedRoute(route).?.fingerprint);
    for ([_][]const u8{ "https://user@pod.test/feed", "https://pod.test/?auth=private", "https://pod.test/#private", "https://pod.test/a|b" }) |feed| {
        try std.testing.expectEqualStrings("", feedRoute(&buf, feed, key));
    }
}

test "episode metadata uses readable dates and durations" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("12 Mar 2025", displayDate("Wed, 12 Mar 2025 10:02:00 GMT"));
    try std.testing.expectEqualStrings("2025-03-12", displayDate("2025-03-12T14:00:00Z"));
    try std.testing.expectEqualStrings("32 min", displayDuration("1923", &buf));
    try std.testing.expectEqualStrings("1 hr 2 min", displayDuration("01:02:09", &buf));
    try std.testing.expectEqualStrings("21 sec", displayDuration("00:21", &buf));
    for ([_][]const u8{ "", "1:99", "NaN", "0", "9223372036854775807", "9999999:50:50" }) |invalid|
        try std.testing.expectEqualStrings("", displayDuration(invalid, &buf));
}
