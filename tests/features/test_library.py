"""Unified library read-model (library_items) — cross-vertical Continue/Favorites.

Every vertical writes progress/favorites into ONE denormalized table so the home
surface + a future device sync read one place instead of ~7 schemas. Pure logic
(percent/continue bands) is tested; the store wires the DB; watch_history mirrors
into it.

See tests/features/harness.py for the shared @test decorator."""
from .harness import *  # noqa: F401,F403


@test("Unified library read-model", "Storage")
def test_library():
    pure = _src("src/services/library_pure.zig")
    store = _src("src/services/library_store.zig")
    dbz = _src("src/core/db.zig")
    wh = _src("src/player/watch_history.zig")
    build = _src("build.zig")

    checks = {
        "table present": "CREATE TABLE IF NOT EXISTS library_items" in dbz,
        "table index": "idx_library_updated" in dbz,
        "pure record": "pub const LibraryItem = struct" in pure,
        "pure percent/continue": "pub fn percentOf" in pure and "pub fn isContinue" in pure,
        "store upsert progress": "pub fn upsertProgress" in store,
        "store set favorite": "pub fn setFavorite" in store,
        "store loaders": "pub fn loadContinue" in store and "pub fn loadFavorites" in store,
        # Progress upsert uses ON CONFLICT (so it preserves is_favorite, not REPLACE).
        "upsert preserves via ON CONFLICT": "ON CONFLICT(kind,item_id) DO UPDATE" in store,
        # watch_history mirrors playback progress into the read-model.
        "watch_history mirrors": "library_store" in wh and ("upsertProgress(" in wh or "upsertWatchProgress(" in wh),
        "pure test registered": 'b.path("src/services/library_pure.zig")' in build,
    }
    missing = [k for k, ok in checks.items() if not ok]
    if missing:
        return "fail", "library read-model incomplete: " + ", ".join(missing)
    return "pass", "library_items read-model: table + pure + store (continue/favorites) + watch_history mirror"


@test("Library artwork for played files/links", "Storage")
def test_library_artwork():
    """Rows mirrored from local files/magnets/links get a clean title, an
    episode label and (off-thread, keyless Cinemeta) a poster. The parser is a
    tested pure module and the shipped code routes through it."""
    wh = _src("src/player/watch_history.zig")
    store = _src("src/services/library_store.zig")
    art = _src("src/services/library_art.zig")
    rel = _src("src/services/release_name_pure.zig")
    build = _src("build.zig")

    checks = {
        "pure parser registered": 'b.path("src/services/release_name_pure.zig")' in build,
        "parser has tests": rel.count('test "') >= 8,
        # watch_history parses before mirroring and never writes an empty poster over art.
        "mirror parses name": "release.parseBest(" in wh and "release.episodeLabel(" in wh,
        "mirror keeps artwork": "upsertWatchProgress(" in wh and "pub fn upsertWatchProgress" in store
        and "VALUES('watch',?1,?2,''," in store,
        "progress tick keeps enriched title": "CASE WHEN poster!='' AND title!='' THEN title" in store,
        # Narrow writer that bumps the rail version.
        "applyArtwork narrow update": "pub fn applyArtwork" in store
        and "WHERE kind=?1 AND item_id=?2 AND poster='' AND deleted=0" in store,
        "applyArtwork bumps rails": "markDirty();\n    return true;" in store,
        # Worker: kicked per new item + startup backfill, bounded, cached, off-thread.
        "kicked on new item": "library_art.zig\").noteItem(" in wh,
        "startup backfill": "library_art.zig\").kick()" in wh,
        "off-thread single worker": "workers.spawn(run" in art and "busy.cmpxchgStrong" in art,
        "bounded batch": "ROWS_PER_RUN" in art and "LOOKUPS_PER_RUN" in art,
        "negative cache": "library_art_cache" in art and "library_art_tried" in art,
        "network backoff": "FAIL_BACKOFF_MS" in art,
        # Privacy: only the parsed title is searched, behind the release gate.
        "privacy gate": "pure.lookupAllowed(" in art,
        "searches parsed title only": "http.urlEncode(title" in art and "row.idText()" not in art.split("fn lookup(")[1],
        "catalog id preferred": "resolveCatalog(" in art and "catalog_tmdb_id" in art,
        "routes through pure matcher": "pure.pickMatch(" in art and "pure.cacheKey(" in art,
    }
    missing = [k for k, ok in checks.items() if not ok]
    if missing:
        return "fail", "library artwork incomplete: " + ", ".join(missing)
    return "pass", "watch rows: parsed title/label + background Cinemeta artwork (gated, cached, bounded)"


@test("Library producers span the verticals", "Storage")
def test_library_producers():
    """Each vertical mirrors its OWN progress/favorite store into library_items,
    and home.zig can actually reopen every kind it writes. A row nothing can
    resume is worse than no row, so producer + dispatch are checked together."""
    home = _src("src/ui/home.zig")
    novels = _src("src/services/novels.zig")
    novels_pure = _src("src/services/novels_pure.zig")
    anime = _src("src/services/anime.zig")
    abs_ = _src("src/services/audiobookshelf.zig")
    iptv = _src("src/services/iptv_store.zig")
    comics = _src("src/services/comics.zig")
    podcasts = _src("src/services/podcasts.zig")

    # kind -> (producer source, the call that writes it)
    producers = {
        "iptv": iptv.count('setFavorite("iptv"') > 0,
        "novels": 'upsertProgress(\n        "novels"' in novels or '"novels",' in novels,
        "anime": '"anime",' in anime and "library_store" in anime,
        "audiobook": '"audiobook",' in abs_ and "library_store" in abs_,
        "comics": '"comics",' in comics and "library_store" in comics,
        "podcast": '"podcast",' in podcasts and "library_store" in podcasts,
    }

    checks = {f"producer: {k}": ok for k, ok in producers.items()}
    # Producers must go through library_store, not raw SQL.
    checks["novels via library_store"] = "library_store" in novels
    # Novel deep links are a tested pure format (no ad-hoc string surgery).
    checks["novel deep link pure"] = (
        "pub fn formatDeepLink" in novels_pure and "pub fn parseDeepLink" in novels_pure
    )
    checks["novel deep link routed"] = "pub fn openDeepLink" in novels
    # Anime resumes by MAL id through the existing jump path.
    checks["anime jump path"] = "pub fn jumpToAnime" in anime
    # home.zig's kind dispatch handles every producer kind above.
    for kind in producers:
        checks[f"resume dispatch: {kind}"] = (
            "switch (library_pure.parseKind(kind))" in home and f'.{kind}' in home
        )
    checks["dispatch calls novel opener"] = "openDeepLink(link)" in home
    checks["dispatch calls anime jump"] = "jumpToAnime(link)" in home
    # Comics + podcasts route through their own tested deep-link openers, not
    # the generic resumePlayback fallback (which would land in the web browser).
    checks["dispatch calls comic opener"] = "services/comics.zig" in home
    checks["dispatch calls podcast opener"] = "services/podcasts.zig" in home

    missing = [k for k, ok in checks.items() if not ok]
    if missing:
        return "fail", "library producers incomplete: " + ", ".join(missing)
    return "pass", "producers wired: watch, iptv, novels, anime, audiobook, comics, podcast"


@test("Watching: items can be removed, without losing progress", "Library")
def test_watching_remove():
    """The Watching page had no way to drop anything from it.

    Its rows come from three different stores, so "remove" is a different call
    per kind — and the important property is that none of them destroys watch
    progress:

      tv     tvSetTracked(id, false)   — tvGetShows filters `tracked <> 0`
      anime  animeRemoveContinue(mal)  — deletes ONLY the continue row
      movie  watch_history.remove(idx) — drops that history entry

    Per-episode watched flags live in their own tables and are deliberately left
    alone, so removing a show and re-adding it later does not silently reset how
    far the user had got. That is the whole reason anime gets its own narrow
    delete instead of clearing its watched table too.
    """
    lib = _src("src/services/tv_library.zig")
    card = _src("src/ui/media_card.zig")
    dbz = _src("src/core/db.zig")

    checks = {
        "card exposes remove": "remove }" in card or "remove," in card.split("pub const Click")[1][:80],
        "remove is opt-in": "removable: bool = false" in card,
        "watching opts in": ".removable = true" in lib,
        "dispatch exists": "fn removeRow(" in lib,
        "tv un-tracks": "db.tvSetTracked(r.tmdb_id, false)" in lib,
        "anime drops continue row": "db.animeRemoveContinue(mal)" in lib,
        "movie drops history entry": "removeByNameUi(r.idSlice())" in lib,
        "anime delete added": "pub fn animeRemoveContinue(" in dbz,
        # Narrow on purpose: only the continue row, never the watched flags.
        "anime delete is narrow": "DELETE FROM anime_continue WHERE mal_id = ?" in dbz,
        "progress preserved deliberately": "watched flags" in dbz or "watched flags" in lib,
        # The snapshot is cached; without invalidating it the card lingers.
        "snapshot invalidated": "library_dirty.store(true, .release)" in lib,
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "watching remove incomplete: " + ", ".join(missing)

    if "hist_idx" in lib:
        return "fail", "movie actions still depend on a transient history index"
    return "pass", ("all three kinds removable from Watching; watched flags "
                    "preserved so re-adding does not reset progress")


@test("Home continue cards can be pinned or hidden safely", "Library")
def watch_items_are_removable():
    """Home uses one cross-media Continue rail. Pinning only changes its order;
    hiding only removes a card from Home and can be reversed in Settings.
    Neither action deletes progress from the source or unified library row."""
    home = _src("src/ui/home.zig")
    store = _src("src/services/library_store.zig")
    dbz = _src("src/core/db.zig")

    checks = {
        "one cross-media rail": 'renderLibraryItemsRail(items[0..n], "Continue"' in home and "renderRecentlyPlayed" not in home,
        "schema stores home state": "home_hidden INTEGER" in dbz and "home_pinned INTEGER" in dbz,
        "pin mutation is narrow": "pub fn setHomePinned" in store and "SET home_pinned" in store,
        "hide mutation is narrow": "pub fn setHomeHidden" in store and "SET home_hidden" in store,
        "hidden cards excluded": "home_hidden=0" in store,
        "pinned cards sort first": "ORDER BY home_pinned DESC" in store,
        "pin control wired": "setHomePinned(" in home and "Pin to front" in home,
        "hide control wired": "setHomeHidden(" in home and "Remove from Continue" in home,
        # Masking is opt-in: the default shows covers and titles.
        "private until hover is opt-in": "renderPrivateTitle(" in home
            and "const revealed = !(manage_continue and state.app.continue_private) or hovered" in home
            and _src("src/core/state.zig").count("continue_private: bool = false") == 1
            and '"continue_private"' in _src("src/core/config.zig")
            and "&state.app.continue_private" in _src("src/ui/settings.zig"),
        "rail sized to its cards": "const rail_h = poster_h + card_chrome" in home,
        "hidden cards restorable": "restoreHiddenContinue()" in home and "Restore hidden items" in home
            and "restoreHiddenContinue()" in _src("src/ui/settings/general.zig"),
        "no progress deletion": "DELETE FROM library_items" not in store,
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "safe Home continue controls incomplete: " + ", ".join(missing)
    return "pass", "cross-media Continue cards pin/hide/restore without deleting progress"


@test("Verified movie history removal synchronizes by catalog identity", "Library")
def movie_history_removal_sync():
    db = _src("src/core/db.zig")
    wh = _src("src/player/watch_history.zig")
    player = _src("src/player/player.zig")
    history = _src("src/services/history.zig")
    trakt = _src("src/services/trakt.zig")
    simkl = _src("src/services/simkl.zig")
    library = _src("src/services/tv_library.zig")
    remote = _src("src/services/remote_library_api.zig")
    web = _src("web/js/integrations.js")
    main = _src("src/main.zig")
    checks = {
        "catalog id persisted": "catalog_tmdb_id INTEGER" in db
            and "catalog_tmdb_id" in history and "catalog_movie_tmdb_id" in player,
        "verified identity bound": "bindCatalogMovie(history_identity, p.catalog_tmdb_id)" in player
            and "pub fn bindCatalogMovie" in wh,
        "native removal syncs": 'scrobble_bus.zig").mark(.movie(catalog_tmdb_id), false)' in wh
            and "trakt.markUnwatchedMovie(m.tmdb_id, imdb)" in _src("src/services/scrobble_sinks.zig")
            and "simkl.markUnwatchedMovie(m.tmdb_id, imdb)" in _src("src/services/scrobble_sinks.zig"),
        "trakt removal": "pub fn markUnwatchedMovie" in trakt
            and '"/sync/history/remove"' in trakt,
        "simkl removal": "pub fn markUnwatchedMovie" in simkl
            and '"/sync/history/remove"' in simkl,
        "latest state wins": 'enqueueState("trakt", operation' in trakt
            and 'enqueueState("simkl", operation' in simkl,
        "web removal is UI-thread safe": "requestRemove(item.id)" in library
            and "pub fn requestRemove" in wh and "pub fn drainUi" in wh
            and 'watch_history.zig").drainUi()' in main,
        "response acknowledges mutation": "remove_applied.load(.acquire) >= ticket" in wh,
        "web exposes movie remove": "r.kind !== 'movie' ? '<button class=\"watch-remove\"" not in web
            and '<button class="watch-remove" data-action="remove">' in web
            and "action=remove&kind=" in web,
        "full identity accepted": "var id_buf: [512]u8" in remote,
    }
    missing = [name for name, ok in checks.items() if not ok]
    if missing:
        return "fail", "movie history removal sync incomplete: " + ", ".join(missing)
    return "pass", "verified movie identity survives history persistence and drives exact provider removal"


@test("Movie favorites and personal ratings persist in the unified library", "Library")
def movie_preferences_persist():
    db = _src("src/core/db.zig")
    store = _src("src/services/library_store.zig")
    remote = _src("src/services/remote_library_api.zig")
    browser = _src("src/services/browser.zig")
    web = _src("web/js/catalog.js")
    checks = {
        "rating schema": "user_rating REAL DEFAULT -1" in db,
        "state preserves other fields": "pub fn getState" in store and "pub fn setRating" in store
            and "ON CONFLICT(kind,item_id) DO UPDATE SET user_rating" in store,
        "typed read and mutation routes": '"/library/item"' in remote
            and '"/library/item/action"' in remote and "requireMethod(stream, method, \"POST\")" in remote,
        "bounded half-step validation": "rating must be a half-step from 0 to 10" in remote,
        "movie detail favorite": "renderMovieLibraryActions" in web and "☆ Favorite" in web,
        "movie detail rating": "personalRatingOptions" in web and "Rated ${rating.value} / 10" in web,
        "mutations use POST helper": "apiMutation('/library/item/action?kind=movie" in web,
        "favorite can reopen": "opal://search/{s}" in remote and '"opal://search/"' in browser
            and "submitQuery(query)" in browser,
    }
    missing = [name for name, ok in checks.items() if not ok]
    if missing:
        return "fail", "movie preference persistence incomplete: " + ", ".join(missing)
    return "pass", "movie favorites and half-step ratings survive restart under stable TMDB identity"


@test("Local library is indexed, correctable, and duplicate-aware", "Library")
def local_library_index():
    db = _src("src/core/db.zig")
    service = _src("src/services/local_library.zig")
    resolver = _src("src/services/resolver.zig")
    main = _src("src/main.zig")
    remote = _src("src/services/remote_local_library_api.zig")
    page = _src("web/index.html")
    web = _src("web/js/integrations.js")
    native = _src("src/ui/local_library_ui.zig")
    watching = _src("src/services/tv_library.zig")
    checks = {
        "durable indexed schema": "CREATE TABLE IF NOT EXISTS local_media" in db
            and "idx_local_media_fingerprint" in db
            and "CREATE TABLE IF NOT EXISTS local_library_roots" in db,
        "bounded recursive scan": "MAX_FILES" in service and "MAX_DEPTH" in service
            and "never follow symlinks" in service,
        "sampled content identity": "readPositionalAll" in service and "first and last" not in service
            and "contentFingerprint" in service,
        "stale rows retired": "scan_token<>?2" in service,
        "offline roots preserved": "if (!rootAvailable(root_path)) continue" in service,
        "managed roots": all(marker in service for marker in (
            "pub fn addRoot", "pub fn listRoots", "pub fn removeRoot",
        )),
        "search avoids filesystem walk": 'library.search(q[0..qlen], false' in resolver
            and "cwdOpenDir(save_path" not in resolver,
        "startup refresh is off-thread": 'local_library.zig").scanAsync()' in main,
        "opaque remote rows": '\\"id\\":{d}' in remote and '\\"path\\":' not in remote,
        "typed corrections": "invalid metadata correction" in remote and "pub fn correct" in service,
        "management UI": all(marker in page + web for marker in (
            'id="local-scan"', 'id="local-query"', 'id="local-duplicates"',
            'id="local-root"', 'id="local-root-add"', "data-root-remove",
            "data-local-save", "Likely duplicates only", "apiFormMutation('/local-library/action'",
        )),
        "native manager": "local_library_ui.zig" in watching and all(marker in native for marker in (
            "library.scanAsync()", "library.addRoot", "library.removeRoot", "duplicates_only",
            "library.correct(edit_id", "Search indexed files",
        )),
    }
    missing = [name for name, ok in checks.items() if not ok]
    if missing:
        return "fail", "local library lifecycle incomplete: " + ", ".join(missing)
    return "pass", "recursive local media is indexed once, searched instantly, corrected safely, and grouped by sampled identity"


@test("Search merges identified alternate renditions with playback fallback", "Library")
def semantic_result_fallbacks():
    pure = _src("src/services/resolver_dedup_pure.zig")
    resolver = _src("src/services/resolver.zig")
    player = _src("src/player/player.zig")
    checks = {
        "semantic key is pure and tested": "pub fn semanticKey" in pure
            and "pub fn sameSemantic" in pure
            and "preserves editions" in pure,
        "transport identity still wins": "dedup.sameItem(current_url, url)" in resolver,
        "merge is source and exact identity bounded": "fallbackCompatible(items[d].source, scored_item.source)" in resolver
            and "search_view.sameTypedWork(" in resolver,
        "best ranked candidate stays primary": "scored_item.score < items[d].score" in resolver
            and "relevanceBefore" in resolver,
        "runner-up retained": "scored_item.fallback_url" in resolver
            and "items[d].fallback_url_len == 0" in resolver,
        "fallback reaches player": ".fallback_url = item.fallback_url" in resolver
            and "fallback_recovery.takeOnFailure()" in player,
    }
    missing = [name for name, ok in checks.items() if not ok]
    if missing:
        return "fail", "semantic fallback pipeline incomplete: " + ", ".join(missing)
    return "pass", "identified alternate renditions preserve episode/edition identity and one playback fallback"


@test("Card action row is never clipped out of its own card", "Library")
def card_action_row_fits():
    """The Watching page's Play and Remove controls were squeezed to zero height.

    media_card pinned min == max at POSTER_H + CHROME_H, and CHROME_H was
    documented as "title + status line + (progress bar | action button)" — an
    EITHER/OR. Every Watching row asks for BOTH: a progress bar and a
    Play/Remove row. The action row was laid out past the bottom of the box and
    collapsed to nothing. Measured on the running app: the card spanned y
    207..686 and the action row 686..686. That is why the page had no visible
    way to remove a show even though removeRow() was wired and the button had a
    tooltip. With the height sized for what the card carries, the same row
    measures 690..732 inside a card of 207..732.

    The rule that keeps it fixed: the height is a FLOOR, never a ceiling. If the
    estimate is low, or a theme/font change makes a row taller, the card grows
    instead of silently swallowing a control.
    """
    mc = _src("src/ui/media_card.zig")
    ez = _src("src/services/eztv_calendar.zig")
    render = _between(mc, "pub fn render(src: std.builtin.SourceLocation", "// ── Poster ──")

    checks = {
        "height depends on the card's contents": "pub fn cardHeight(has_progress: bool, has_actions: bool)" in mc,
        "action row is budgeted": "ACTION_H" in mc and "if (has_actions) ACTION_H else 0" in mc,
        "card height is a floor": ".min_size_content = .{ .w = width, .h = h }" in render,
        "card height is not a ceiling": ".max_size_content = .{ .w = width, .h = std.math.floatMax(f32) }" in render,
        "episode cards reserve landscape artwork": "if (card.landscape) 126 else POSTER_H" in render,
        # The rail that shows these cards must not re-impose the ceiling.
        "release rail does not clamp height": "media_card.cardHeight(false, true) + 12" in ez
                                              and ".max_size_content = .{ .w = std.math.floatMax(f32), .h = std.math.floatMax(f32) }" in ez,
        # The Watching page still asks for the remove control.
        "watching cards stay removable": ".removable = true," in _src("src/services/tv_library.zig"),
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "card can still clip its action row: " + ", ".join(missing)
    return "pass", "card sizes to its contents; action/remove row cannot be clipped"


@test("Library cross-device sync wiring", "Storage")
def test_library_sync():
    """ROADMAP 6.3: GET/POST /api/library/sync + peer pull, LWW merge in a pure module."""
    pure = _src("src/services/library_sync_pure.zig")
    store = _src("src/services/library_store.zig")
    api = _src("src/services/remote_library_sync_api.zig")
    remote = _src("src/services/remote.zig")
    access = _src("src/services/access_pure.zig")
    dbz = _src("src/core/db.zig")
    build = _src("build.zig")
    apply_fn = _between(store, "pub fn applySyncRows", "\n}\n")
    checks = {
        "schema has updated_at": "updated_at INTEGER DEFAULT" in _between(dbz, "CREATE TABLE IF NOT EXISTS library_items", ")\n    );"),
        "pure merge rule": "pub fn shouldApply" in pure and "pub fn decodePayload" in pure and "pub fn encodePayload" in pure,
        "pure test registered": 'b.path("src/services/library_sync_pure.zig")' in build,
        "store routes through pure merge": "sync_pure.shouldApply(" in apply_fn,
        # Applying must keep the peer's stamp, or rows ping-pong as "newer".
        "store keeps peer updated_at": "strftime" not in apply_fn and "row.updated_at" in apply_fn,
        "store bumps version": "markDirty()" in apply_fn,
        "store seq changed-since query": "pub fn loadChangedSince" in store and "ORDER BY seq ASC" in store,
        "store tags applied rows with origin": "fn applySyncRows(rows: []const sync_pure.SyncRow, origin: []const u8)" in store
            and "setOrigin(kind, id, origin)" in apply_fn,
        "routes": '"/library/sync"' in api and '"/library/sync/pull"' in api,
        "dispatched from remote": 'remote_library_sync_api.zig").handle(' in remote,
        "auth-gated as host admin": '"/library/sync"' in access and '"/library/sync/pull"' in access,
        "pull delegates to client": 'library_sync.zig").pull(' in api,
    }
    missing = [k for k, ok in checks.items() if not ok]
    if missing:
        return "fail", "library sync incomplete: " + ", ".join(missing)
    return "pass", "library sync: pure LWW merge + GET/POST /api/library/sync + pull, host-admin gated"


@test("Library device sync: saved peer, incremental pull/push, tombstones, settings", "Storage")
def test_library_device_sync():
    """ROADMAP 6.3 client: peer config persisted, cursors per peer, push batches,
    deletes replicate as tombstones, Settings > Device sync is themed."""
    client = _src("src/services/library_sync.zig")
    pure = _src("src/services/library_sync_pure.zig")
    store = _src("src/services/library_store.zig")
    state_z = _src("src/core/state.zig")
    config = _src("src/core/config.zig")
    dbz = _src("src/core/db.zig")
    wh = _src("src/player/watch_history.zig")
    settings = _src("src/ui/settings.zig")
    main = _src("src/main.zig")
    push_fn = _between(client, "pub fn push(", "\n}\n")
    pull_fn = _between(client, "pub fn pull(", "\n}\n")
    get_fn = _between(client, "fn getPage(", "\n}\n")
    ui = _between(settings, "fn renderDeviceSyncSection", "\n}\n")
    checks = {
        "state holds N peers with own cursors": "lsync: struct" in state_z and "[lsync_pure.MAX_PEERS]lsync_pure.Peer" in state_z
            and "pull_seq: i64" in pure and "push_seq: i64" in pure and "pub const MAX_PEERS" in pure,
        "per-peer tokens are protected secrets": "setSecretKey(lsync_token_keys[i]" in config
            and all(f'"lsync_p{i}_token"' in _between(config, "fn secretBit", "\n}\n") for i in range(4)),
        "per-peer cursors persisted": all(f'"{f}"' in config for f in ("url", "cursor", "device", "pull", "push")) and "lsync_p{d}_{s}" in config,
        "v1 single peer migrates into peer 0": '"lsync_peer"' in _between(config, "fn applyLsyncKey", "\n}\n")
            and '"lsync_token"' in _between(config, "fn applyLsyncKey", "\n}\n"),
        "pull/push bypass dpi + impersonation": "getPage(" in pull_fn and get_fn.count(".use_dpi_proxy = false") == 1 and push_fn.count(".use_dpi_proxy = false") == 1
            and push_fn.count(".impersonate = false") == 1,
        "push batches via pure encoder": "sync_pure.encodeBatch(" in push_fn and "MAX_POST_ROWS" in push_fn and ".secret_post_body = batch.body" in push_fn
            and ".secret_headers" in push_fn and ".secret_headers" in get_fn,
        "one worker per peer, each with a busy guard": "std.atomic.Value(bool)" in _between(client, "const Slot = struct", "\n};\n")
            and "slot.busy.swap(true" in client and "workers.spawn(worker, .{ si, jp })" in client
            and "sync_pure.pickSlot(" in client and "[MAX_PEERS]Slot" in client,
        "parallel applies serialized in the store": "apply_mutex.lock()" in _between(store, "pub fn applySyncRows", "\n}\n")
            and "apply_mutex.lock()" in _between(store, "pub fn loadChangedSince", "\n}\n"),
        "cloned db re-rolls its device id": "bindSyncIdentity();" in dbz and "lsp.identityAction(" in dbz
            and "sync_device" in dbz and "pub fn identityAction(" in pure,
        "reroll resets peer cursors after config load": "sync_identity_rerolled.swap(false" in client
            and "sync_pure.resetCursorsAfterReroll(" in client,
        "cursor resets on peer change": "sync_pure.bindCursors(p, peer)" in client and "p.pull_seq = 0" in pure and "p.push_seq = 0" in pure,
        "outcomes routed by address": "sync_pure.findPeer(" in client and "sync_pure.applyRun(" in client,
        "seq trigger on every synced write": "library_items_seq_ins" in dbz and "library_items_seq_upd" in dbz
            and "home_hidden" not in _between(dbz, "library_items_seq_upd AFTER UPDATE OF", "ON library_items"),
        "device identity seeded": "library_sync_meta" in dbz and "randomblob(16)" in dbz,
        "pull skips own echoes + tags origin": "&from=" in client and "store.applySyncRows(rows[0..d.count], d.deviceId())" in pull_fn,
        "push skips rows from that peer": "store.loadChangedSince(at, snapshot, peer_device, rows)" in push_fn,
        "UI tick wired": 'library_sync.zig").tick()' in main,
        "tombstone column": "ADD COLUMN deleted INTEGER DEFAULT 0" in dbz,
        "tombstone on the wire + merge": "deleted: bool" in pure and "remote.deleted" in pure and '\\"deleted\\"' in pure,
        "rails hide tombstones": _between(store, "fn loadContinueUncached", "\n}\n").count("deleted=0") == 1
            and "deleted=0" in _between(store, "fn loadFavoritesUncached", "\n}\n"),
        "local writes resurrect": _between(store, "pub fn upsertProgress", "\n}\n").count("deleted=0") == 1,
        "history removal tombstones": 'removeItem("watch"' in wh and 'removeKind("watch")' in wh,
        "settings uses themed helpers": "components.actionButton(" in ui and "components.toggleRow(" in ui
            and "absField(" in ui and "dvui.button(" not in ui and "components.confirmDangerButton(" in ui,
        "settings: per-peer sync, add, remove": "lsync.syncNow(i)" in ui and "addPeer(" in ui and "removePeer(" in ui
            and "lsync.peerBusy(p)" in ui,
    }
    missing = [k for k, ok in checks.items() if not ok]
    if missing:
        return "fail", "device sync incomplete: " + ", ".join(missing)
    return "pass", "device sync: N peers in parallel with own seq cursors, clone re-roll, origin echo skip, tombstones, themed settings"


def _zig_sql_execs(src, start_marker, end_marker):
    """Statements passed to exec(...) between two markers in a Zig file —
    both single-line string literals and `\\\\` multiline literals."""
    import re
    region = src[src.index(start_marker):src.index(end_marker)]
    out = []
    for m in re.finditer(r'exec\((?:"((?:[^"\\]|\\.)*)"|\s*\n((?:\s*\\\\[^\n]*\n)+)\s*)\)', region):
        if m.group(1) is not None:
            out.append(m.group(1).encode().decode("unicode_escape"))
        else:
            out.append("\n".join(l.strip()[2:] for l in m.group(2).strip().splitlines()))
    return out


@test("Library sync triggers + echo rule behave (executed in sqlite)", "Library")
def test_library_sync_sql_executed():
    # Grep checks can't catch a broken trigger. Run the SHIPPED schema/trigger
    # SQL from db.zig and the SHIPPED echo predicate from library_store.zig.
    import re, sqlite3
    db_src = _src("src/core/db.zig")
    st_src = _src("src/services/library_store.zig")
    stmts = _zig_sql_execs(db_src, "Unified cross-vertical read-model", "bindSyncIdentity();")
    if not any("library_items_seq_upd" in s for s in stmts):
        return "fail", "could not extract the seq triggers from db.zig"
    m = re.search(r'FROM library_items WHERE seq > \?1 AND seq <= \?2 " \+\+\s*"([^"]+)"', st_src)
    if not m:
        return "fail", "could not extract loadChangedSince's echo predicate"
    echo_sql = "SELECT kind,item_id FROM library_items WHERE seq > ?1 AND seq <= ?2 " + m.group(1)
    con = sqlite3.connect(":memory:")
    for s in stmts:
        try:
            con.execute(s)
        except sqlite3.OperationalError as e:
            if "duplicate column" not in str(e):
                return "fail", f"schema SQL failed: {e}"
    seq = lambda k: con.execute("SELECT seq FROM library_items WHERE item_id=?", (k,)).fetchone()[0]
    con.execute("INSERT INTO library_items(kind,item_id,percent) VALUES('movie','a',10)")
    con.execute("INSERT INTO library_items(kind,item_id,percent) VALUES('movie','b',20)")
    a0, b0 = seq("a"), seq("b")
    checks = {"inserts get increasing seq": 0 < a0 < b0}
    con.execute("UPDATE library_items SET percent=50 WHERE item_id='a'")
    a1 = seq("a")
    checks["synced-field write bumps seq"] = a1 > b0
    con.execute("UPDATE library_items SET home_pinned=1 WHERE item_id='a'")
    checks["home layout write does not bump seq"] = seq("a") == a1
    con.execute("UPDATE library_items SET origin='peerA' WHERE item_id='a'")  # applySyncRows tag
    checks["origin tag does not re-bump seq"] = seq("a") == a1
    rows = lambda dev: {r[1] for r in con.execute(echo_sql, (0, 10**9, dev, 100))}
    checks["echo rule hides peer's own rows"] = rows("peerA") == {"b"}
    checks["other peers still get them"] = rows("peerB") == {"a", "b"} and rows("") == {"a", "b"}
    con.execute("UPDATE library_items SET percent=60 WHERE item_id='a'")
    checks["local write clears origin"] = con.execute("SELECT origin FROM library_items WHERE item_id='a'").fetchone()[0] == ""
    bad = [k for k, ok in checks.items() if not ok]
    if bad:
        return "fail", "sync SQL broken: " + ", ".join(bad)
    return "pass", f"{len(checks)} executed checks on shipped trigger + echo SQL"
