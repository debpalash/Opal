# Changelog

What changed in each release, in the terms a user would notice.

Every section here becomes the **Highlights** block of the matching GitHub
Release — `scripts/release-notes.sh` extracts it by version heading and appends
the full commit list underneath, so the notes can never drift from the tag.
Add a section and a fresh feature visual BEFORE tagging. See [the release checklist](docs/releasing.md); release validation requires a matching visual manifest.

Headings are `## vX.Y.Z — YYYY-MM-DD`, newest first. The version token must
match the tag exactly.

## Unreleased

## v0.9.9 — 2026-12-04

- **Desktop update verification.** Opal verifies downloads against the SHA-256 from the GitHub release response and uses the checksum file when that response has no digest. Verification errors identify whether the checksum, the file, or a mismatch blocked the update.
- **Find a movie and start watching from Search.** Open a movie poster to see matching sources as they arrive. Results use the movie's title and year to keep similarly named films out of the list.
- **Keep scrolling through Anime.** More titles load near the bottom, including when search falls back to AniList. If a page fails to load, you can retry it from the grid.
- **Read the title at a glance.** The loading screen shows a movie title, a show with its season and episode, or a readable filename. Playback on macOS shows the title once and strips torrent release tags.
- **Record Live TV.** Use the programme guide to schedule recordings for the channels you have set up, including daily and weekly repeats. The web companion also exposes recording controls.
- **Pick up where you left off.** Continue can resume podcast episodes whose stream links change. The desktop layout gives Home, Search, and Library more prominence, and phone controls fit better in portrait and landscape.
- **Read and browse with less interruption.** Open local CBZ comics, use spread and right-to-left reading modes, and switch to a quieter reading layout. Subtitle auto-loading checks the title before applying a match.
- **More dependable playback and downloads.** Linux defaults to software video rendering. Android also uses software decoding to avoid device freezes on open, and iOS recovers more reliably when a torrent player reaches the end of its buffered data.

## v0.9.8 — 2026-11-21

- **Faster posters and pages.** Most web requests reuse one pooled connection instead of starting curl for each; requests with a proxy configured still go through curl. Posters are downscaled to 512 px on a worker and kept in a 16 MB memory cache, so grids fill sooner and switching tabs redraws art from memory. SQLite gets a larger cache and more parallel readers. While a Jellyfin library loads, Opal checks four times a second instead of redrawing every frame.
- **Plugins run in an OS sandbox.** On macOS and Linux a content plugin can no longer read the home directory (the API token lives there). It can still read its own folder and use the network. Windows keeps the Lua sandbox only.
- **Downloads connect to the address they checked.** A download by hostname dials the public address Opal vetted, so a DNS answer that changes between the check and the connection cannot point it at a private host.

## v0.9.7 — 2026-11-21

- **Private-network fetches stay closed.** Downloads and scrapes requested through the web API need host-admin rights and refuse loopback, LAN, and link-local targets, including after a redirect. A hostname that resolves to a private address is refused. Playlist and remote-load URLs are http(s) or magnet only, and voice model downloads are checked against pinned hashes. Listening on the local network over plain HTTP warns that the session cookie travels in the clear.
- **Smoother torrent playback.** Torrent read-ahead no longer asks libtorrent for its full status while holding the player lock, so the UI stops stalling during streams.
- **One card everywhere.** Movies & TV, Home, Anime, Asian Drama, Live TV, Radio, Comics, Novels, Visual Novels, podcasts, music, Jellyfin, Plex and YouTube share the same card, so titles, scores and actions line up and footers no longer clip. Novels move to a poster grid. Home's Continue rail is tighter and shows time left; blurring it until hover is now an opt-in setting.
- **Artwork for files you play.** Local files with release-style names get a clean title, an "S2 E4" label and a poster. Only the parsed title and year are looked up, never file paths. Accented titles match plain file names, so "Shōgun" finds `Shogun.2024`.
- **Cast with AirPlay.** Apple TVs and AirPlay receivers appear beside Chromecasts in the web UI, with Pair and PIN entry for devices that need it (requires pyatv 0.14 or newer; pyatv does not run on Python 3.14 yet, and Opal says so). Chromecast scanning and Stop now work reliably.
- **Recommendations with covers.** The music "For you" rail shows album art and Home's "For You" rail shows posters.
- **Fixes.** Opal no longer reopens in fullscreen. The Podcasts country picker opens cleanly, and quitting with episodes open no longer leaks memory. Iken chapter lists load past the first 100 chapters.
- **Downloads recover cleanly.** Interrupted downloads restart from byte zero when the server does not support ranges. Transfer logs identify the failing request stage. The download API accepts magnets without a player open, and search queue requests report when an item cannot be staged.
- **More ways to search and read.** The source catalog has 191 entries across video, reading, music, and live audio. Iken readers can move between free chapters with Previous and Next.
- **Linux and Jellyfin fixes.** AppImage file associations use the persistent AppImage path. Wayland launches preserve the subprocess environment, and SQLite no longer memory-maps Opal’s database. The Arch package recipes use the installed libtorrent ABI. Jellyfin uses standard authorization headers.

## v0.9.6 — 2026-11-14

- **More dependable direct streams.** Plugins and Stremio add-ons can play long signed links with their required Referer, Origin and User-Agent headers. Resolving errors, timeouts and revoked approvals now finish with a useful message, and an older request cannot replace a newer selection.
- **Choose and recover your sources.** Source details show the provider, stream type and available quality/language. Prefer a provider for a title, control compatible automatic fallbacks, and retry or choose another source while keeping your playback position. These controls are available in the desktop app and browser companion.
- **A better browser player.** Playback speed, fullscreen, picture in picture where supported, clearer buffering feedback, keyboard controls and focus handling make listening and watching smoother. Phone controls and profile forms fit smaller screens.
- **Browsing and reading fixes.** Old Live TV searches no longer overwrite new results, refreshed controls keep working, keyless shows retain watched state, and invalid clocks no longer turn into completed progress. Continue cards show time remaining. The public WuxiaClick connector follows its updated catalog and chapter format, including accurate chapter windows across numbering gaps.
- **Build your own streaming plugin.** A runnable direct-stream example and protocol guide demonstrate search, episodes, headers and useful failures without adding provider-specific extraction to core.

- **Picture presets work on iPhone/iPad too.** The grade now uses a filter every platform ships (iOS lacks `eq`), with the same look.

## v0.9.5 — 2026-11-10

- **Picture presets and video sliders now work.** Vivid, Cinema, HDR, TV Show and the Brightness/Contrast/Saturation/Gamma sliders previously had no visible effect; they now change the picture, and a preset combines with your slider offsets instead of overwriting them.
- **Opal on Android (preview).** The Android app runs the same code as the desktop: home, movie and TV catalogs, search, torrent streaming, subtitles, downloads and settings. Playback is immersive — the app owns the status-bar area, landscape videos rotate the player to landscape and fill the screen edge to edge, and the compact control bar hides while you watch and returns with a tap. Back leaves the player, then steps back through pages. Downloads keep running in the background with a "Transfers" notification (seeding alone does not keep the phone awake). Install `Opal-0.9.5-android.apk` (arm64, Android 8.0+) by allowing installs from unknown sources. Not yet on Android: the built-in web browser (links open in your browser), the phone web UI, voice features, Jackett and Python search engines.
- **Faster torrent start.** Streams now ask for the piece that locates the video index first, then about five seconds of video, then the rest — instead of requesting 16 MB at once — so playback can begin sooner on slower swarms. This applies on every platform.
- **Phone and tablet player.** On Android (and the iPhone layout, which shares this code) the player bar is one compact full-width row, the video fills the screen under the camera cutout, a tap on the video shows or hides the controls, and menus close when you tap outside them.

## v0.9.4 — 2026-11-08

- **Opal on iPhone and iPad (preview).** The iOS app shares the desktop code: home, movie and TV catalogs, search, torrent streaming, radio, comics, downloads and settings. The layout runs edge to edge — brand and menu sit beside the Dynamic Island, the player fills the screen, and the icon rail hides while you scroll and returns when you scroll back or touch the left edge. Torrent search uses a native index because iOS cannot run the desktop's Python search engines. Install the unsigned `Opal-0.9.4-ios.ipa` with a sideloading tool that signs it with your own Apple ID; there is no App Store or TestFlight build yet.
- **More reliable torrent streaming.** Re-opening a magnet that is already downloading plays it instead of failing, the torrent you are watching moves ahead of queued downloads, and streams keep requesting their opening pieces until playback starts. A saved download folder from an older install is ignored instead of breaking downloads.
- **Better episode matching.** Smart play only picks releases from the same series, so a similar title cannot be chosen by mistake.
- **Manage Jackett inside Opal.** **Connect → Torrent indexers → Start Jackett** downloads a checksum-verified Jackett, runs it on a loopback-only port and saves the connection. Choose all public trackers or individual ones for torrent search. Local Jackett pages open in the browser with HTTPS-only enabled. Private-tracker streaming stays disabled until persistent seeding is supported.
- **Fixes.** Fullscreen comics navigation works again, and the hover sidebar lines up with the content.

## v0.9.3 — 2026-11-04

- **Update without leaving Opal.** A small corner prompt offers background downloads and a separate Restart button. Writable macOS app bundles install and reopen automatically, with checksum and bundle verification and rollback if the new app cannot launch. Updated apps reopen reliably while background services start. Automatic checks can be turned off in Settings → About; other platforms use their installer or package manager.
- **Browse directly inside Opal on macOS.** A native browser replaces the remote-view path, with an aligned address bar, up to 32 tabs, tab pinning, and Command-W closing the tab while keeping Opal open. Browser now sits below Home; pairing and shared streams live beside the extension controls.
- **A useful new-tab page.** Search, bookmarks, favicon cards for recents, connection controls, and session privacy measurements appear in the app's theme. Private browsing hides regular history.
- **Browser extensions and connection controls.** Install the verified uBlock Origin Lite package or compatible WebExtensions, pin their icons, and open native popups. Canvas protection, Tor, and a verified pool of saved proxies are available in browser settings. Extensions require macOS 15.4 or later.
- **Continue YouTube playback in Opal.** A Play in Opal button carries the page's position, speed, volume, mute and pause state. Captured requests retain their browser headers and connection route, with contextual extraction when capture is unavailable.
- **Read comics discovered on the web.** Recognized comic pages offer Read in Opal. Series, year and issue signals search configured sources, open confident matches with chapter navigation, and keep ambiguous editions selectable. More western comic sources and a compact reader toolbar improve browsing.
- **Better playback and desktop wallpapers.** Restore YouTube quality controls, clear stale lyrics when switching media, and apply macOS live wallpapers on the desktop layer. Video wallpaper discovery and gallery interactions are improved.
- **Smoother navigation and typing.** Sidebar hover overlays content, ordinary website addresses stay in the browser, webpage typing no longer duplicates characters, and browser tab/layout work is reduced to avoid UI stalls.

## v0.9.2 — 2026-11-04 (unpublished)

Release candidate replaced by v0.9.3 after a real-bundle restart test exposed a startup race.

## v0.9.1 — 2026-11-02

- **More reliable audio output recovery.** Recover playback when an output device disconnects or a forced device refuses to open, while preserving each player's audio-disable preference.
- **Quicker closing.** Cancel catalog retry waits during shutdown and hide the window promptly when quitting.
- **Clearer audio switching.** A compact output-device prompt follows the app theme and keeps playback paused until you resume.
- **Cleaner rendering.** Toasts overlay the page correctly without triggering a red diagnostic border, including at larger UI scales.
- **Streaming and media robustness.** Size the startup buffer from the file's bitrate and handle malformed AVI/MP4 metadata more safely.
- **Updated native toolkit.** Move to Zig 0.17 and DVUI 0.6-dev, with verified desktop UI, playback and packaging checks on macOS, Windows and Linux. Building from source now requires Zig 0.17.x.

## v0.9.0 — 2026-10-29

- **Wallpapers in Opal.** Browse Wallhaven and configured gallery-dl sources with infinite scrolling, open full-resolution images in a gallery, navigate with the keyboard, and hide the thumbnail strip for more viewing space.
- **Wallpaper previews and desktop controls.** Preview looping videos and GIFs, download originals, and apply wallpapers with Fill/Fit controls. Live desktop playback uses mpv or mpvpaper and runs while Opal is open. Windows/Linux desktop application still needs on-device verification; GNOME/KDE Wayland animation is not supported.
- **More useful media browsing.** Expanded anime sources and source ranking, improved episode artwork, country filters for live TV, radio and podcasts, YouTube podcast discovery, and a combined music view with duplicate handling.
- **Better artwork and library controls.** Improved YouTube thumbnail handling and card presentation, episode header artwork, and removal controls for Continue items.
- **Cleaner pages and shared components.** Refined Connect, Web, RSS, Sources and Settings, compact source controls, service logos, shared card surfaces and country selectors.
- **Loading and reliability fixes.** Updated provider parsing, source catalog handling, HTTP processing and asynchronous publication, with regression coverage for browsing and native layouts.

## v0.8.9 — 2026-10-29

- **Search within the page you are browsing.** Movies & TV, YouTube, Music and other media pages set a visible search scope. Remove its chip to search all content with the same words; clearing the words preserves the scope.
- **More relevant search results.** Exact titles lead phrase and partial matches, provider relevance breaks ties, and the strongest matching content shelf appears first. Movies & TV navigation now preserves its search scope.
- **One Connect page for your libraries.** Manage Plex, Jellyfin/Emby, Audiobookshelf, OPDS and Subsonic through connection cards with status, server information and edit actions. Connected library feeds appear together in All content, with fewer sidebar entries.
- **More room for content.** Browse pages share compact filter controls, with less repeated text across browsing, Watching, downloads and the queue. The collapsed sidebar reveals its labels on hover.
- **Smoother music and video browsing.** Improved stream loading, thumbnail handling, HTTP wakeups and audio playback paths. YouTube Music appears first in Music and uses corrected album artwork.
- **Readable multilingual lyrics.** Native macOS text shaping improves Indian-language lyrics, alongside safer UTF-8 lyric handling.
- **A consistent Opal identity.** The app name and About navigation stay consistent, with clearer audio-output connection controls.
- **Agents and browser integration.** Includes the agent overview, opt-in Ask Opal, paired-browser media detection and shared-page tools developed since v0.8.8.

### Also included since v0.8.8

- **The Opal brand stays beside the sidebar toggle.** The logo and name now sit in the top bar next to the sidebar button, so they remain visible when the rail is collapsed.
- **Agents is now the front door.** Agents moved to the top of the sidebar, above Home, and opens on a new Overview: your automations as cards with their switches and a live one-line status (Wanted list, Follow tracked shows, Scheduled agent tasks, Background operator, Auto subtitles, Source repair), your Continue and Coming up rails, and a feed of what your agents did lately. The example tasks only fill in the Add form; nothing is created or run until you say so. Home is unchanged.
- **Ask Opal: the assistant is your coding agent (opt-in).** Switch on Settings > Agent Access > Ask Opal and anything you type in the search box that starts with `>` or ends with `?` (or that you send with the new sparkles button or Ctrl+Enter) is answered by Claude Code or Codex, which operates Opal through its own tools: it can look at what is playing, search, play and queue. It cannot start downloads: those come back as buttons ("Add to Wanted: Dune (2021)", "Download: example.org") that only run when you click them. Each question is capped at 25 cents (shared with the operator's daily limit), shows its cost, can be cancelled, and everything the agent sends back is validated first. A Fast (Haiku) option makes it cheaper. Without the switch, or without an agent installed, the local assistant answers as before.
- **Play the real stream behind a web page, from your own browser (milestone 1).** Pair Opal Connect with Opal (Settings → Agent Access → Browser: press Pair, type the six digit code into the extension), turn on Detect media in the side panel, and the extension lists the streams a page really requests (HLS, DASH, MP4, WebM, audio), including those fetched by a player inside an iframe. Play hands the stream to mpv with the Referer, Origin and User-Agent your browser used. A paired browser can only send streams to the player and can be revoked in Opal at any time. See `docs/browser-integration.md` (section 12).
- **Browser hub and sharing a page with Opal (milestone 2).** Browse > Web is now a hub: your paired browsers (with when they were last seen), a Pair a browser button, the last page you shared, and the streams your browser found on it with Play and Queue. The old built-in browser is still there under Advanced. In the extension's side panel, *Share this page with Opal* sends one page (title, address, description, the start of its text and its detected streams) when you press it; Opal keeps only the last one, in memory, and you can Add it to Wanted, Find sources for it, or Dismiss it. Coding agents can read a shared page (as untrusted text) and play its streams by id only if you ticked the box for that page and switched on Settings > Agent Access > Let agents read shared pages (four new `browser_*` tools; `--deny-prefix browser` removes them). See `docs/browser-integration.md` (section 13).
- **Fetch pages through your own browser; agents can see what you have open (milestone 3).** Opal can now ask your paired browser to load a page with your real logins and cookies, for sites that block a plain download. It only ever happens for a site *you* allowed in Opal Connect: the first request shows the site in the side panel (Allow once, Always, Deny; no answer is a Deny), and the allow list is yours to edit in the extension's options. Opal's own source scrapers try your browser first when a page is blocked and the site is allowed, then fall back to the old built-in browser. Coding agents get `browser_fetch` (a `spend` tool, read-only, text up to 2 MB, returned as untrusted text) and `browser_tabs` (titles and sites of your open tabs, only with the new switch *Settings > Agent Access > Share tab list with agents* **and** your OK in the extension). Also: *Add to Wanted* in the extension panel (edit the title, one click), and a stream you queue from the browser now keeps the Referer and User-Agent it was found with. `--deny-prefix browser` still hides every browser tool. See `docs/browser-integration.md` (section 14).
- Agent-native groundwork: `opal-mcp`, a std-only Model Context Protocol server (stdio) that lets coding agents search, play, queue, control playback and manage downloads on a running Opal. Tools come from a single typed registry (`src/services/ops_pure.zig`) with permission tiers, argument validation, a URL guard (http(s)/magnet only), a destructive-action confirm and a JSON audit log. See `docs/mcp.md`. Ships an `opal-media` agent skill in `skills/`.
- **Launch coding agents from Settings (Linux).** One click opens Claude Code, Codex or Gemini CLI in your terminal, in an Opal workspace with the instructions, skill and MCP wiring already in place.
- **Cheaper agent runs.** Scheduled tasks default to Claude Haiku (pick Sonnet per task), unattended runs use a short system prompt and a 34-tool preset instead of all 107 tools (`opal-mcp --preset`), cutting measured cost per run by roughly 2.5 to 3.5 times.
- **No TMDB key needed.** Movies & TV browse and details, episodes and trailers, tracking and the Watching list, the Calendar, subtitle lookups, AI search and the Asian Drama page now load through keyless providers (Cinemeta, TVmaze, EZTV). A TMDB key stays available under Settings → Advanced for richer metadata, and nothing asks for one.
- **Keyless follow-ups.** Trakt and Simkl now record a keyless movie by its IMDb id (they used to receive an internal catalog number). A show tracked before you added a TMDB key and tracked again afterwards is merged into one Watching entry: progress, watched episodes and status carry over, nothing is lost (the old rows are kept in `tv_*_bak` tables). Stream addons and EZTV find titles without a TMDB key. The web companion's Movies & TV grid now mixes movies and shows, search artwork loads, and a show page has a Track button.
- **Background operator (opt-in).** When Opal hits a problem fixed logic cannot solve, it can quietly hand it to a coding agent running headless and use the validated, structured answer: today, other titles for a wanted item that keeps finding nothing, clean human titles for local files whose names still look like release names (it only fills in titles you have not set yourself), "Did you mean" chips when a search finds nothing, and, if you also switch on *Use my watch history for picks*, a daily Home row "Picked for you" (titles only, never file paths, go to your agent; every recommendation is checked against a real catalogue and the invented ones are dropped). The agent gets no Opal tools, every answer is validated, there is a daily spend limit, and anything that would change a source waits for your approval. Off until you enable it in Settings → Agent Access.
- **Agents page: coding agents inside Opal.** Claude Code, Codex, Gemini CLI or a shell run in an embedded terminal (libghostty-vt) in Opal's workspace with the opal tools already connected. Full colour, scrollback, paste, and a real key encoder. Linux and macOS; Windows is not wired up yet.
- **Agents page: several terminals as tabs.** Run up to six agents or shells at once. Each has a tab with its name and the title its program sets, a close button, and a dot when a background tab rang the bell, changed its title or exited; the `+` menu starts another. Switching keeps everything running.
- **Terminal input fixes.** Text typed through an input method is no longer sent twice and the Enter that confirms a word no longer adds a stray return. The horizontal wheel reaches programs that use the mouse. Shift+Insert pastes and Ctrl+Insert copies (Ctrl+Shift+C and V as before, Cmd+C and V on macOS).
- **Scheduled tasks on Windows.** Tasks (and the background operator) can now run on Windows: agents start without a shell, npm `.cmd` shims get the prompt on standard input, and a run that cannot be made safe under cmd.exe is refused with the reason (for example Claude Code installed as an npm shim: install the native program or use Codex). Untested on a real Windows machine.
- **Scheduled agent tasks.** Save a prompt and a coding agent (Claude Code or Codex) runs it on a timer with Opal's tools, with a daily run cap, a per-run timeout and a dollar budget for Claude Code. Off until you enable it in Settings → Agent Access (`/api/agent/tasks/*` and `agent_task*` tools).
- **Wanted list.** Ask for a movie or episode once and Opal searches in the background, scores releases by quality, seeders and size, starts the best torrent, retries with backoff, and marks it fulfilled when it finishes (`/api/wanted/*` and `wanted_*` agent tools).
- **More agent tools (over 100 in all).** Agents can now read the full player state and pick audio and subtitle tracks, shift subtitle timing, scan for and cast to a Chromecast, list, pause, resume and cancel live torrents, browse and play Jellyfin, add and remove RSS feeds, manage the download history, and ask for a home summary. Cancels and removals are destructive and need confirmation; nothing here can log in to a service, and Jellyfin ids are restricted to plain ids. `history_list` now says it returns search history, which is what it always did.
- **Tighter agent permissions.** `wanted_add` and `wanted_follow` are now `spend` tools (they start downloads on their own); agents can no longer pause or resume scheduled tasks (`agent_task_enable` is gone, you do that in the UI) or switch the NSFW filter off. `wanted_remove` and `agent_task_remove` are now destructive (opt-in plus `confirm`). `opal-mcp --deny-prefix NAME` hides and refuses a family of tools; scheduled runs use `--deny-prefix agent_task`.

- **Quitting after a search no longer crashes.** Closing Opal (or sending it
  SIGTERM) while search covers were on screen aborted the process in teardown
  and raised the desktop's "Process crashed" alert; cover textures are now
  released through the window backend once no frame is in progress.
- **The first-run Welcome dialog fits its content.** The "Add search sources"
  card is no longer clipped behind a scrollbar, and the Home shortcut is a
  labelled button ("Skip to Home") instead of bare text.
- **Desktop and web controls fit their content.** Native Browse uses the global
  search field; local library forms, playback menus and torrent file dialogs
  keep their actions visible. Web artwork has bounded dimensions and useful
  fallbacks, and compact search controls stay readable.
- **macOS playback controls reclaim title space.** The native title bar carries
  the media name; bottom controls focus on transport and playback options.
- **Idle macOS windows close cleanly from the terminal.** A bounded event pump
  lets Ctrl+C and process termination reach normal cleanup.
- **Playback stays in Opal.** External VLC launch controls and their launch
  service have been removed.
- **Small text is readable in every native theme.** Captions and secondary
  labels retain contrast on raised controls and cards.
- **CJK media titles render correctly.** Search and playback titles select a
  bundled CJK face when needed, preserving the regular UI typography.

- **Audio tracks finish and advance correctly.** Files no longer repeat forever
  by default. Audiobooks support whole-book resume across files and automatic
  track advancement, including headless playback.
- **Browse selections keep their identity.** Radio and music actions use stable
  provider IDs; comic actions retain the selected reader URL. Old podcast pages
  cannot play an episode from a newer page.
- **Feeds and libraries expose useful pages.** Podcasts show complete retained
  feed totals, local files and transfers have page controls, and Watching polls
  can return a small unchanged response.
- **Loading errors preserve useful results.** Anime and calendar failures retain
  existing cards; calendar status and retry controls explain stale or partial data.
- **Headless startup and shutdown honor saved state.** Packaged web assets load
  outside the repository, listener preferences restore before startup, and active
  bounded downloads cancel during shutdown.

- **Common screens do less work while drawing.** Home, the player transport
  bar and poster grids no longer re-query the database, re-read playback
  properties or re-format their clock labels on frames where nothing changed;
  list membership is a hash lookup rather than a scan of up to 1 900 items.
  Loading and stream-search states animate at a bounded 30 Hz instead of pinning
  the app at whatever the CPU will do.
- **Library indexing finishes dramatically faster.** Scanning your local media
  folder prepares one statement and commits checked batches of 128 files on a
  separate database connection. It no longer performs a disk sync per file,
  and interrupted scans preserve records they did not visit. Local and Live TV searches are backed by
  indexes that did not previously exist.
- **Settings and playback progress stop getting silently lost.** The shared
  database now waits for a busy writer instead of failing instantly and
  discarding the write, and the setting save that persists ~100 values prepares
  its statement once instead of ~100 times per save.
- **The web companion reuses cached assets.** Packaged shell assets are read once,
  served with an `ETag`, and answered with a cheap `304` instead of
  re-downloading the whole page on every reload. Backgrounded tabs stop polling
  entirely, and idle live-upgrade streams stop re-sending an identical status
  frame every second.
- **Faster background networking.** Outbound responses are read straight into
  their destination buffer instead of being staged through a temporary
  allocation, anime episode pages are parsed once instead of three times, and
  background workers are admitted in constant time rather than scanning a slot
  table on every submission.

## v0.8.8 — 2026-09-30

- **Ubuntu 20.04 and other older Debian/Ubuntu systems can install Opal.** A
  separate package builds current media libraries against glibc 2.31 and keeps
  them private. The installer selects it for older hosts; playback uses software
  decoding and X11/XWayland. System libraries stay under distro control.
- **Browse gains more torrent, reading and audio sources.** NekoBT, Shana,
  Public Domain Torrents, Royal Road, NovelFire, Weeb Central, Comic Book Plus
  and Audius join the catalog, along with NASA, BBC and NPR podcasts. Anime,
  comics and novels have repaired discovery, reader and source handoffs.
- **macOS builds and bundles are more reliable.** CI uses a supported runner,
  dependency setup repairs stale OpenSSL links, and bundled playback libraries
  reserve enough space for relocated paths. Torrent search also works with
  Ubuntu 20.04's Python 3.8.

## v0.8.7 — 2026-09-27

- **YouTube starts faster and plays at the requested quality.** Browse cards,
  filters and player controls now match the rest of Opal; cancellation remains
  responsive while a stream resolves, 1080p is preferred, and quality changes
  switch immediately without exposing unavailable formats.
- **Every browse surface is smoother and more resilient.** Movies, TV, anime,
  Asian drama, audio, reading, live TV and connected libraries share bounded
  paging, responsive cards, cover placeholders and reliable cached fetches.
  Temporary provider failures keep existing content and offer recovery instead
  of presenting an empty library.
- **The player stays responsive under demanding video and torrent workloads.**
  Frame buffers and render targets are reused, redundant redraws are coalesced,
  torrent range seeks prioritize the requested pieces, and fallback streams are
  tried without blocking the controls.
- **Home and season pages use the available window.** Continue items preserve
  privacy until hover, artwork is restored, compact sections fit more content,
  and episode lists scroll independently inside an immersive season view.
- **Remote access and account management are dependable.** Web UI registration,
  password changes, scoped administration, card actions, keyboard navigation and
  screen reader behavior now work through the complete native-to-web flow.
- **Arch and Omarchy gain a direct Pacman package.** Releases now include a
  checksum-covered `.pkg.tar.zst` alongside the AUR source and binary packages,
  `.deb`, `.rpm`, AppImage, self-extracting Linux installer, macOS app and DMG,
  Windows MSI and portable zip, and both browser extensions.

## v0.8.6 — 2026-09-24

- **The Linux AppImage opens on Arch again.** Packaging keeps the bundled
  libtorrent runtime but uses the host's OpenSSL pair alongside host libcurl,
  avoiding the older bundled OpenSSL symbol mismatch. Release verification
  checks the extracted libraries and starts the packaged app.
- **First launch is optional and usable in short windows.** A centered welcome
  dialog offers keyless Movies & TV browsing or Home, with one optional starter
  source install action; it stays reachable after a window resize.
- **Movies & TV is easier to browse.** Poster cards remain readable instead of
  collapsing into tiny columns, the icon toolbar stays aligned and scrolls on
  narrow windows, and card actions and Details remain reachable while scrolling.
  Source and More menus close after selecting a destination.
- **Universal results are denser without hiding actions.** Long titles wrap,
  torrent quality and seed counts appear once, trailers are grouped separately,
  and the Play and Queue controls remain visible. Adding a torrent to the queue
  no longer starts playback.
- **Deleting a playing torrent clears the player.** Stopping the stream
  cancels pending reads and clears its last frame before removing downloaded
  files; the empty player offers a local file picker or universal search.
- **Windows playback controls fit scaled displays.** The native titlebar
  hitboxes follow DPI scaling and compact navigation stays accessible.
- **Source installation explains progress and failures.** Its current stage,
  final status, redacted logs, and recovery steps are visible in the catalog.
- **Cinemeta poster artwork loads from full image URLs.** Movies & TV no
  longer truncates long cover URLs, including those in Thor searches.

## v0.8.5 — 2026-09-14

**Releaser:** Palash Debnath

- **Files open like a media player should.** Opal presents a finished first
  frame instead of exposing the startup shell, overlaps safe initialization,
  prepares libmpv early, and keeps local-file loading off unrelated database,
  model and network work. Measured Windows ReleaseFast baselines are 171 ms
  startup p95 and 121 ms local-video first-frame p95.
- **Now Playing is an immersive, responsive surface.** Video occupies the full
  client area while glass controls and navigation float above it, remain
  legible over bright scenes, hide smoothly when idle, and avoid overlapping
  close actions. Back, Settings, Close and track pickers respond on the first
  click; outside clicks dismiss popovers without consuming the intended action.
- **Windows behavior is native again.** The custom title bar exposes caption
  hit testing, resize borders, maximize/restore behavior and Aero Snap while
  preserving drag from safe background regions. File and magnet associations
  now cover the common video, audio, playlist and torrent formats.
- **Playback choices survive the next file and restart.** Aspect mode, speed,
  hardware decoding, audio/subtitle language and track choices are restored
  safely. Direct, playlist, queue and torrent playback have explicit ownership,
  actionable pre-playback fallback, and honest hardware-decoder feedback.
- **The omnibox finally adapts to intent.** Links and paths open, normal text
  searches the visible source or universal catalog, `?` recalls local memory,
  and `>` or a question invokes the assistant. Slow semantic recall runs in a
  generation-safe worker instead of freezing the interface, and Browse uses a
  compact grouped source menu.
- **Queues, torrents and self-hosted libraries recover cleanly.** Queue order,
  repeat/shuffle and cold-start actions are durable; torrent opens wait for the
  engine without needing a second click and restart from privacy-safe swarm
  identity plus bounded fast-resume data. Jellyfin, Plex and Audiobookshelf
  regain authenticated resume, alternate-version recovery and non-blocking
  progress reporting.
- **Credentials and helpers are safer.** Windows secrets use current-user DPAPI
  with legacy migration, credential-bearing playback URLs are scrubbed from
  persistent identity, and yt-dlp/model downloads are explicit, HTTPS-only,
  checksum-aware staged updates that cannot replace a working helper on a bad
  download.
- **The release has measurable gates.** Startup, playback, close and resource
  probes are checked alongside Zig unit tests, web lifecycle tests and 442
  whole-product feature checks using an isolated generated database fixture.

## v0.8.1 — 2026-09-10

- **YouTube plays on Windows again, and picks the right stream.** The bundled
  yt-dlp path never reached mpv (a malformed option made mpv drop it), so
  YouTube links failed unless a system yt-dlp happened to be on PATH. Fixed.
  HDR uploads now play their SDR rendition — the correct picture on Opal's
  8-bit render path, ~20% less bandwidth, and 4K60 at a steady 60 fps.
- **4K HDR files play smoothly.** Video is rendered on a per-player worker
  thread and uploaded in place into a persistent texture, and HDR sources no
  longer rebuild mpv's scaler every frame. A 4K Dolby Vision file that ran at
  ~4 fps now holds its native rate.
- **Works with Ubuntu 22.04's mpv 0.34.** Playback no longer hangs on
  "Opening stream" on libmpv older than 0.38; a rejected load is now reported
  in the log and as a toast instead of silently. Minimum versions (libmpv,
  SDL, glibc for the AppImage) are documented in the README.
- **Pair a phone with one scan.** Settings › Web UI shows a QR code of the LAN
  address (carrying the one-time setup code on first use) when the server is
  bound to your LAN, plus a README walkthrough.
- **`opal <file-or-url>` opens the file again** on the desktop build.
- **Movies/TV catalog search is always visible**, and "Find" is now "Search".

## v0.8.0 — 2026-09-05

- **TV browsing fits small and short windows.** Episode thumbnails, titles,
  descriptions and controls adapt to available space, with a single page
  scroller and a themed, scrollable season picker. Selecting a season dismisses
  the menu; Retry can recover a failed season fetch.
- **Continue watching shows episodes, not raw filenames.** Home offers one
  landscape card per tracked show, episode artwork when available, and an exact
  next-episode action. Keyless episode metadata works after restarting too.
- **Navigation is compact and search is unified.** The source picker sits by
  the logo, and one field handles questions, searches and pasted links. Narrow
  windows retain navigation and wrap their controls.
- **Episode startup and tracking are more reliable.** Playback enters its
  loading state promptly, tries bounded fallback sources, selects the requested
  torrent episode, and tracks actual viewing rather than counting seeks as
  watched time. Large season libraries and specials retain their identities.
- **Restore your session with confirmation.** Closing saves playback position
  and episode identity; reopening asks before restoring playback.
- **Update checks and Linux packaging are hardened.** Update work uses bounded,
  cancellable processes and synchronized state; subprocesses inherit the
  environment, and Linux `.run` packages include required runtime resources.

## v0.7.0 — 2026-09-05

- **Closing Opal is immediate and final, even during active playback.** Native
  window close, `Ctrl+W`, and `Ctrl+Q` now share one bounded teardown path;
  playback stops before the surface disappears, raw SDL/Wayland close events
  cannot leave a windowless stream behind, and stuck workers cannot keep the
  process alive indefinitely.
- **Background work no longer races the UI during shutdown.** Resolver, search,
  poster, HTTP, and stream-proxy work receives cancellation before teardown,
  UI refreshes carry the real window, and the worker supervisor drains owned
  tasks before shared state is released.
- **Linux AppImages launch through an explicit runtime entry point.** The
  release pipeline now packages the expected AppRun launcher and validates the
  resulting image, alongside the existing tarball, DEB, RPM, and `.run`
  formats.
- **The keyless Movies & TV flow is documented end to end.** A new guide shows
  how Cinemeta browsing, search, posters, and TV season/episode navigation work
  without a TMDB key, with clearer privacy and provider-boundary documentation.

## v0.6.6 — 2026-08-28

- **Movies and TV now work without a catalog API key.** The built-in Cinemeta
  feed supplies trending, popular, top-rated, genre-filtered and searched
  cards, while TMDB remains an optional metadata upgrade rather than a setup
  requirement.
- **TV cards open a real season and episode browser in keyless mode.** Series
  metadata, episode names, summaries, dates and thumbnails flow into the same
  desktop and web drill-down used by TMDB-backed shows.
- **Poster loading is reliable again.** Absolute Metahub artwork is accepted by
  the guarded proxy, and WebP-only poster responses are requested through a
  decoder-compatible JPEG endpoint instead of becoming permanent placeholders.
- **Browse behaves properly from phones to ultrawide desktops.** Navigation no
  longer disappears during resize, Movies & TV gains compact filters and live
  search, cards adapt to available space, and the source menu follows the
  active theme instead of opening a bright white popup.
- **The Web UI is safer under hostile and concurrent input.** Text and HTML
  attributes use separate encoders, session and API response boundaries are
  hardened, and a real Chromium test proves provider markup cannot reach the
  live DOM.
- **Background work has clearer ownership.** Critical workers are supervised
  through shutdown, remote writes release player state first, and Podcast and
  Jellyfin readers publish immutable snapshots instead of racing live state.
- **Linux setup and display defaults are friendlier.** The installer is
  rootless by default, HiDPI scaling respects the whole panel, and font metrics
  no longer clip titles on Linux.
- **Release and project pages are easier to trust and navigate.** Download and
  playback paths received additional validation, and the website now exposes
  crawlable changelog, comparison and SEO pages.

## v0.6.5 — 2026-08-11

- **Torrent search works from the desktop app again.** Python's process pool
  crashed when nova2 was launched through Zig's child runtime, so every
  installed torrent source appeared to return zero results. Opal's bounded
  search path now uses network threads, while the qBittorrent-compatible CLI
  keeps its process pool. A dedicated CI job executes this exact Zig-to-Python
  seam so it cannot silently regress.
- **Torrent files selected by hand start sooner and keep working.** A chosen
  episode now gets the same head-first priority as the automatic pick, old
  buffer gates are released when switching files, and mpv no longer adds a
  second three-second startup buffer on top of Opal's readiness gate.
- **Startup and shutdown are safer.** Background services and process watchers
  now have explicit lifetimes, responsive stop paths, and one owner for each
  child-process handle instead of detached workers racing teardown.
- **Windows title-bar behaviour is native again.** Double-click maximizes and
  restores, maximize respects the current monitor's work area instead of
  covering the taskbar, and normal PowerShell builds locate their MSYS2 shell
  and toolchain without hand-editing `PATH`.
- **Windows releases can sign the whole payload.** When Azure Artifact Signing
  is enabled, the pipeline signs every executable and DLL, verifies that none
  were missed, then signs the MSI itself—covering the modules Windows 11 Smart
  App Control evaluates, not only `opal.exe`.
- **Opal Connect 0.4 has a real setup flow and a useful side panel.** It finds
  a local Opal, signs in or creates the first account without asking users to
  find a token file, and adds live torrents, downloads, recent searches,
  casting and watch-party controls, keyboard shortcuts, and the real Opal logo.
- **The new Opal website makes releases easier to install.** The download flow
  exposes every published format, detects the visitor's platform, retains
  no-JavaScript links, and adds install help, screenshots, comparisons, search
  metadata, and a proper project home at opal.palash.dev.
- **Browser transcoding no longer takes Opal down.** ffmpeg's stdout now has one
  close owner, eliminating the double-close that could panic the app or close
  an unrelated client socket during "Play here".

## v0.6.4 — 2026-08-06

- **Torrents play a second time.** The metadata cache rebuilt the info dict on
  write, which changed the info-hash, so every replay of an already-cached
  torrent stalled at 0%. It now stores the original bencoded info dict
  byte-for-byte.
- **An unlimited download rate means unlimited.** The setting wrote `-1` to
  libtorrent, which reaches the bandwidth manager as a negative quota; and the
  rate field mixed KB/s with bytes/s, so a `4096` typed in Settings became
  4 KB/s. Both fixed, with the conversion behind a tested pure function.
- **"Play here" in the browser transcodes instead of refusing.** MKV, AVI, TS
  and H.265-in-MP4 releases now stream through ffmpeg as fragmented MP4.
  Only what nothing can play (a disc image) is still turned away.
- **The Watching page got its Play and Remove buttons back.** They had been
  drawn past the bottom edge of their own card and clipped away — a card that
  carries both a progress bar and an action row is now sized for both.
- **Remove watched items one at a time**, from Watching and from the Home
  "Jump back in" row.
- **Double-tap `F` for real fullscreen.** It used to expand the player inside
  the window only; nothing had ever called `SDL_SetWindowFullscreen`.
- **The releases calendar backfills yesterday** by paging the EZTV API, and
  buckets into three days instead of one.
- **Windows**: the headless build compiles again.

## v0.6.3 — 2026-07-29

- Re-cut of v0.6.2 so Windows users get a build: v0.6.2's own ISA gate rejected
  the Windows exe over a single isolated instruction, which turned out to be a
  PE misdecode rather than real AVX-512 contamination. Same code otherwise.

## v0.6.2 — 2026-07-28

- **Storage page**: see what Opal actually stores and reclaim it.
- Fixed the two bugs reported against the shipped release (#21, #22).
- **Windows and Linux portability**: `/tmp` writes were silently dead on
  Windows, and every sidecar (Suwayomi included) now starts on both. Added a
  Windows CI smoke run so this stops regressing.
- Upcoming sorts by popularity rather than release date.
- Danger buttons no longer float over the Storage rows.

## v0.6.1 — 2026-07-26

- **Windows: fixed the four bugs behind "crashes on almost anything" (#21).**
- **Every HTTPS fetch works again** — the HTTP client never loaded a CA bundle,
  so seeding the clock alone left TLS broken.
- The arm64 Docker image builds and runs; IPTV reconnect was half-disabled.

## v0.6.0 — 2026-07-22

- **Movies and TV work out of the box** — default TMDB/OMDb keys ship with the
  release, no sign-up before the first search.
- **Accounts for the headless/web build**: register and sign in from the web UI,
  with a session-aware bearer gate replacing the old pairing screen.
- **Web UI parity, tier 2**: Comics, Novels, Drama, VNDB, Audiobookshelf, OPDS,
  Plex, Music, Radio, Live TV, YouTube, the AI copilot, and the Logs tab.
- **Headless deployment**: Caddy TLS and Tailscale access profiles.
- The browser extension is now **Opal Connect**, with cross-browser builds.

## v0.5.0 — 2026-07-21

- **Live TV** (iptv-org) as a first-class source in the Video group.
- **DPI-bypass proxy sidecar** with a Settings toggle — reaches sources that a
  filtering ISP blocks; enabled on Windows too.
- Browse's 15 sources fold into collapsible groups.
- YouTube search and channel paging.

## v0.4.1 — 2026-07-18

- **Windows**: DPI scaling, the console window, plugins, and the custom title
  bar all fixed; the formula builds from source there.
- Plex: a restored session loads its library again.
- Loading a `.torrent` file no longer dead-ends in the web browser.

## v0.4.0 — 2026-07-17

- **Comics, manga and novels at scale**: Madara (~332 sites), MangaThemesia
  (~143), plus lightnovelwp/readwn engines (~120) — one framework per site
  family rather than one scraper per site.
- **Anime video extractors** (MegaCloud/HiAnime, StreamWish, Dood, Mp4Upload …)
  hand off straight to mpv.
- **Anti-block fetching**: source scrapers route through an anti-detect browser
  when they hit Cloudflare or a captcha.
- **Encrypted persistent content cache** with stale-while-revalidate — cold
  start shows content immediately, then refreshes.
- **Opal Connect**, a cross-browser extension: play/read/download/scrape into
  the local app, and add the site you are on as a source.
- Infinite scroll across drama/vndb/novels/jellyfin/plex/opds/audiobookshelf/radio.

## v0.3.0 — 2026-07-14

- **Watching library** — what you are part-way through, in one place.
- **Full-duplex voice mode** with live partial transcripts.
- Winamp-style audio visualizers, including mirrored gradient bars.
- Torrent streaming starts in seconds instead of hanging.
- The three download tabs merged into one list.
- Paged onboarding tour, replayable from Settings.
- The installer no longer needs Xcode.

## v0.2.0 — 2026-07-11

- **Podcasts** as a new media class — search, browse, stream, with cover art
  and now-playing metadata.
- **Internet radio** via RadioBrowser, also a new media class.
- **More sources**: Stremio addon pack, Knaben aggregator, NASA, Wikimedia
  Commons, Internet Archive audio.
- **OMDb ratings** (IMDb / Rotten Tomatoes / Metacritic) on the detail view.
- Keyless subtitle providers extended (Subdl, Stremio OpenSubtitles-v3).
- Broad performance pass: virtualized grids, poster failure latches, cheaper
  per-frame polling.
- Persisted Settings toggles now actually take effect.

## v0.1.2 — 2026-07-05

- Packaging and installer fixes on top of v0.1.1.

## v0.1.1 — 2026-07-04

- **Keyless subtitles**, end to end: several public engines, no API key, with a
  browsable UI and auto-download when a video has none.
- Fixed the launch crash on opening a file (SQLite is now opened serialized).
- **Windows**: resolved the issue #3 launch failure (MINGW64 CRT + DLL harvest).
- macOS: the bundle is user-writable, so the Gatekeeper workaround no longer
  needs `sudo`.

## v0.1.0 — 2026-07-03

First public release. A pure-Zig desktop media browser and AI copilot: chat-first
home, search across many sources, TMDB-backed Movies & TV, an mpv-based player
with resume, a voice-driven agentic console, and a one-command installer with
checksums. Experimental Windows build (exe/zip/msi) alongside macOS and Linux.
