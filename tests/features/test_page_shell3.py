"""Auto-split from tests/test_features.py — Page Shell (part 3) tests.
Byte-for-byte identical test bodies; see tests/features/harness.py for the
shared @test decorator, helpers, and run_all()."""
from .harness import *  # noqa: F401,F403
import os, sys, subprocess, sqlite3, socket, time, json  # noqa: F401

@test("TV details adapt thumbnails, text, seasons and actions to available width", "Page Shell")
def test_tv_detail_responsive():
    detail = _src("src/services/tmdb.zig").split("fn renderTvDetail() void {", 1)[1]
    checks = {
        "live and drawer width": 'tv_layout_pure.zig' in detail and 'parent_width' in detail,
        "one page scroller": detail.count('dvui.scrollArea(') == 1,
        "artwork-led cards": 'var ecard = dvui.box(@src(), .{ .dir = .vertical }' in detail,
        "resume uses canonical episode label": 'episodeLabel(next_ep, &episode_label_buf)' in detail,
        "native overlap regression": 'tmdb_native_test.zig' in detail,
        "opaque readable card surface": 'const card_fill = theme.colors.bg_surface;' in detail,
        "proportional thumbnails": 'layout.thumbnail_width' in detail and 'layout.thumbnail_height' in detail,
        "wrapped title and overview": 'episode_title.addTextClick(' in detail and 'overview.addText(' in detail,
        "bounded season menu": 'dvui.floatingMenu(' in detail and 'season_label' in detail,
        "visible artwork only": 'still_box.data().visible()' in detail,
        "stacked season labels stay in flow": detail.count('.gravity_y = if (layout.stacked) 0 else 0.5') >= 2,
        "season selection dismisses popup": 'choices.close();' in detail,
        "retry recovers missing seasons": 'else fetchSeasons(t.tv_id);' in detail,
        "dense desktop catalogue": 'layout.columns' in detail and 'layout.card_width' in detail,
        "aligned episode actions": 'var title_row = dvui.box(@src(), .{ .dir = .horizontal }' in detail,
        "future episodes are inert": 'const playable = episode_state == .available;' in detail
            and 'if (playable) {' in detail and '"Upcoming" else "TBA"' in detail,
        "bounded synopsis preview": 'tvCardPreview(ov_raw, body_font' in detail
            and 'body_font.lineHeight() * 2' in detail,
    }
    missing = [name for name, ok in checks.items() if not ok]
    if missing:
        return "fail", ", ".join(missing)
    return "pass", "responsive TV detail uses wrapped content and one vertical scroller"


@test("TV details do not query SQLite at frame rate", "Page Shell")
def test_tv_detail_cached_library_snapshot():
    tm = _src("src/services/tmdb.zig")
    lib = _src("src/services/tv_library.zig")
    render = tm.split("fn renderTvDetail() void {", 1)[1]
    status = _between(tm, "pub fn renderStatusChips", "fn setShowStatus")
    checks = {
        "one combined DB projection": "pub fn detailSnapshotFor(" in lib
            and "tp.nextUp(seasons, watched" in lib
            and "tp.isWatched(watched, latest)" in lib,
        "frame shares cached projection": "fn detailUiSnapshot()" in tm
            and "detail_ui_snapshot_seen_library_revision" in tm,
        "event driven refresh": "pub fn revision() u32" in lib
            and "library_revision.fetchAdd" in lib,
        "mutations invalidate": tm.count("invalidateDetailUiSnapshot();") >= 5,
        "resume avoids direct DB": "detailUiSnapshot().library.next" in tm,
        "status avoids direct DB": "libraryGetStatus(" not in status,
        "render avoids legacy projections": "nextUpFor(" not in render
            and "lastAiredFor(" not in render,
    }
    missing = [name for name, ok in checks.items() if not ok]
    if missing:
        return "fail", ", ".join(missing)
    return "pass", "status, next-up and aired frontier share one invalidation-aware snapshot"

@test("Watching library: all kinds, next-up, user status", "Page Shell")
def test_tv_tracking():
    # TV tracking used to be ~80% built and quietly wrong: next-up could not
    # cross a season, tv_continue stored the LAST WATCHED episode (so every
    # consumer re-derived "what's next" and none agreed), there was no
    # per-episode resume, and nothing clamped next-up to what had actually aired.
    pure = _src("src/services/tv_pure.zig")
    lib = _src("src/services/tv_library.zig")
    dbz = _src("src/core/db.zig")
    tm = _src("src/services/tmdb.zig")
    cal = _src("src/services/tv_calendar.zig")
    pl = _src("src/player/player.zig")
    st = _src("src/core/state.zig")
    sh = _src("src/ui/shell.zig")
    rt = _src("src/core/router.zig")
    checks = {
        # The engine, and the fact that production routes through it.
        "pure engine": ("pub fn nextUp(" in pure
                        and "pub fn progress(" in pure
                        and "pub fn statusOf(" in pure),
        "aired clamp exists": "last_aired" in pure and "fn airedInSeason(" in pure,
        "specials excluded": "SPECIALS_SEASON" in pure,
        "library routes through pure": "tp.nextUp(" in lib and "tp.progress(" in lib,
        # Cross-season next-up needs every watched row + the season map, not the
        # 120-bool window of whichever season happens to be open.
        "season map persisted": "CREATE TABLE IF NOT EXISTS tv_seasons" in dbz,
        "tracked shows table": "CREATE TABLE IF NOT EXISTS tv_shows" in dbz,
        "watched loaded across seasons": "pub fn tvLoadWatchedAll(" in dbz,
        "detail resume is cross-season": "fn tvNextUp()" in tm and "nextUpFor(" in tm,
        # Per-episode resume, keyed by real episode identity.
        "episode resume columns": ("ALTER TABLE tv_watched ADD COLUMN position_secs" in dbz
                                   and "pub fn tvSavePosition(" in dbz
                                   and "pub fn tvGetPosition(" in dbz),
        "player binds the episode": "playing_episode" in pl and "tvSavePosition(" in pl,
        "player resumes the episode": "tvGetPosition(" in pl,
        # The binding is to a specific stream URL, not a bare "an episode is
        # playing" flag. Without the URL guard, playing a movie after an episode
        # writes the movie's position into the episode's row and then resumes the
        # movie at the episode's timestamp. Both save and resume must be gated.
        "episode binding is url-guarded": ("pub fn matches(" in st
                                           and pl.count("pe.matches(") >= 2
                                           and "pe.armed" in pl),
        # 64-bit columns: updated_at is a ms timestamp (~1.75e12) and would
        # silently truncate through columnInt's i32, wrecking the sort order.
        "int64 column reader": "pub fn columnInt64(" in dbz,
        # Untracking must never destroy watch history.
        "untrack keeps history": ("pub fn tvSetTracked(" in dbz
                                  and "DELETE FROM tv_watched" not in dbz),
        # User-settable status, next to the show name, changeable at any time.
        # It lives in a generic library_status table (not a tv_shows column)
        # because anime keys off a MAL id and a movie off its name.
        "status chips on detail": "pub fn renderStatusChips(" in tm,
        "user status beats derived": "pub fn effectiveStatus(" in pure and "r.user = " in lib,
        "generic status table": ("CREATE TABLE IF NOT EXISTS library_status" in dbz
                                 and "pub fn librarySetStatus(" in dbz
                                 and "pub fn libraryGetStatus(" in dbz),
        "auto-track on watch": "tvTouchShow(" in tm,
        # The Watching library is not TV-only.
        "all kinds aggregated": ("fn addTvRows(" in lib and "fn addAnimeRows(" in lib
                                 and "fn addMovieRows(" in lib),
        "kind filters": "bar.menu(@src()" in lib and "kind_filter" in lib,
        # A TV episode also lands in watch_history under its release name; listing
        # it as a "movie" would duplicate the show under a worse identity.
        "episodes excluded from movies": "subs.parse(name, &qbuf, &showbuf).is_tv" in lib,
        # "No next episode" != "caught up". With no season map we don't KNOW, and
        # saying "Caught up" hid the user's next episode (Silo: caught up at 0/10).
        "unknown never reads as caught up": ('"Not synced yet"' in pure
                                             and "if (r.prog.total == 0)" in pure),
        # Opening a show persists its season map, so "unknown" stops being
        # reachable for anything the user has actually looked at.
        "detail open persists season map": "tvUpsertSeasons(tmdb_id" in tm,
        # One fetch, one truth: the calendar no longer makes its own /3/tv/{id}
        # call, and no longer derives its own idea of what is unseen.
        "calendar consumes, not fetches": ("fn worker() void" not in cal
                                           and "p.entry.unseen = has_next_up" in cal
                                           and "markUnseen(&p, next_up != null)" in cal),
        "calendar fed by the sync": "cal.stage(" in lib,
        # The page.
        "watching route": "watching," in rt and ".watching =>" in sh,
        # Both chip rows and the visibility rule come from the tested pure module.
        "filter chips from pure": ".selected = @intFromEnum(filter)" in lib and "tp.visible(" in lib,
        # Each row costs 2 queries; polling 200 shows at 2Hz would be ~800 q/s.
        "snapshot is dirty-driven, not polled": ("library_dirty" in lib
                                                 and "last_build_ms" not in lib),
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "missing: " + ", ".join(missing)
    return "pass", "TV+anime+movies in one library; aired-clamped next-up; user-set status"


@test("Watching page: progress-first layout", "Page Shell")
def test_watching_progress_first_layout():
    lib = _src("src/services/tv_library.zig")
    pure = _src("src/services/tv_pure.zig")
    names = _src("src/core/display_name_pure.zig")
    build = _src("build.zig")
    checks = {
        "personal library before releases": lib.index("renderLibrary();") < lib.index("eztv.renderSection();"),
        "up-next rail": ("fn renderUpNextRail()" in lib
                         and "tp.isUpNext(" in lib
                         and "pub fn isUpNext(" in pure),
        "saved library section": ('renderSectionHeading("Your library"' in lib
                                  and "renderGrid(.saved)" in lib),
        "top-aligned content": ".gravity_y = 0" in _between(lib, "pub fn renderContent", "fn renderControlBar"),
        "quiet segmented filters": "bar.menu(@src()" in lib,
        "filters persist": "watching_filter" in _src("src/core/state.zig")
            and 'setKey("watching_filter"' in _src("src/core/config.zig")
            and "state.markConfigDirty()" in lib,
        "useful empty states": ('"Browse movies & TV"' in lib
                                and '"Clear filters"' in lib),
        "local filenames cleaned": ("display_name.clean(" in lib
                                    and "pub fn clean(" in names
                                    and "display_name_pure.zig" in build),
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "watching layout incomplete: " + ", ".join(missing)
    return "pass", "up next first; saved library and releases follow; no centered dead space"


@test("Player control bar: aligned SVG controls + polished drop-ups", "Page Shell")
def test_player_dropups():
    # The control-bar pickers (aspect / audio / subs / language / files) were
    # MODAL dialogs: a dimming backdrop over the video, a title bar, a close
    # button. The scrim dimmed the very thing you were adjusting. They are now
    # backdrop-less panels anchored ABOVE the chip that opened them.
    pk = _src("src/ui/pickers.zig")
    ft = _src("src/ui/footer.zig")
    sh = _src("src/ui/shell.zig")
    dp = _src("src/ui/dropup_pure.zig")
    th = _src("src/ui/theme.zig")
    bz = _src("build.zig")
    checks = {
        # Placement is pure + unit-tested; the UI only executes it.
        "pure placement": "pub fn place(" in dp and "pub fn contains(" in dp,
        "pure registered": "dropup_pure.zig" in bz,
        "pickers route through pure": "dropup.place(" in pk,
        # The whole point: no backdrop, and no window chrome.
        "no modals left": "modal = true" not in pk,
        "explicitly non-modal": ".modal = false" in pk,
        "no window title bars": "windowHeader" not in pk,
        # Anchored to the chip that opened it, so it drops UP from that chip.
        "chip anchor recorded": "picker_anchor" in ft and "recordAnchor(" in ft,
        "panel anchors to the chip": "footer.anchorFor(" in pk,
        # One measured spine keeps every control on the same optical baseline.
        "40pt control spine": (
            "36 + 2 + 2 = 40" in ft
            and ".min_size_content = .{ .w = 0, .h = footer_pure.CONTROL_CONTENT_HEIGHT }" in ft
            and ".max_size_content = .{ .w = 0, .h = footer_pure.CONTROL_CONTENT_HEIGHT }" in ft
            and ".y = footer_pure.CONTROL_VERTICAL_PADDING" in ft
            and "CONTROL_CONTENT_HEIGHT: f32 = 36" in _src("src/ui/footer_pure.zig")
            and "CONTROL_VERTICAL_PADDING: f32 = 2" in _src("src/ui/footer_pure.zig")
        ),
        "32px icon controls": _between(ft, "var ctrl_row", "// Secondary controls and transfer actions").count(
            ".min_size_content = .{ .w = 20, .h = 20 }"
        ) >= 7,
        "transport hover feedback": _between(ft, "var ctrl_row", "// Secondary controls and transfer actions").count(
            '.color_fill_hover = @import("color_compat.zig").wrap(playerControlHover())'
        ) >= 7,
        "bright-video contrast": (
            "playerControlFill(false)" in ft
            and "const player_text = theme.player_text" in ft
            and "pub const player_text: dvui.Color" in th
            and "const edge_alphas = [_]u8{ 92" in ft
        ),
        "chips share 30px geometry": (
            ".min_size_content = .{ .w = 0, .h = 30 }" in ft
            and ".max_size_content = .{ .w = std.math.floatMax(f32), .h = 30 }" in ft
        ),
        # Popovers carry the same visual language as their toolbar trigger:
        # icon-led header, measured rows and a trailing SVG check state.
        "svg popover titles": "pub fn dropUpTitle(" in pk and "dvui.icon(" in _between(pk, "pub fn dropUpTitle", "pub fn pickerOption"),
        "shared picker option": "pub fn pickerOption(" in pk,
        "selected option check": 'icons.tvg.lucide.check' in _between(pk, "pub fn pickerOption", "pub fn handleDropUpInput"),
        "aspect options use shared rows": "pickerOption(@src(), k, icons.tvg.lucide.ratio" in pk,
        # With no backdrop there is nothing to swallow a stray click, so Esc must work.
        "esc dismisses": "pub fn handleDropUpInput(" in pk
            and "pickers.handleDropUpInput();" in ft and "ke.code == .escape" in pk,
        # Fullscreen has the right icon, advertises the real double-tap shortcut,
        # and reuses the same state path the F F key gesture drives.
        "fullscreen toggles": "fullscreen_player_idx" in ft,
        "fullscreen icon": ('icons.tvg.lucide.@"maximize-2"' in ft
                            and 'icons.tvg.lucide.@"minimize-2"' in ft),
        # Labels live in the i18n table (core/locales/en.zig); the footer reads the keys.
        "fullscreen shortcut truthful": ('i18n.t(.player_fullscreen)' in ft
                                          and 'i18n.t(.player_exit_fullscreen)' in ft
                                          and '"Fullscreen (F F)"' in _src("src/core/locales/en.zig")
                                          and '"Exit fullscreen (Esc or F F)"' in _src("src/core/locales/en.zig")),
        "fullscreen no longer seeks": '"seek ' not in _between(ft, "// Fullscreen toggle.", "if (has_playlist)"),
        # The old Esc label promised an action Esc does not perform.
        "close tooltip truthful": '"Close player (Esc)"' not in ft,
        # Hidden fullscreen top chrome must not retain an invisible click target.
        "fullscreen has no stale top hit region": (
            "pub fn mouseInPlayerTopChrome" in sh
            and "fullscreen_player_idx != null" in sh.split("pub fn mouseInPlayerTopChrome")[1].split("\n}")[0]
        ),
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "missing: " + ", ".join(missing)
    return "pass", "backdrop-less drop-ups anchored above their chip; fullscreen controls match their behavior"


@test("Player: prev/next episode buttons", "Page Shell")
def test_episode_transport():
    # When a tracked TV episode is playing, the control bar gets prev/next EPISODE
    # buttons. Distinct from mpv's playlist-prev/next (a different thing, only
    # shown when there is an mpv playlist) and absent entirely for movies, where
    # "next episode" is meaningless.
    ft = _src("src/ui/footer.zig")
    lib = _src("src/services/tv_library.zig")
    pure = _src("src/services/tv_pure.zig")
    checks = {
        "neighbour logic is pure": ("pub fn episodeAfter(" in pure
                                    and "pub fn episodeBefore(" in pure),
        "library exposes neighbours": ("pub fn neighborEpisode(" in lib
                                       and "pub fn playNeighborEpisode(" in lib),
        "buttons in the control bar": '"ep-prev"' in ft and '"ep-next"' in ft,
        # Only for a tracked episode -- never for a movie / one-off file.
        "gated on a tracked episode": "tv_lib.playingEpisode()" in ft,
        "routes through the library": "tv_lib.playNeighborEpisode(" in ft,
        # "Next" must never offer an episode that hasn't aired -- that sends the
        # resolver hunting for a file that does not exist.
        "next is aired-clamped": "last_aired" in _between(lib, "pub fn neighborEpisode", "pub fn playNeighborEpisode"),
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "missing: " + ", ".join(missing)
    return "pass", "prev/next episode in the transport, aired-clamped, TV-only"


@test("Comics, OPDS and Audiobookshelf grids use the shared media card", "Page Shell")
def test_reading_grids_media_card():
    # Each reading/listening grid used to hand-roll its card with its own
    # footer constant (40/54/50) and pitch math. They now render through
    # ui/media_card.zig, and the virtualized pitch comes from rowPitch so the
    # spacer math matches the card height exactly.
    files = {
        "comics": ("src/services/comics.zig", "fn renderCoverCard(", "CARD_FOOTER", ".poster", "CARD_FOOTER_H"),
        "opds": ("src/services/opds.zig", "fn renderEntryCard(", "OPDS_CARD_FOOTER", ".poster", "OPDS_CARD_FOOTER_H"),
        "audiobookshelf": ("src/services/audiobookshelf.zig", "fn renderBookCard(", "BOOK_CARD_FOOTER", ".square", "BOOK_FOOTER_H"),
    }
    problems = []
    for name, (path, fn, footer, aspect, old_const) in files.items():
        src = _src(path)
        card = src.split(fn, 1)[1].split("\n}\n", 1)[0] if fn in src else ""
        if 'const media_card = @import("../ui/media_card.zig");' not in src:
            problems.append(name + ": no media_card import")
        if "media_card.begin(@src()" not in card or "card.endCover()" not in card or "media_card.title(" not in card:
            problems.append(name + ": card not built on media_card")
        if f".aspect = {aspect}" not in card:
            problems.append(name + f": card aspect is not {aspect}")
        if "dvui.ButtonWidget" in card:
            problems.append(name + ": hand-rolled cover button")
        if f"media_card.rowPitch(" not in src or f"{aspect}, {footer})" not in src:
            problems.append(name + ": grid pitch not from media_card.rowPitch")
        if "media_card.skeletonGrid(" not in src:
            problems.append(name + ": skeleton not shaped like the card")
        if old_const in src:
            problems.append(name + f": legacy {old_const} still present")
    comics = _src("src/services/comics.zig")
    content = comics.split("pub fn renderContent() void {", 1)[1].split("\nfn renderPluginSourceBadges", 1)[0]
    # #171: paging past the first pages must stay wired to the virtualized grid.
    if "visibleRows(total_rows, row_h" not in content or "loadMoreResults();" not in content:
        problems.append("comics: grid virtualization/paging lost")
    opds_card = _src("src/services/opds.zig").split("fn renderEntryCard(", 1)[1].split("/// Real local HTTP fixture", 1)[0]
    if "media_card.iconAction(" not in opds_card or "media_card.actionRow()" not in opds_card:
        problems.append("opds: open/read action row missing")
    if problems:
        return "fail", "; ".join(problems)
    return "pass", "comics/OPDS/Audiobookshelf cards, skeletons and row pitch come from media_card"


@test("Latest releases render as show cards", "Page Shell")
def test_release_cards():
    # "Latest releases" on Watching used to be a list of raw torrent rows next to a
    # grid of poster cards -- two renderers for the same shows, which is how one
    # page ends up looking like two apps. There is now ONE card (ui/media_card.zig)
    # and both surfaces call it.
    mc = _src("src/ui/media_card.zig")
    ez = _src("src/services/eztv_calendar.zig")
    ezp = _src("src/services/eztv_calendar_pure.zig")
    lib = _src("src/services/tv_library.zig")
    checks = {
        "one shared card": "pub fn render(" in mc and "pub const Card = struct" in mc,
        "library uses it": "media_card.render(" in lib,
        "releases use it": "media_card.render(" in ez,
        # One card per SHOW, not one per torrent: two releases of the same episode
        # (different groups/qualities) must not become two cards.
        "grouped by show": "pub fn groupShows(" in ezp and "pure.groupShows(" in ez,
        # The feed carries no artwork and no tmdb id, so each show is resolved.
        "artwork resolved": ("pub fn firstTvResult(" in ezp
                            and "pure.firstTvResult(" in ez
                            and "/3/search/tv?query=" in ez),
        # A stray & or # in a show name would truncate the query.
        "query encoded": "pub fn encodeQuery(" in ezp and "pure.encodeQuery(" in ez,
        # Poster slots keyed by show, never by list position -- the card list is
        # rebuilt every 15 min and a detached poster worker holds a slot pointer.
        "poster slots keyed by show": "fn posterFor(show: []const u8)" in ez,
        # The show-name parse reuses the tested SxxEyy filename parser.
        "reuses the tested name parser": "subs.parse(title, &qbuf, buf)" in ez,
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "missing: " + ", ".join(missing)
    return "pass", "one shared poster card; releases grouped per show + artwork resolved"


@test("Live TV, radio and search gallery cards use the shared media card", "Page Shell")
def test_catalog_cards_media_card_c():
    # These grids each carried their own card box + hard-coded footer height
    # (46 for Live TV/radio, "art + 4 body lines + 64" for search shelves), so
    # the virtualized row pitch drifted from the drawn card whenever fonts
    # changed. Card, skeleton and spacer now all take media_card numbers.
    iptv = _src("src/services/iptv.zig")
    radio = _src("src/services/radio.zig")
    search = _src("src/services/search.zig")
    gallery = _src("src/ui/search_gallery_pure.zig")
    exceptions = _src("docs/architecture-exceptions.json")
    iptv_card = _between(iptv, "fn renderCard(", "fn renderResults(")
    radio_card = _between(radio, "fn renderCard(", "fn renderResults(")
    search_card = _between(search, "fn renderGalleryCard(", "fn renderGalleryHero(")
    checks = {
        "iptv widescreen media card": "media_card.begin(@src(), .{ .id = i, .width = card_w, .aspect = .wide, .footer = CARD_FOOTER })" in iptv_card,
        "iptv logo through media_card.art": "media_card.art(if (matches) slot.tex else null," in iptv and "else renderLogo(i, ch)" in iptv_card,
        "iptv visible preview on shared cover": "dvui.clipGet().intersect(cover)" in iptv_card and "preview.visible(ch, substantial)" in iptv_card and "media_card.art(texture," in iptv_card,
        "iptv cover + title play": "if (open_cover or open_title) playRecord(snapshot)" in iptv_card,
        "iptv favourite star kept": "media_card.iconAction(@src(), icons.tvg.lucide.star" in iptv_card and "iptv_store.toggleFavorite(ch)" in iptv_card,
        "iptv health dot kept": "renderHealthDot(i, health)" in iptv_card and "maybeProbe(url)" in iptv,
        "iptv pitch from media_card": "media_card.rowPitch(card_w, .wide, CARD_FOOTER)" in iptv and "CARD_FOOTER_H" not in iptv,
        "iptv skeleton matches card": "media_card.skeletonGrid(@src(), 58000, cols, card_w, .wide, CARD_FOOTER, 3)" in iptv,
        "radio square media card": "media_card.begin(@src(), .{ .id = i, .width = card_w, .aspect = .square, .footer = CARD_FOOTER })" in radio_card,
        "radio logo through media_card.art": "media_card.art(visible_texture," in radio,
        "radio health dot kept": "renderHealthDot(i, s)" in radio_card and "link_health.probe(RADIO_KIND" in radio,
        "radio pitch from media_card": "media_card.rowPitch(card_w, .square, CARD_FOOTER)" in radio and "CARD_FOOTER_H" not in radio
            and "media_card.footerHeight(CARD_FOOTER)" in radio,
        "search card on media card": "media_card.begin(@src()" in search_card and ".focused = gallery_selection == group.identity" in search_card,
        "search card keeps Details + context menu": '"Details"' in search_card and "renderSearchResultContext(key" in search_card,
        "search footer from tested policy": "gallery_layout.cardFooter(" in search_card and "pub fn cardFooter(phone: bool)" in gallery,
        "search rail pitch from media_card": "media_card.pure.rowPitch(art.h, media_card.footerHeight(gallery_layout.cardFooter(" in search
            and "shelfHeight" not in search and "shelfHeight" not in gallery,
        "boundary edges recorded": all(f'"src/services/{name}.zig -> ../ui/media_card.zig"' in exceptions for name in ("iptv", "radio", "search")),
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "missing: " + ", ".join(missing)
    return "pass", "Live TV, radio and search gallery cards share media_card geometry"


@test("C toggles subtitles (not the comic viewer)", "Page Shell")
def test_c_toggles_subs():
    # C used to force the active player into the comic viewer, which blanked the
    # picture mid-video. That was a manual override of a decision the app already
    # makes for itself: browser.loadContent routes comic/image URLs to the comic
    # viewer via the unit-tested browser_pure.routeContent, and the Plugins page
    # sets it too -- so nothing is orphaned by taking the key.
    inp = _src("src/ui/input.zig")
    st = _src("src/ui/settings.zig")
    checks = {
        "C toggles subtitle visibility": '"cycle sub-visibility"' in inp,
        "C no longer hijacks the provider": "provider = .comic_viewer" not in inp,
        # Distinct from V / J, which CYCLE the track. Toggling visibility and
        # cycling tracks are different actions and both must survive.
        "V/J still cycle the track": inp.count('"cycle sub"') >= 2,
        # The Settings shortcut list must not lie about what the key does.
        "help text updated": ('"Toggle Subtitles On/Off"' in st
                              and '"Switch Cell to Comic"' not in st),
        # The comic viewer is still reachable the way it actually should be.
        "comic viewer still routed by URL": "comic_viewer" in _src("src/services/browser_pure.zig"),
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "missing: " + ", ".join(missing)
    return "pass", "C toggles sub-visibility; comic viewer still auto-routed by URL"


@test("Donate remains reachable without nav clutter", "Page Shell")
def test_nav_donate_button():
    # The button itself is dvui draw code (GUI-only, not unit-testable), so this
    # pins the wiring instead: one URL constant, the chip lives in header.zig,
    # the shell calls it, it reuses the existing openExternal launcher (no second
    # process-spawn helper), and the omnibox gave up width to make room for it.
    hdr = _src("src/ui/header.zig")
    shell = _src("src/ui/shell.zig")
    settings = _src("src/ui/settings.zig")
    checks = {
        "single URL constant": hdr.count("pub const DONATE_URL") == 1,
        "reachable in More": 'menuItemLabel(@src(), "Donate"' in shell,
        "reuses openExternal": ("pub fn openExternal" in settings
                                and 'openExternal(DONATE_URL)' in hdr),
        # A donate chip that spawns its own child process = duplicated launcher.
        "no second launcher": "Child.init(" not in hdr,
        # The single input flexes within the same row at every width tier.
        "omnibox responsive": "omnibox(narrow);" in shell and "omnibox(true);" not in shell
            and "var search_row" not in shell and "if (!compact) omnibox" not in shell,
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "donate button wiring incomplete: " + ", ".join(missing)
    return "pass", "Donate stays one action away in More; primary nav stays uncluttered"


@test("EZTV Release Calendar (neutral + live)", "Page Shell")
def test_eztv_calendar():
    # The section is dvui draw code + a detached worker (GUI/thread-only), so
    # this pins the two things that can silently rot: the NEUTRALITY contract
    # (no endpoint may be hardcoded in the binary — it must come from the
    # installed eztv source plugin, else the module stays inert) and the LIVE
    # refresh contract (periodic re-fetch, countdown recomputed per frame).
    svc = _src("src/services/eztv_calendar.zig")
    pur = _src("src/services/eztv_calendar_pure.zig")
    build = _src("build.zig")
    if not svc or not pur:
        return "fail", "eztv_calendar.zig / eztv_calendar_pure.zig missing"

    manifest_path = os.path.join(PROJECT_DIR, "data", "plugins-manifest.json")
    eztv = {}
    if os.path.exists(manifest_path):
        with open(manifest_path) as f:
            for p in json.load(f).get("plugins", []):
                if p.get("id") == "eztv":
                    eztv = p.get("endpoints", {})

    # The endpoints live in the manifest, never in src/. Scan BOTH new files for
    # any hardcoded eztv host (the whole point of source_config gating).
    hardcoded = [h for h in ("eztvx.to", "eztv.re", "eztv.ag", "eztv.it")
                 if h in svc or h in pur]

    checks = {
        # ── Neutrality ──
        "manifest declares calendar":  eztv.get("calendar", "").startswith("http"),
        "manifest declares countdown": eztv.get("countdown", "").startswith("http"),
        "manifest declares api":       eztv.get("api", "").startswith("http"),
        "no hardcoded eztv host in src": not hardcoded,
        "gated on installed plugin":   'source_config.has("eztv")' in svc,
        "endpoints read from plugin":  'source_config.get("eztv", field)' in svc,
        # Inert = render nothing: renderSection bails before drawing anything.
        "renders nothing when inert":  svc.count("if (!source_config.has(\"eztv\")) return;") >= 1,

        # ── The two-call mount contract the Watching page uses ──
        "pub fn refreshTick":          "pub fn refreshTick() void" in svc,
        "pub fn renderSection":        "pub fn renderSection() void" in svc,

        # ── Live, not once-per-session ──
        "named refresh interval":      "pub const REFRESH_INTERVAL_MS" in svc,
        # Gated on an explicit DEADLINE, not `last_fetch + INTERVAL`. eztv drops
        # TLS connections intermittently on DPI-throttled links; stamping the
        # full interval on a dead fetch blanked the section for 15 minutes after
        # a single reset. A failure now backs off seconds and doubles.
        "deadline-gated refetch":      "if (now < next_fetch_ms.load(.acquire)) return;" in svc,
        # The rail's whole failure mode is ISP DPI resetting the eztv TLS
        # connection. It built its curl argv by hand and never consulted
        # proxyArgs(), so turning the bypass setting on changed nothing here.
        # Measured on a DPI-throttled link: 9/15 direct vs 15/15 through the
        # sidecar.
        "honours the dpi bypass":      ("reliable_fetch.zig" in svc
                                        and "use_dpi_proxy = false" not in svc),
        "failure backs off":           ("fn armNext(ok: bool)" in svc
                                        and "pure.nextDelayMs(streak, RETRY_BASE_MS, REFRESH_INTERVAL_MS)" in svc
                                        and "defer armNext(ok);" in svc),
        "clock via io_global":         "io.milliTimestamp()" in svc,
        "no std.time":                 "std.time." not in svc,
        # A countdown baked at fetch time freezes on screen. It must be derived
        # from the stored epoch at the RENDER site, every frame. (Asserted on the
        # behaviour -- `now_s` fed in at render, from a stored epoch -- not on the
        # loop variable's name, which was `r` when releases were rows and is `cd`
        # now that they're cards.)
        "countdown per frame":         ("pure.releaseLabel(now_s," in svc
                                        and "released_epoch" in svc
                                        and "const now_s = io.timestamp();" in svc),

        # ── Threading / memory ──
        "busy guard":                  "loading.load(.acquire)" in svc and "loading.store(true, .release)" in svc,
        "managed worker":              "spawnLegacy(" in svc and "release(" in svc,
        "big body on the heap":        "alloc.alloc(u8, BODY_CAP)" in svc and "defer alloc.free(body)" in svc,
        "publish count last":          "front.store(back, .release); // publish LAST" in svc,
        # The invalid-free trap: alloc(cap) then returning buf[0..n] is an
        # invalid free under the global DebugAllocator. The parser sidesteps it
        # entirely by writing into a caller-owned slice and touching no
        # allocator at all (so there is no buffer to mis-size).
        "parser allocates nothing":    not any(t in pur for t in
                                               ("alloc.zig", "allocator", ".alloc(", "realloc")),
        "parser fills caller buffer":  "pub fn parseFeed(body: []const u8, out: []Release) usize" in pur,
        # std.http SEGVs on some ISP TLS resets (tmdb_api.zig:275) — the fetch
        # must shell out to curl through the io_global child wrapper.
        "curl via reliable-fetch":     ("reliable_fetch.zig" in svc and "std.http.Client" not in svc),

        # ── Pure logic is tested and production routes through it ──
        # sizeLabel was dropped with the row layout -- a poster card has no place
        # for a file size, and a tested pure fn that nothing ships is dead weight.
        # groupShows/firstTvResult/encodeQuery are what the card path needs.
        "pure fns used in prod":       all(f in svc for f in ("pure.buildPageUrl", "pure.parseFeed",
                                                              "pure.releaseLabel", "pure.episodeTag",
                                                              "pure.groupShows", "pure.firstTvResult",
                                                              "pure.encodeQuery", "pure.threeDayWindow",
                                                              "pure.dayIndexOf", "pure.weekdayName",
                                                              "pure.morePages")),
        "pure module has tests":       pur.count('test "') >= 5,
        "registered in build.zig":     "src/services/eztv_calendar_pure.zig" in build,
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "eztv calendar contract broken: " + ", ".join(missing[:4])
    return "pass", "neutral (source_config-gated), 15-min refresh, per-frame countdown"


@test("EZTV calendar buckets into Yesterday/Today/Tomorrow", "Page Shell")
def test_eztv_three_day_calendar():
    # The Watching page's EZTV section is a 3-day release calendar (Yesterday /
    # Today / Tomorrow), each day headed by its weekday name — "Today
    # (Wednesday)". The day-window / bucket / weekday math is pure + unit-tested;
    # this pins that the render routes through those helpers (tested logic IS the
    # shipped logic) and that all three day rails are present.
    svc = _src("src/services/eztv_calendar.zig")
    pur = _src("src/services/eztv_calendar_pure.zig")
    if not svc or not pur:
        return "fail", "eztv_calendar.zig / eztv_calendar_pure.zig missing"
    checks = {
        # Pure window / bucket / weekday helpers exist.
        "pure threeDayWindow":   "pub fn threeDayWindow(" in pur,
        "pure dayIndexOf":       "pub fn dayIndexOf(" in pur,
        "pure weekdayName":      "pub fn weekdayName(" in pur,
        "pure weekdayMon0":      "pub fn weekdayMon0(" in pur,
        # Render routes through the pure helpers (no second hand-rolled math).
        "render uses window":    "pure.threeDayWindow(" in svc,
        "render buckets":        "pure.dayIndexOf(" in svc,
        "render names weekday":  "pure.weekdayName(" in svc and "pure.weekdayMon0(" in svc,
        # All three day rails are present.
        "three day labels":      all(s in svc for s in ('"Yesterday"', '"Today"', '"Tomorrow"')),
        # Local-day boundaries need the tz offset (SQLite localtime; Zig 0.16
        # std.time is UTC-only).
        "tz-aware day bounds":   "localTzOffset()" in svc and "localtime" in svc,
        # A quiet day still shows its header — the 3-day structure is stable and
        # never silently collapses.
        "empty day placeholder": '"No releases"' in svc,
        # The window math is unit-tested on the pure side.
        "window math tested":    'test "threeDayWindow' in pur and 'test "dayIndexOf' in pur,
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "3-day calendar wiring broken: " + ", ".join(missing[:4])
    return "pass", "Yesterday/Today/Tomorrow rails, tz-aware bucketing via tested pure fns"

@test("Restart restores UI position (page, search, Settings, TV detail, scroll)", "Page Shell")
def test_ui_restore_wiring():
    result = subprocess.run([sys.executable, os.path.join(PROJECT_DIR, "scripts", "zig-test.py"), "src/core/ui_restore_pure.zig"],
                            cwd=PROJECT_DIR, capture_output=True, text=True, timeout=180)
    if result.returncode:
        return "fail", result.stderr[-1500:]
    glue = _src("src/ui/ui_restore.zig")
    scroll = _src("src/core/ui_restore_scroll.zig")
    main = _src("src/main.zig")
    deinit = main.split("pub fn appDeinit() void {", 1)[1]
    dev = _src("dev.sh")
    checks = {
        "pure test registered": "src/core/ui_restore_pure.zig" in _src("build.zig"),
        "glue routes through pure decode/plan/encode": all(f"pure.{fn}(" in glue for fn in ("decode", "plan", "encode", "shouldPersist"))
            and "pure.scrollStep(" in scroll,
        "restores once after config load": "config_loaded.load(.acquire)" in glue and "restore_done" in glue,
        "frame tick wired (launch target blocks restore)": "ui_restore.zig\").tick(cli_arg_count > 0)" in main,
        "captured before the worker drain": "captureOnQuit()" in deinit
            and deinit.index("captureOnQuit()") < deinit.index("beginShutdownAndDrain"),
        "incognito never persists": "incognito_mode" in glue,
        "scroll state stays out of the UI layer": "@import(\"dvui\")" not in scroll and "/ui/" not in scroll,
        "search results scroll hooked": "hook(.search_results, result_scroll." in _src("src/services/search.zig"),
        "TMDB gallery + episode scroll hooked": all(h in _src("src/services/tmdb.zig") for h in (
            "hook(.tmdb_gallery, gallery_si.", "hook(.tv_episodes, tv_episode_si.")),
        "dev.sh marks dev reloads": "export OPAL_DEV_RELOAD=1" in dev and "OPAL_DEV_RELOAD" in glue,
        "dev.sh incremental with fallback": "-fincremental" in dev and "is_source_error" in dev and "--no-incremental" in dev
            and '-- bash -c "$WATCH_BUILD && exec' in dev,
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "UI restore wiring broken: " + ", ".join(missing)
    return "pass", "pure policy tests + capture/restore/scroll hooks + dev.sh reload/incremental wiring"


@test("dev.sh debounce never reads the watcher pipe", "Page Shell")
def test_dev_debounce_returns():
    # REGRESSION: macOS /bin/bash 3.2 brace-expanded `{printf "%.3f", …}` inside
    # debounce's double-quoted $(awk "…"); awk got a non-BEGIN program, read
    # stdin (the fswatch pipe) and blocked, so ./dev.sh never rebuilt after the
    # first change. Run the shipped lines under /bin/bash with a stdin that
    # never closes: debounce must return on its own.
    import shutil
    dev = _src("dev.sh")
    lines = [l for l in dev.splitlines() if l.startswith(("DEBOUNCE_S=", "debounce()"))]
    if len(lines) != 2:
        return "fail", "dev.sh no longer defines DEBOUNCE_S + debounce() at top level"
    bash = "/bin/bash" if os.path.exists("/bin/bash") else shutil.which("bash")
    script = "DEBOUNCE_MS=150\n" + "\n".join(lines) + "\ndebounce\necho DEBOUNCED $DEBOUNCE_S\n"
    # stdin is a pipe we keep open, exactly like the fswatch pipe.
    proc = subprocess.Popen([bash, "-c", script], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, text=True)
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        return "fail", "debounce blocked reading an open stdin pipe"
    finally:
        proc.stdin.close()
    out = proc.stdout.read()
    proc.stdout.close()
    if "DEBOUNCED 0.150" not in out:
        return "fail", f"unexpected debounce output: {out!r}"
    return "pass", f"{bash} debounce returns in 0.15s with the watcher pipe still open"


@test("Phone browse grids and Settings route through the tested phone policy", "Page Shell")
def test_phone_browse_and_settings_policy():
    # iPhone regression: every browse grid used desktop column math (one giant
    # poster/logo per row) and Settings showed a second icon rail. The decisions
    # live in browse_layout_pure.zig / settings_phone_pure.zig (unit-tested);
    # this keeps the GUI code routed through them.
    layout = _src("src/ui/browse_layout_pure.zig")
    card = _src("src/ui/media_card.zig")
    card_pure = _src("src/ui/media_card_pure.zig")
    phone_pure = _src("src/ui/settings_phone_pure.zig")
    phone_ui = _src("src/ui/settings/phone.zig")
    settings_entry = open(os.path.join(PROJECT_DIR, "src/ui/settings.zig"), encoding="utf-8").read()
    checks = {
        "pure regressions": 'test "regression: phone movie grid is not one giant poster per row"' in layout
            and 'test "regression: phone radio and catalog grids are not one giant square per row"' in layout
            and 'test "regression: phone settings has no second section rail"' in phone_pure,
        "touch targets": "pub const TOUCH_TARGET: f32 = 44" in card_pure
            and "pure.actionPad(phone())" in card and "MIN_TOUCH" in card,
        "desktop untouched at comptime": "if (comptime !mobile) return false;" in card
            and "if (comptime !mobile) return false;" in phone_ui,
        "movies routed": "layout.posterGallery(" in _src("src/services/tmdb.zig")
            and "media_card.cardFooter(POSTER_FOOTER)" in _src("src/services/tmdb.zig"),
        "radio routed": "media_card.gridColumns(.square, avail_w, CARD_TARGET_W" in _src("src/services/radio.zig"),
        "live tv routed": "media_card.gridColumns(.wide, avail_w, CARD_TARGET_W" in _src("src/services/iptv.zig"),
        "youtube routed": "media_card.videoColumns(" in _src("src/services/youtube.zig"),
        "settings single pane": "phone_settings.active(region_w)" in settings_entry
            and "pure.frame(nav, fresh" in phone_ui and "pure.ROW_H" in phone_ui,
    }
    bad = [name for name, ok in checks.items() if not ok]
    return ("fail", ", ".join(bad)) if bad else ("pass", "phone grids, 44pt card actions and single-pane Settings use the tested policy")
