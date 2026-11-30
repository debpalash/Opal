#include "torrent_wrapper.h"
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
#include "torrent_memory.hpp"
#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/peer_info.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/entry.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/write_resume_data.hpp>
#include <libtorrent/alert.hpp>
#include <libtorrent/alert_types.hpp>
#include <iostream>
#include <fstream>
#include <sstream>
#include <vector>
#include <string>
#include <cstring>
#include <memory>
#include <thread>
#include <chrono>
#include <cstdint>
#include <mutex>
#include <atomic>
#include <map>
#include <filesystem>
#include <system_error>
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#endif

// libtorrent 2.1 separates immutable layout from renamed on-disk paths.
// Keep the 2.0 API available for packaged builds on older distributions.
static const lt::file_storage& file_layout(const lt::torrent_info& info) {
#if LIBTORRENT_VERSION_NUM >= 20100
    return info.layout();
#else
    return info.files();
#endif
}

static std::string torrent_file_path(const lt::torrent_handle& handle,
                                     const lt::torrent_info& info, lt::file_index_t index) {
#if LIBTORRENT_VERSION_NUM >= 20100
    const auto renames = handle.get_renamed_files();
    return lt::filenames(info.layout(), renames).file_path(index);
#else
    (void)handle;
    return info.files().file_path(index);
#endif
}

static lt::tcp::endpoint remote_peer_endpoint(const lt::peer_info& peer) {
#if LIBTORRENT_VERSION_NUM >= 20100
    return peer.remote_endpoint();
#else
    return peer.ip;
#endif
}

struct TorrentNode {
    lt::torrent_handle handle;
    std::shared_ptr<opal::MemoryStorage> memory;
    std::string memory_path;
    std::mutex memory_window_mutex;
    std::set<int> memory_priorities;
    std::chrono::steady_clock::time_point last_memory_recheck{};
    std::vector<lt::tcp::endpoint> memory_reconnect;
    std::atomic<bool> ready_flag{false};
    std::atomic<bool> alive{false};              // false once torrent_remove() is called; slot is never reused
    std::string cached_path;
    std::atomic<int> last_deadline_piece{-1}; // Track last piece we set deadlines for (avoid redundant calls)
    // Persistent read handle for the HTTP streaming proxy (torrent_read_bytes).
    // Opened once per (node,file) and reused, instead of a fresh ifstream per chunk.
    std::ifstream read_stream;
    int read_stream_file_idx = -1;
    // Incrementing this generation interrupts every bounded proxy read for this
    // torrent. Readers poll it outside the session mutex, so proxy teardown does
    // not wait on a missing piece or a dead swarm.
    std::atomic<std::uint64_t> read_generation{0};
};

// ─── Extra public trackers ───
// The offline fallback, and the ONLY copy of it. This list used to be pasted
// verbatim into torrent_add_magnet AND torrent_add_file, so every change had to
// be made twice. Zig replaces it at runtime with a freshly fetched public list
// (services/trackers.zig → torrent_set_extra_trackers); these 8 are what a cold,
// offline start gets. Keep in sync with trackers_pure.FALLBACK.
static const char* const DEFAULT_TRACKERS[] = {
    "udp://tracker.opentrackr.org:1337/announce",
    "udp://open.stealth.si:80/announce",
    "udp://tracker.torrent.eu.org:451/announce",
    "udp://tracker.bittor.pw:1337/announce",
    "udp://public.popcorn-tracker.org:6969/announce",
    "udp://tracker.dler.org:6969/announce",
    "udp://exodus.desync.com:6969/announce",
    "udp://open.demonii.com:1337/announce",
};

struct SessionContext {
    lt::session* ses;
    std::shared_ptr<opal::MemoryRegistry> memory_registry = std::make_shared<opal::MemoryRegistry>();
    std::atomic<bool> memory_only{false};
    std::atomic<int> memory_limit_mib{256};
    // Trackers injected into every torrent on add. Seeded with DEFAULT_TRACKERS
    // and replaced wholesale by torrent_set_extra_trackers(). Guarded by mtx.
    std::vector<std::string> extra_trackers;
    // STABLE-ID model: torrents are keyed by a monotonic id that is NEVER
    // reused or renumbered. torrent_remove() ERASES the entry (freeing the dead
    // node), but next_id only ever increases, so a freed id is never handed out
    // again — external id holders (players, UI) stay valid across deletes.
    std::map<int, std::shared_ptr<TorrentNode>> torrents;
    int next_id = 0;
    // Guards session add/remove against concurrent reads in torrent_read_bytes.
    std::mutex mtx;
    // Set true by torrent_destroy() BEFORE it tears the session down; get_node()
    // then refuses to hand out nodes so no new reader touches a dying ctx. This
    // is a defense-in-depth latch only — it does NOT drain readers already past
    // get_node() (see the SAFETY note above torrent_destroy). torrent_destroy is
    // currently unwired, so in practice this flag never flips.
    std::atomic<bool> closing{false};
};

// ─── Helper: snapshot a torrent node under the lock ───
// The torrents map is mutated (insert/erase) under mtx. Every reader entry
// point takes a locked snapshot of the shared_ptr here, then does all
// libtorrent handle.status()/is_valid() work OUTSIDE the lock (libtorrent's
// session/handle are internally synchronized; holding mtx across status()
// would serialize it against add/remove). Returns nullptr if the context is
// null or the id was never issued / has been erased (removed torrents thus
// read as not-alive/-1/0, exactly as a dead slot did before).
static std::shared_ptr<TorrentNode> get_node(SessionContext* ctx, int id) {
    if (!ctx) return nullptr;
    // Refuse new nodes once teardown has begun (see torrent_destroy). Cheap
    // acquire load; the real add/remove serialization is still ctx->mtx below.
    if (ctx->closing.load(std::memory_order_acquire)) return nullptr;
    std::lock_guard<std::mutex> lk(ctx->mtx);
    auto it = ctx->torrents.find(id);
    return it == ctx->torrents.end() ? nullptr : it->second;
}

// ─── Helper: inject the extra public tracker list into a freshly added torrent ───
// A magnet's own tracker list is frequently empty or dead, and a .torrent's is
// often years stale, so both add paths need this. Snapshot under the lock, then
// call add_tracker OUTSIDE it (libtorrent's handle is internally synchronized;
// holding ctx->mtx across ~75 add_tracker calls would serialize the session).
//
// NOTE: no tier is assigned. torrent_init sets announce_to_all_tiers +
// announce_to_all_trackers, so every entry is announced regardless. The old
// magnet path kept a local tier counter that it incremented per tracker but
// never stored into announce_entry::tier -- dead code, now gone.
static void add_extra_trackers(SessionContext* ctx, const std::shared_ptr<TorrentNode>& node) {
    std::vector<std::string> snap;
    {
        std::lock_guard<std::mutex> lk(ctx->mtx);
        snap = ctx->extra_trackers;
    }
    for (const std::string& t : snap) {
        if (t.empty()) continue;
        try {
            lt::announce_entry ae(t);
            node->handle.add_tracker(ae);
        } catch (...) {}
    }
}

// ─── Helper: write the metadata cache so its info-hash still matches ───
//
// The cache is keyed by info-hash and re-attached to a later add of the same
// magnet, so the ONE property it must have is that its info-hash round-trips.
// The old writer did `create_torrent(*ti).generate()`, which does not preserve
// it: libtorrent 2.x REBUILDS the info dict and emits v2 ("file tree") structure
// for a v1 torrent, yielding a different hash. Re-adding the magnet then failed
// outright with "mismatching info-hash" — so playing anything a second time was
// impossible until the user deleted the file by hand, and the UI blamed the link
// ("invalid or duplicate magnet").
//
// info_section() is the original bencoded info dict, byte for byte as the swarm
// hashed it. Wrapping it as `d4:info<...>e` is a complete, minimal .torrent that
// by construction cannot drift.
static bool write_metadata_cache(const std::string& path, const lt::torrent_info& ti) {
    lt::span<char const> sec = ti.info_section();
    if (sec.empty()) return false;
    std::ofstream out(path, std::ios_base::binary);
    if (!out) return false;
    out.write("d4:info", 7);
    out.write(sec.data(), static_cast<std::streamsize>(sec.size()));
    out.write("e", 1);
    return out.good();
}

// Does a cached .torrent actually describe the torrent we are adding?
//
// Compare only the hash versions the magnet itself pins: a v1 magnet leaves v2
// zeroed, so a blanket operator== would reject a perfectly good hybrid cache.
static bool cache_matches(const lt::add_torrent_params& atp, const lt::torrent_info& ti) {
    const lt::info_hash_t& want = atp.info_hashes;
    const lt::info_hash_t& got = ti.info_hashes();
    if (want.has_v2() && got.has_v2()) return want.v2 == got.v2;
    if (want.has_v1() && got.has_v1()) return want.v1 == got.v1;
    return false;
}

static bool hashes_match(const lt::info_hash_t& want, const lt::info_hash_t& got) {
    if (want.has_v2() && got.has_v2() && want.v2 == got.v2) return true;
    if (want.has_v1() && got.has_v1() && want.v1 == got.v1) return true;
    return false;
}

static std::string resume_path_for_cache(const std::string& cached_path) {
    constexpr char suffix[] = ".torrent";
    if (cached_path.size() >= sizeof(suffix) - 1
        && cached_path.compare(cached_path.size() - (sizeof(suffix) - 1), sizeof(suffix) - 1, suffix) == 0) {
        return cached_path.substr(0, cached_path.size() - (sizeof(suffix) - 1)) + ".fastresume";
    }
    return cached_path + ".fastresume";
}

// Fast-resume avoids hashing every byte of a large existing download at every
// launch. The file is bounded and accepted only when its swarm hash matches the
// add request; corrupt/stale data simply falls back to libtorrent's safe check.
static void load_fastresume(const std::string& path, const lt::info_hash_t& expected,
                            const std::string& save_path, lt::add_torrent_params& atp) {
    std::ifstream in(path, std::ios_base::binary | std::ios_base::ate);
    if (!in) return;
    auto const end = in.tellg();
    if (end <= 0 || end > 16 * 1024 * 1024) return;
    std::vector<char> bytes(static_cast<std::size_t>(end));
    in.seekg(0, std::ios_base::beg);
    if (!in.read(bytes.data(), static_cast<std::streamsize>(bytes.size()))) return;

    lt::error_code ec;
    auto resumed = lt::read_resume_data(lt::span<char const>(bytes.data(), bytes.size()), ec);
    if (ec || !hashes_match(expected, resumed.info_hashes)) return;
    resumed.save_path = save_path;
    if (!resumed.ti && atp.ti) resumed.ti = atp.ti;
    atp = std::move(resumed);
}

static bool replace_file(const std::string& staged, const std::string& destination) {
#ifdef _WIN32
    return MoveFileExA(staged.c_str(), destination.c_str(),
        MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != 0;
#else
    return std::rename(staged.c_str(), destination.c_str()) == 0;
#endif
}

static bool save_fastresume(const std::shared_ptr<TorrentNode>& node,
                            const lt::add_torrent_params& data) {
    if (!node || node->memory || !node->alive || !node->handle.is_valid()) return false;
    try {
        std::vector<char> encoded = lt::write_resume_data_buf(data);
        if (encoded.empty() || encoded.size() > 16 * 1024 * 1024) return false;

        const std::string path = resume_path_for_cache(node->cached_path);
        const std::string staged = path + ".new";
        {
            std::ofstream out(staged, std::ios_base::binary | std::ios_base::trunc);
            if (!out) return false;
            out.write(encoded.data(), static_cast<std::streamsize>(encoded.size()));
            out.flush();
            if (!out.good()) return false;
        }
        if (!replace_file(staged, path)) {
            std::remove(staged.c_str());
            return false;
        }
        return true;
    } catch (...) {
        return false;
    }
}

// ─── Helper: Get file piece range ───
static bool get_file_piece_range(const lt::torrent_handle& h, int file_idx,
                                  int& out_first, int& out_last, int& out_total) {
    auto ti = h.torrent_file();
    if (!ti) return false;
    const lt::file_storage& files = file_layout(*ti);
    if (file_idx < 0 || file_idx >= files.num_files()) return false;

    std::int64_t file_size = files.file_size(lt::file_index_t(file_idx));
    if (file_size <= 0) return false;

    out_first = static_cast<int>(files.map_file(lt::file_index_t(file_idx), 0, 0).piece);
    out_last  = static_cast<int>(files.map_file(lt::file_index_t(file_idx), file_size - 1, 0).piece);
    out_total = out_last - out_first + 1;
    return true;
}

// ─── Helper: Apply deadline-based sliding window at a piece position ───
// This is the core qBittorrent/Popcorn Time streaming pattern.
// Instead of sequential_download, we tell libtorrent exactly WHICH pieces
// we need and WHEN, so it fetches them from the fastest available peers.
static void apply_streaming_window(lt::torrent_handle& h, int target_piece,
                                    int first_piece, int last_piece,
                                    int window_size = 40) {
    // Set graduated deadlines: piece 0 = NOW, piece 1 = 50ms, piece 2 = 100ms...
    for (int i = 0; i < window_size && (target_piece + i) <= last_piece; ++i) {
        int pc = target_piece + i;
        // Tighter deadlines for first 5 pieces (immediate need), then graduated
        int deadline = (i < 5) ? i * 10 : 50 + (i - 5) * 40;
        h.set_piece_deadline(lt::piece_index_t(pc), deadline);
        h.piece_priority(lt::piece_index_t(pc), lt::download_priority_t(7));
    }

    // Always keep FIRST 3 pieces hot (container header — MKV/MP4 need this)
    for (int i = 0; i < 3 && (first_piece + i) <= last_piece; ++i) {
        h.set_piece_deadline(lt::piece_index_t(first_piece + i), 0);
        h.piece_priority(lt::piece_index_t(first_piece + i), lt::download_priority_t(7));
    }

    // Always keep LAST 5 pieces hot (MP4 moov atom can span multiple pieces)
    for (int i = 0; i < 5 && (last_piece - i) >= first_piece; ++i) {
        h.set_piece_deadline(lt::piece_index_t(last_piece - i), 0);
        h.piece_priority(lt::piece_index_t(last_piece - i), lt::download_priority_t(7));
    }

    // De-prioritize pieces well behind the playback cursor
    // Use priority 4 (normal) instead of 1 to keep background download healthy
    int deprio_start = first_piece + 5; // Don't deprioritize the header pieces
    int deprio_end = target_piece - 20; // Keep 20 pieces behind as back-buffer
    for (int i = deprio_start; i < deprio_end && i >= first_piece; ++i) {
        h.piece_priority(lt::piece_index_t(i), lt::download_priority_t(4));
    }
}

// Memory windows use bytes, leaving room for startup/index probes and in-flight
// blocks. Only selected pieces are downloaded. Previously evicted pieces must
// be rechecked before libtorrent will request them again (public 2.x API).
static void recover_memory_range(const std::shared_ptr<TorrentNode>& node, int first, int last) {
    if (!node->memory) return;
    bool missing = node->memory->needs_recheck();
    for (int p = first; p <= last; ++p) {
        if (!node->memory->contains(p) && node->handle.have_piece(lt::piece_index_t(p))) { missing = true; break; }
    }
    if (!missing) return;
    std::lock_guard<std::mutex> lock(node->memory_window_mutex);
    auto now = std::chrono::steady_clock::now();
    if (now - node->last_memory_recheck < std::chrono::seconds(2)) return;
    auto status = node->handle.status();
    if (status.state == lt::torrent_status::checking_files || status.state == lt::torrent_status::checking_resume_data) return;
    node->last_memory_recheck = now;
    std::vector<lt::peer_info> peers;
    node->handle.get_peer_info(peers);
    for (auto const& peer : peers) node->memory_reconnect.push_back(remote_peer_endpoint(peer));
    node->handle.force_recheck();
}

static void apply_node_window(const std::shared_ptr<TorrentNode>& node, int target, int first, int last, int count) {
    if (!node->memory) { apply_streaming_window(node->handle, target, first, last, count); return; }
    auto ti = node->handle.torrent_file();
    if (!ti) return;
    const int piece_size = ti->piece_length();
    const int ahead = std::max(1, int(node->memory->limit / 4 / piece_size));
    const int edge = std::max(1, int(std::min<std::size_t>(8 * 1024 * 1024, node->memory->limit / 16) / piece_size));
    {
        std::lock_guard<std::mutex> lock(node->memory_window_mutex);
        std::set<int> wanted;
        for (int p = target; p <= last && p < target + ahead; ++p) wanted.insert(p);
        for (int p = first; p <= last && p < first + edge; ++p) wanted.insert(p);
        for (int p = std::max(first, last - edge + 1); p <= last; ++p) wanted.insert(p);
        {
            std::lock_guard<std::mutex> cache_lock(node->memory->mutex);
            for (auto const& reader : node->memory->readers) wanted.insert(reader.first);
            node->memory->pinned = wanted;
        }
        std::vector<std::pair<lt::piece_index_t, lt::download_priority_t>> changes;
        for (int p : node->memory_priorities)
            if (!wanted.count(p)) changes.emplace_back(lt::piece_index_t(p), lt::dont_download);
        for (int p : wanted)
            if (!node->memory_priorities.count(p)) changes.emplace_back(lt::piece_index_t(p), lt::top_priority);
        node->handle.clear_piece_deadlines();
        node->handle.prioritize_pieces(changes);
        node->memory_priorities = std::move(wanted);
        // Limit deadline messages; the rest of the read-ahead remains wanted.
        for (int p = target; p <= last && p < target + std::min(ahead, 32); ++p) node->handle.set_piece_deadline(lt::piece_index_t(p), (p - target) * 40);
        for (int p = first; p <= last && p < first + std::min(edge, 4); ++p) node->handle.set_piece_deadline(lt::piece_index_t(p), 0);
        for (int p = std::max(first, last - std::min(edge, 4) + 1); p <= last; ++p) node->handle.set_piece_deadline(lt::piece_index_t(p), 0);
    }
    recover_memory_range(node, target, target);
}

extern "C" void torrent_set_memory_storage(TorrentSession session, int enabled, int limit_mib) {
    if (!session) return;
    auto ctx = static_cast<SessionContext*>(session);
    ctx->memory_limit_mib.store(std::max(128, std::min(512, limit_mib)));
    ctx->memory_only.store(enabled != 0);
}

extern "C" int torrent_is_memory_only(TorrentSession session, int id) {
    auto node = get_node(static_cast<SessionContext*>(session), id);
    return node && node->memory ? 1 : 0;
}

extern "C" long long torrent_memory_used(TorrentSession session, int id) {
    auto node = get_node(static_cast<SessionContext*>(session), id);
    return node && node->memory ? static_cast<long long>(node->memory->size()) : 0;
}

extern "C" TorrentSession torrent_init() {
    SessionContext* ctx = new SessionContext();
    
    lt::settings_pack pack;
    pack.set_str(lt::settings_pack::user_agent, "qBittorrent/4.6.0");
    pack.set_bool(lt::settings_pack::enable_dht, true);
    pack.set_bool(lt::settings_pack::enable_lsd, true);
    pack.set_bool(lt::settings_pack::enable_upnp, true);
    pack.set_bool(lt::settings_pack::enable_natpmp, true);
    pack.set_int(lt::settings_pack::active_downloads, -1);
    pack.set_int(lt::settings_pack::active_seeds, -1);
    pack.set_int(lt::settings_pack::active_limit, -1);
    pack.set_int(lt::settings_pack::connections_limit, 800);
    
    // Streaming-optimized: aggressive peer discovery + fast connections
    pack.set_int(lt::settings_pack::request_timeout, 8);
    pack.set_int(lt::settings_pack::peer_timeout, 15);
    pack.set_int(lt::settings_pack::whole_pieces_threshold, 2);
    // Strict end-game forbids the redundant requests that rescue a piece stalled
    // on one slow peer. For bulk downloading that's the right trade; for streaming
    // a single stuck piece at the play head is the whole failure, so pay the
    // bandwidth and let other peers race it.
    pack.set_bool(lt::settings_pack::strict_end_game_mode, false);
    // A long request queue is why re-prioritization feels laggy: a new deadline
    // can't take effect until the already-queued requests drain. Keep it short so
    // the play head can actually preempt.
    pack.set_int(lt::settings_pack::request_queue_time, 1);
    pack.set_bool(lt::settings_pack::announce_to_all_tiers, true);
    pack.set_bool(lt::settings_pack::announce_to_all_trackers, true);
    
    // FAST STARTUP: more aggressive peer connections
    pack.set_int(lt::settings_pack::torrent_connect_boost, 100); // burst connections on new torrent
    pack.set_int(lt::settings_pack::connection_speed, 200);       // TCP connects per second
    pack.set_int(lt::settings_pack::max_out_request_queue, 500);  // more outstanding requests
    pack.set_int(lt::settings_pack::max_allowed_in_request_queue, 250);
    pack.set_bool(lt::settings_pack::allow_multiple_connections_per_ip, true);
    pack.set_int(lt::settings_pack::handshake_timeout, 5);
#if (defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE) || defined(__ANDROID__)
    // Phones: 800 peers and 200 connection attempts/s keep the radio awake and
    // the network thread busy (heat, battery) long after a stream has enough
    // bandwidth. 200 peers still saturate a phone link; the start-up burst
    // (torrent_connect_boost) is unchanged so time-to-first-frame holds.
    pack.set_int(lt::settings_pack::connections_limit, 200);
    pack.set_int(lt::settings_pack::connection_speed, 50);
#endif
    
    pack.set_str(lt::settings_pack::dht_bootstrap_nodes,
        "dht.transmissionbt.com:6881,"
        "router.bittorrent.com:6881,"
        "router.utorrent.com:6881,"
        "dht.aelitis.com:6881");

    lt::session_params params(pack);
    params.disk_io_constructor = [registry = ctx->memory_registry](lt::io_context& io,
        lt::settings_interface const& settings, lt::counters& counters) {
        return std::make_unique<opal::StreamingDisk>(io, settings, counters, registry);
    };
    ctx->ses = new lt::session(std::move(params));
    for (const char* t : DEFAULT_TRACKERS) ctx->extra_trackers.emplace_back(t);
    return ctx;
}

// Replace the injected tracker list. `newline_separated` is one announce URL per
// line (blank lines ignored) — exactly what trackers_pure.serializeZ() emits.
// Validation (scheme, host, dedupe, cap) already happened in Zig, where it is
// unit-tested; this only splits and stores. Passing NULL or an empty string
// restores the baked-in DEFAULT_TRACKERS rather than leaving a torrent with none.
extern "C" void torrent_set_extra_trackers(TorrentSession session, const char* newline_separated) {
    if (!session) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);

    std::vector<std::string> parsed;
    if (newline_separated) {
        std::istringstream in(newline_separated);
        std::string line;
        while (std::getline(in, line)) {
            if (!line.empty() && line.back() == '\r') line.pop_back();
            if (!line.empty()) parsed.push_back(line);
        }
    }
    if (parsed.empty()) {
        for (const char* t : DEFAULT_TRACKERS) parsed.emplace_back(t);
    }

    std::lock_guard<std::mutex> lk(ctx->mtx);
    ctx->extra_trackers.swap(parsed);
}

static int add_magnet(TorrentSession, const char*, const char*, bool);
extern "C" int torrent_add_magnet(TorrentSession session, const char* url, const char* path) {
    return add_magnet(session, url, path, false);
}
extern "C" int torrent_restore_magnet(TorrentSession session, const char* url, const char* path) {
    return add_magnet(session, url, path, true);
}

static int add_magnet(TorrentSession session, const char* magnet_url, const char* save_path, bool paused) {
    if (!session || !magnet_url || !save_path) return -1;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    
    lt::error_code ec;
    lt::add_torrent_params atp = lt::parse_magnet_uri(magnet_url, ec);
    if (ec) {
        // Always surfaced: a rejected magnet is otherwise indistinguishable
        // from a duplicate in Opal's logs (and iOS has no debug build of this).
        std::cerr << "Failed to parse magnet: " << ec.message() << std::endl;
        return -1;
    }
    
    atp.save_path = save_path;
    atp.flags |= lt::torrent_flags::duplicate_is_error;

    // Re-opening a magnet that is already in the session (e.g. restored paused
    // from the last run) plays that transfer instead of failing as a duplicate.
    if (!paused) {
        std::lock_guard<std::mutex> lk(ctx->mtx);
        for (auto& [id, existing] : ctx->torrents) {
            if (!existing || !existing->alive || !existing->handle.is_valid()) continue;
            if (!hashes_match(atp.info_hashes, existing->handle.info_hashes())) continue;
            existing->handle.resume();
            return id;
        }
    }

    const bool memory_only = ctx->memory_only.load();
    // Fast-Lane Metadata Injection: reuse cached .torrent if available
    std::ostringstream ss;
    ss << atp.info_hashes.get_best();
    std::string cached_path = std::string(save_path) + "/" + ss.str() + ".torrent";
    
    if (!memory_only) {
        lt::error_code ec2;
        auto cached_ti = std::make_shared<lt::torrent_info>(cached_path, ec2);
        if (!ec2 && cached_ti && cache_matches(atp, *cached_ti)) {
            atp.ti = cached_ti;
        } else if (!ec2) {
            // A cache that parses but does not match is worse than none: add_torrent
            // rejects the whole add, so the magnet becomes permanently unplayable.
            // Every cache written before write_metadata_cache existed is in exactly
            // that state, so delete it — the correct one is rewritten on the next
            // poll, and the add proceeds as a plain magnet in the meantime.
            std::remove(cached_path.c_str());
        }
        const lt::info_hash_t expected_hashes = atp.info_hashes;
        load_fastresume(resume_path_for_cache(cached_path), expected_hashes, save_path, atp);
    }
    auto node = std::make_shared<TorrentNode>();
    if (memory_only) {
        node->memory = std::make_shared<opal::MemoryStorage>(std::size_t(ctx->memory_limit_mib.load()) * 1024 * 1024);
        atp.flags |= lt::torrent_flags::default_dont_download;
        atp.flags &= ~lt::torrent_flags::auto_managed;
        atp.flags &= ~lt::torrent_flags::paused;
        if (atp.ti) atp.file_priorities.assign(atp.ti->num_files(), lt::dont_download);
        std::lock_guard<std::mutex> lock(ctx->memory_registry->mutex);
        atp.save_path = (std::filesystem::absolute(save_path) /
            (".opal-memory-" + std::to_string(ctx->memory_registry->next++))).lexically_normal().generic_string();
        node->memory_path = atp.save_path;
        ctx->memory_registry->entries[atp.save_path] = node->memory;
        // Finishing the current RAM window must not disconnect its seeds.
        lt::settings_pack settings;
        settings.set_bool(lt::settings_pack::close_redundant_connections, false);
        ctx->ses->apply_settings(settings);
    }
    if (paused) {
        atp.flags |= lt::torrent_flags::paused;
        atp.flags &= ~lt::torrent_flags::auto_managed;
    }
    {
        std::lock_guard<std::mutex> lk(ctx->mtx);
        node->handle = ctx->ses->add_torrent(atp, ec);
    }
    if (ec && node->memory) {
        std::lock_guard<std::mutex> lock(ctx->memory_registry->mutex);
        ctx->memory_registry->entries.erase(atp.save_path);
    }
    node->cached_path = cached_path;
    node->ready_flag = false;
    node->alive = true;
    node->last_deadline_piece = -1;
    
    if (!ec && node->handle.is_valid()) {
        // DON'T use sequential_download — it conflicts with our deadline-based
        // streaming window. Deadlines tell libtorrent to fetch pieces from the
        // FASTEST peers, while sequential forces them from ORDERED peers.
        // The apply_streaming_window() function handles playback ordering.
        
        // Add popular public trackers for better peer discovery (live list when
        // Zig has fetched one, else the baked-in offline set).
        add_extra_trackers(ctx, node);


        // If we have cached metadata, immediately set up initial streaming window.
        // Keyed on atp.ti, which is set only when the cache matched the magnet.
        if (atp.ti) {
            node->ready_flag = !node->memory;
            // Initial deadlines will be set on first torrent_poll/ensure_streaming_buffer call
        }
    }
    
    if (ec) {
        std::cerr << "add_torrent failed: " << ec.message() << std::endl;
        return -1;
    }

    // STABLE-ID model: assign a monotonic id that is NEVER reused or
    // renumbered. torrent_remove() erases the entry, but next_id only ever
    // increases, so external id holders (players, UI) stay valid across deletes.
    std::lock_guard<std::mutex> lk(ctx->mtx);
    int id = ctx->next_id++;
    ctx->torrents[id] = node;
    return id;
}

extern "C" int torrent_add_file(TorrentSession session, const char* torrent_path, const char* save_path) {
    if (!session || !torrent_path || !save_path) return -1;
    SessionContext* ctx = static_cast<SessionContext*>(session);

    lt::error_code ec;
    lt::add_torrent_params atp;

    // Unlike a magnet, a .torrent file carries the metadata inline — parse it
    // straight into atp.ti (the same idiom the magnet path uses for its cached
    // metadata fast-lane). A parse failure means a corrupt/non-torrent file.
    lt::error_code ec_parse;
    auto ti = std::make_shared<lt::torrent_info>(torrent_path, ec_parse);
    if (ec_parse) {
#ifdef TORRENT_WRAPPER_DEBUG
        std::cerr << "Failed to parse .torrent: " << ec_parse.message() << std::endl;
#endif
        return -1;
    }
    atp.ti = ti;
    atp.save_path = save_path;
    atp.flags |= lt::torrent_flags::duplicate_is_error;

    // Same metadata cache location the magnet path uses, keyed by infohash, so a
    // later magnet add for this same torrent hits the fast-lane.
    std::ostringstream ss;
    ss << ti->info_hashes().get_best();
    std::string cached_path = std::string(save_path) + "/" + ss.str() + ".torrent";
    const lt::info_hash_t expected_hashes = ti->info_hashes();
    const bool memory_only = ctx->memory_only.load();
    if (!memory_only) load_fastresume(resume_path_for_cache(cached_path), expected_hashes, save_path, atp);

    auto node = std::make_shared<TorrentNode>();
    if (memory_only) {
        node->memory = std::make_shared<opal::MemoryStorage>(std::size_t(ctx->memory_limit_mib.load()) * 1024 * 1024);
        atp.flags |= lt::torrent_flags::default_dont_download;
        atp.flags &= ~lt::torrent_flags::auto_managed;
        atp.flags &= ~lt::torrent_flags::paused;
        if (atp.ti) atp.file_priorities.assign(atp.ti->num_files(), lt::dont_download);
        std::lock_guard<std::mutex> lock(ctx->memory_registry->mutex);
        atp.save_path = (std::filesystem::absolute(save_path) /
            (".opal-memory-" + std::to_string(ctx->memory_registry->next++))).lexically_normal().generic_string();
        node->memory_path = atp.save_path;
        ctx->memory_registry->entries[atp.save_path] = node->memory;
        // Finishing the current RAM window must not disconnect its seeds.
        lt::settings_pack settings;
        settings.set_bool(lt::settings_pack::close_redundant_connections, false);
        ctx->ses->apply_settings(settings);
    }
    {
        std::lock_guard<std::mutex> lk(ctx->mtx);
        node->handle = ctx->ses->add_torrent(atp, ec);
    }
    if (ec && node->memory) {
        std::lock_guard<std::mutex> lock(ctx->memory_registry->mutex);
        ctx->memory_registry->entries.erase(atp.save_path);
    }
    node->cached_path = cached_path;
    // Metadata is present from the first instant — no fetch phase to wait on.
    node->ready_flag = !node->memory;
    node->alive = true;
    node->last_deadline_piece = -1;

    if (!ec && node->handle.is_valid()) {
        // Same injected list as the magnet path — a .torrent's own tracker list
        // is often stale/dead.
        add_extra_trackers(ctx, node);
    }

    if (ec) return -1;

    // STABLE-ID model: same monotonic, never-reused id space as torrent_add_magnet.
    std::lock_guard<std::mutex> lk(ctx->mtx);
    int id = ctx->next_id++;
    ctx->torrents[id] = node;
    return id;
}

extern "C" int torrent_count(TorrentSession session) {
    if (!session) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    std::lock_guard<std::mutex> lk(ctx->mtx);
    // Callers use this only as an UPPER BOUND for `for (i in 0..count) if
    // (torrent_is_alive(i))` loops. Return next_id so every live id (id < next_id)
    // is covered; erased/never-issued ids cheaply report not-alive via get_node's
    // map miss, so dead-id iteration is bounded work, not an unbounded leak.
    return ctx->next_id;
}

extern "C" int torrent_checkpoint(TorrentSession session) {
    if (!session) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    std::vector<std::shared_ptr<TorrentNode>> snap;
    {
        std::lock_guard<std::mutex> lk(ctx->mtx);
        snap.reserve(ctx->torrents.size());
        for (auto const& item : ctx->torrents) snap.push_back(item.second);
    }
    // save_resume_data() is the portable libtorrent API: 2.0 (Ubuntu 24.04)
    // exposes only this asynchronous form, while 2.1 added get_resume_data().
    // Queue every request first, then drain matching alerts under ONE bounded
    // deadline. Checkpointing runs on Opal's torrent watchdog, never the UI,
    // and no other wrapper component consumes the session alert queue.
    std::vector<std::shared_ptr<TorrentNode>> pending;
    pending.reserve(snap.size());
    for (auto const& node : snap) {
        try {
            if (!node || node->memory || !node->alive || !node->handle.is_valid()
                || !node->handle.need_save_resume_data()) continue;
            node->handle.save_resume_data();
            pending.push_back(node);
        } catch (...) {}
    }

    int saved = 0;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(750);
    while (!pending.empty()) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) break;
        const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now);
        if (ctx->ses->wait_for_alert(remaining) == nullptr) break;

        std::vector<lt::alert*> alerts;
        ctx->ses->pop_alerts(&alerts);
        for (lt::alert* alert : alerts) {
            const lt::torrent_handle* completed = nullptr;
            const lt::add_torrent_params* data = nullptr;
            if (auto* ok = lt::alert_cast<lt::save_resume_data_alert>(alert)) {
                completed = &ok->handle;
                data = &ok->params;
            } else if (auto* failed = lt::alert_cast<lt::save_resume_data_failed_alert>(alert)) {
                completed = &failed->handle;
            }
            if (!completed) continue;

            for (std::size_t i = 0; i < pending.size(); ++i) {
                if (pending[i]->handle != *completed) continue;
                if (data && save_fastresume(pending[i], *data)) ++saved;
                pending.erase(pending.begin() + static_cast<std::ptrdiff_t>(i));
                break;
            }
        }
    }
    return saved;
}

extern "C" void torrent_get_name(TorrentSession session, int torrent_id, char* out_name, int max_len) {
    if (!session || torrent_id < 0 || !out_name || max_len <= 0) return;
    out_name[0] = '\0';
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;

    try {
        if (node->alive && node->handle.is_valid()) {
            std::string name = node->handle.status().name;
            if (name.empty()) name = "Fetching Metadata...";
            std::strncpy(out_name, name.c_str(), max_len);
            out_name[max_len - 1] = '\0';
        }
    } catch(...) {
        std::strncpy(out_name, "Error", max_len);
        out_name[max_len - 1] = '\0';
    }
}

extern "C" int torrent_get_infohash(TorrentSession session, int torrent_id, char* out, int out_len) {
    if (!session || torrent_id < 0 || !out || out_len <= 0) return -1;
    out[0] = '\0';
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return -1;

    try {
        if (!node->alive || !node->handle.is_valid()) return -1;
        // Same stringification as the .torrent cache filename in
        // torrent_add_magnet (info_hashes.get_best() → 40 lowercase hex chars).
        // Available straight from the magnet — no metadata required.
        std::ostringstream ss;
        ss << node->handle.info_hashes().get_best();
        std::string hex = ss.str();
        if (hex.empty() || static_cast<int>(hex.size()) >= out_len) return -1;
        std::strncpy(out, hex.c_str(), out_len);
        out[out_len - 1] = '\0';
        return 0;
    } catch(...) {
        return -1;
    }
}

extern "C" int torrent_get_identity_magnet(TorrentSession session, int torrent_id, char* out, int out_len) {
    if (!session || torrent_id < 0 || !out || out_len <= 0) return -1;
    out[0] = '\0';
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return -1;

    try {
        if (!node->alive || !node->handle.is_valid()) return -1;
        auto const hashes = node->handle.info_hashes();
        std::ostringstream ss;
        ss << "magnet:?";
        bool have = false;
        if (hashes.has_v1()) {
            ss << "xt=urn:btih:" << hashes.v1;
            have = true;
        }
        if (hashes.has_v2()) {
            if (have) ss << '&';
            ss << "xt=urn:btmh:1220" << hashes.v2;
            have = true;
        }
        std::string identity = ss.str();
        if (!have || static_cast<int>(identity.size()) >= out_len) return -1;
        std::strncpy(out, identity.c_str(), out_len);
        out[out_len - 1] = '\0';
        return 0;
    } catch(...) {
        return -1;
    }
}

extern "C" int torrent_poll(TorrentSession session, int torrent_id, int target_file_idx, char* out_path, int path_max_len, float* out_progress, int* out_dl_rate, int* out_seeds) {
    if (!session || torrent_id < 0) return -1;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return -1;

    try {
        if (!node->alive || !node->handle.is_valid()) return -1;

        lt::torrent_status st = node->handle.status();

        if (out_progress) *out_progress = st.progress;
        if (out_dl_rate) *out_dl_rate = st.download_rate;
        if (out_seeds) *out_seeds = st.num_seeds;

        if (!st.has_metadata) return 0;

        std::shared_ptr<const lt::torrent_info> ti = node->handle.torrent_file();
        if (!ti) return 0;
        
        // Save metadata to cache if not exists
        std::ifstream test_f(node->cached_path);
        if (!node->memory && !test_f.good()) {
            try {
                write_metadata_cache(node->cached_path, *ti);
            } catch(...) {}
        }
        
        lt::file_storage const& files = file_layout(*ti);
        int active_idx = target_file_idx;
        
        if (active_idx < 0) {
            std::int64_t largest_size = 0;
            for (int i = 0; i < files.num_files(); ++i) {
                if (files.file_size(lt::file_index_t(i)) > largest_size) {
                    largest_size = files.file_size(lt::file_index_t(i));
                    active_idx = i;
                }
            }
        }
        
        if (active_idx >= 0 && active_idx < files.num_files()) {
            int first_piece, last_piece, total_pieces;
            if (!get_file_piece_range(node->handle, active_idx, first_piece, last_piece, total_pieces))
                return 0;

            std::string full_path = st.save_path + "/" + torrent_file_path(node->handle, *ti, lt::file_index_t(active_idx));

            // ── Initial streaming window: deadline-based (NOT sequential) ──
            // Also re-apply if the file changed (ready_flag was reset by file_priority set)
            if (!node->ready_flag) {
                // Set deadlines on first 40 pieces for smooth startup
                apply_node_window(node, first_piece, first_piece, last_piece, 40);
                node->ready_flag = true;
                node->last_deadline_piece = first_piece;
            }

            if (out_path && path_max_len > 0) {
                std::strncpy(out_path, full_path.c_str(), path_max_len);
                out_path[path_max_len - 1] = '\0';
            }

            // Only need the FIRST piece to start mpv — the HTTP streaming proxy
            // handles back-pressure for subsequent pieces, so mpv won't read holes.
            bool first_piece_ready = first_piece < st.pieces.size() && st.pieces.get_bit(lt::piece_index_t(first_piece)) && (!node->memory || node->memory->contains(first_piece));
            return first_piece_ready ? 1 : 0;
        }

        return 0;
    } catch(...) {
        return -1;
    }
}

extern "C" int torrent_get_file_count(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;
    try {
        if (!node->alive || !node->handle.is_valid()) return 0;
        std::shared_ptr<const lt::torrent_info> ti = node->handle.torrent_file();
        if (!ti) return 0;
        return file_layout(*ti).num_files();
    } catch(...) { return 0; }
}

extern "C" void torrent_get_file_path(TorrentSession session, int torrent_id, int file_idx, char* out, int max_len) {
    if (!out || max_len <= 0) return;
    out[0] = '\0';
    if (!session) return;
    auto node = get_node(static_cast<SessionContext*>(session), torrent_id);
    if (!node || !node->alive || !node->handle.is_valid() || node->memory) return;
    try {
        auto ti = node->handle.torrent_file();
        if (!ti || file_idx < 0 || file_idx >= ti->num_files()) return;
        const std::string path = torrent_file_path(node->handle, *ti, lt::file_index_t(file_idx));
        if (path.size() >= static_cast<std::size_t>(max_len)) return;
        std::memcpy(out, path.c_str(), path.size() + 1);
    } catch (...) {}
}

extern "C" void torrent_get_file_name(TorrentSession session, int torrent_id, int file_idx, char* out_name, int max_len) {
    if (!session || torrent_id < 0 || !out_name || max_len <= 0) return;
    out_name[0] = '\0';
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;
    try {
        if (!node->alive || !node->handle.is_valid()) return;
        std::shared_ptr<const lt::torrent_info> ti = node->handle.torrent_file();
        if (!ti || file_idx < 0 || file_idx >= file_layout(*ti).num_files()) return;
        std::string path = torrent_file_path(node->handle, *ti, lt::file_index_t(file_idx));
        size_t last_slash = path.find_last_of("/\\");
        std::string name = (last_slash == std::string::npos) ? path : path.substr(last_slash + 1);
        std::strncpy(out_name, name.c_str(), max_len);
        out_name[max_len - 1] = '\0';
    } catch(...) {
        std::strncpy(out_name, "Error", max_len);
        out_name[max_len - 1] = '\0';
    }
}

extern "C" long long torrent_get_file_size(TorrentSession session, int torrent_id, int file_idx) {
    if (!session || torrent_id < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;
    try {
        if (!node->alive || !node->handle.is_valid()) return 0;
        std::shared_ptr<const lt::torrent_info> ti = node->handle.torrent_file();
        if (!ti || file_idx < 0 || file_idx >= file_layout(*ti).num_files()) return 0;
        return file_layout(*ti).file_size(lt::file_index_t(file_idx));
    } catch(...) { return 0; }
}

extern "C" void torrent_remove(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);

    try {
        // STABLE-ID model: drop the torrent from the session and ERASE its map
        // entry (freeing the dead node). Erasing a key does NOT renumber other
        // keys and next_id is never rewound, so the id is retired forever and
        // other id holders are not corrupted — a later get_node(id) simply
        // returns nullptr (reads as not-alive), same as the old dead slot.
        std::lock_guard<std::mutex> lk(ctx->mtx);
        auto it = ctx->torrents.find(torrent_id);
        if (it == ctx->torrents.end()) return;
        auto node = it->second;
        node->alive = false;
        if (node->read_stream.is_open()) node->read_stream.close();
        node->read_stream_file_idx = -1;
        if (node->memory) {
            node->memory->clear();
            std::lock_guard<std::mutex> registry_lock(ctx->memory_registry->mutex);
            ctx->memory_registry->entries.erase(node->memory_path);
        }
        if (node->handle.is_valid()) {
            ctx->ses->remove_torrent(node->handle);
        }
        ctx->torrents.erase(it);
        if (node->memory && std::none_of(ctx->torrents.begin(), ctx->torrents.end(),
            [](auto const& item) { return bool(item.second->memory); })) {
            lt::settings_pack settings;
            settings.set_bool(lt::settings_pack::close_redundant_connections, true);
            ctx->ses->apply_settings(settings);
        }
    } catch(...) {}
}

extern "C" int torrent_is_alive(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;
    try {
        return (node->alive && node->handle.is_valid()) ? 1 : 0;
    } catch(...) {}
    return 0;
}

// SAFETY: torrent_destroy is INTENTIONALLY UNWIRED — no .zig caller invokes it.
// The session (and its background threads) is deliberately leaked at process
// exit; the OS reclaims everything, which is cheaper and race-free than an
// in-process teardown.
//
// MUST NOT be called while ANY reader / proxy thread may still touch the ctx.
// It does `delete ctx->ses` / `delete ctx`, so a concurrent torrent_read_bytes
// (or a remote streaming read) holding this ctx would dereference freed memory
// → use-after-free. The `closing` latch below (checked in get_node) stops NEW
// readers from acquiring a node, but it does NOT drain readers already past
// get_node. A genuinely safe teardown would: (1) set `closing`, (2) block until
// every in-flight reader has finished (refcount / quiescence barrier), THEN
// (3) delete. Until that drain exists, DO NOT wire this into any caller.
extern "C" void torrent_destroy(TorrentSession session) {
    if (!session) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    // Latch teardown so get_node() stops handing out nodes. NOTE: insufficient
    // on its own — see the SAFETY note; readers already past get_node are not
    // drained here.
    ctx->closing.store(true, std::memory_order_release);
    try {
        delete ctx->ses;
    } catch(...) {}
    delete ctx;
}

extern "C" void torrent_set_file_priority(TorrentSession session, int torrent_id, int file_idx, int priority) {
    if (!session || torrent_id < 0) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;

    try {
        if (node->alive && node->handle.is_valid()) {
            // RAM streams use piece windows; enabling a whole file would fill
            // the cache with data far ahead of playback.
            if (!node->memory) node->handle.file_priority(lt::file_index_t(file_idx), lt::download_priority_t(priority));
            // When setting max priority, reset ready_flag so torrent_poll
            // re-applies the streaming deadline window for this file
            if (priority == 7) {
                node->ready_flag = false;
                node->last_deadline_piece = -1;
            }
        }
    } catch(...) {}
}

extern "C" float torrent_get_file_progress(TorrentSession session, int torrent_id, int file_idx) {
    if (!session || torrent_id < 0) return 0.0f;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0.0f;

    try {
        if (node->alive && node->handle.is_valid()) {
            std::vector<std::int64_t> progress;
            node->handle.file_progress(progress, lt::torrent_handle::piece_granularity);
            
            if (file_idx >= 0 && (size_t)file_idx < progress.size()) {
                std::shared_ptr<const lt::torrent_info> ti = node->handle.torrent_file();
                if (ti) {
                    std::int64_t total = file_layout(*ti).file_size(lt::file_index_t(file_idx));
                    if (total > 0) {
                        return (float)progress[file_idx] / (float)total;
                    }
                }
            }
        }
    } catch(...) {}
    return 0.0f;
}

// Global download cap, in BYTES per second. 0 = unlimited.
//
// It used to translate "no limit" into -1. That is the convention for
// torrent_handle::set_download_limit(), but NOT for the settings_pack key this
// function writes -- settings_pack.hpp is explicit: "A value of 0 means
// unlimited." A negative value is not a documented input at all; it reaches the
// bandwidth manager as a negative quota, which does not mean "no ceiling", it
// means the limiter has nothing to hand out. So every user who picked "No Limit"
// in Settings > Network, the footer cycle, or the Transfers row was choosing a
// setting that throttled them to a trickle -- the opposite of the label, and
// invisible because the UI happily showed "No Limit" the whole time.
extern "C" void torrent_set_download_limit(TorrentSession session, int limit_bytes_per_sec) {
    if (!session) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    try {
        lt::settings_pack pack;
        pack.set_int(lt::settings_pack::download_rate_limit, limit_bytes_per_sec > 0 ? limit_bytes_per_sec : 0);
        ctx->ses->apply_settings(pack);
    } catch(...) {}
}

// Route peer/tracker traffic through a proxy.
//
// The session had NO proxy configuration at all, while `proxy_url` sat in
// Settings > Network, was persisted to config, and was read by nothing —
// anywhere. Someone on a network that blocks BitTorrent would set it and see
// no change and no explanation. This is the torrent half of making it mean
// something.
//
// `scheme` is socks5 / socks4 / http; anything else clears the proxy. Hostname
// resolution is pushed to the proxy (proxy_hostnames) so a DNS-level block on
// the local resolver cannot leak the lookup, and the proxy is applied to peers
// AND trackers — a proxy that covered trackers only would still expose every
// peer connection.
extern "C" void torrent_set_proxy(TorrentSession session, const char* scheme,
                                  const char* host, int port,
                                  const char* user, const char* pass) {
    if (!session) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    try {
        lt::settings_pack pack;
        int type = lt::settings_pack::none;
        const bool have_auth = user && *user && pass && *pass;
        if (scheme && host && *host && port > 0) {
            if (std::strcmp(scheme, "socks5") == 0)
                type = have_auth ? lt::settings_pack::socks5_pw : lt::settings_pack::socks5;
            else if (std::strcmp(scheme, "socks4") == 0)
                type = lt::settings_pack::socks4;
            else if (std::strcmp(scheme, "http") == 0)
                type = have_auth ? lt::settings_pack::http_pw : lt::settings_pack::http;
        }
        pack.set_int(lt::settings_pack::proxy_type, type);
        if (type != lt::settings_pack::none) {
            pack.set_str(lt::settings_pack::proxy_hostname, host);
            pack.set_int(lt::settings_pack::proxy_port, port);
            if (have_auth) {
                pack.set_str(lt::settings_pack::proxy_username, user);
                pack.set_str(lt::settings_pack::proxy_password, pass);
            }
            pack.set_bool(lt::settings_pack::proxy_hostnames, true);
            pack.set_bool(lt::settings_pack::proxy_peer_connections, true);
            pack.set_bool(lt::settings_pack::proxy_tracker_connections, true);
        }
        ctx->ses->apply_settings(pack);
    } catch(...) {}
}

extern "C" int torrent_get_piece_map(TorrentSession session, int torrent_id, char* out_map, int max_len) {
    if (!session || torrent_id < 0 || !out_map || max_len <= 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;

    try {
        if (node->alive && node->handle.is_valid()) {
            // status()/pieces read happens OUTSIDE ctx->mtx (get_node released it);
            // libtorrent's handle is internally synchronized.
            lt::torrent_status st = node->handle.status();
            int num_pieces = st.pieces.size();
            if (num_pieces <= 0) { out_map[0] = '\0'; return 0; }

            // Reserve one byte for the NUL terminator so the buffer stays a valid
            // C-string for any caller that treats it as one.
            int cap = max_len - 1;
            if (cap <= 0) { out_map[0] = '\0'; return 0; }

            // Emit a PROPORTIONAL map of `n_out` bytes ('1' = have, '0' = not).
            // footer.zig (the only consumer) draws a single buffered-fill bar of
            // width (count of '1') / n_out and never uses per-byte positions, so
            // what matters is the have RATIO, not where the '1's sit. We set the
            // number of '1' bytes to round(n_out * have / num_pieces). This fixes
            // the old >cap truncation (which mis-reported large torrents by mapping
            // only their first `cap` pieces) AND keeps the bar proportional while
            // downloading — an all-or-nothing per-bucket rule would under-report
            // scattered progress until whole ranges complete. For num_pieces <= cap
            // this equals have/num_pieces, identical (as a count) to the old 1:1 map.
            int n_out = num_pieces < cap ? num_pieces : cap;
            long long have = 0;
            for (int p = 0; p < num_pieces; ++p) {
                if (st.pieces.get_bit(lt::piece_index_t(p)) && (!node->memory || node->memory->contains(p))) ++have;
            }
            int ones = (int)(((long long)n_out * have + num_pieces / 2) / num_pieces); // rounded
            if (ones > n_out) ones = n_out;
            for (int k = 0; k < n_out; ++k) out_map[k] = (k < ones) ? '1' : '0';
            out_map[n_out] = '\0';
            return n_out;
        }
    } catch(...) {}
    out_map[0] = '\0';
    return 0;
}

// ─── STREAMING ENGINE: Deadline-based sliding window ───
// Called every frame during playback. Maintains a 20-piece read-ahead window
// with graduated deadlines so libtorrent fetches from the fastest peers.
extern "C" int torrent_ensure_streaming_buffer(TorrentSession session, int torrent_id, int file_idx, double percent_pos) {
    if (!session || torrent_id < 0 || file_idx < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;

    try {
        if (!node->alive || !node->handle.is_valid()) return 0;

        int first_piece, last_piece, total_pieces;
        if (!get_file_piece_range(node->handle, file_idx, first_piece, last_piece, total_pieces))
            return 0;

        int current_piece_offset = static_cast<int>((percent_pos / 100.0) * total_pieces);
        int current_piece = first_piece + std::max(0, std::min(current_piece_offset, total_pieces - 1));

        // Only update deadlines if playback moved to a new piece (avoid spamming libtorrent)
        // HTTP offsets are authoritative for RAM streams. Time percentages
        // can point behind mpv's read-ahead or into the wrong part of VBR media.
        if (!node->memory && current_piece != node->last_deadline_piece) {
            apply_node_window(node, current_piece, first_piece, last_piece, 40);
            node->last_deadline_piece = current_piece;
        }

        // Check if we have the next 3 pieces — enough read-ahead so mpv doesn't stutter.
        // query_pieces is the piece bitfield only. The default status() asks for
        // every field and blocks until the libtorrent thread answers.
        lt::torrent_status st = node->handle.status(lt::torrent_handle::query_pieces);
        bool needs_buffer = false;
        for (int i = 0; i < 3 && (current_piece + i) <= last_piece; ++i) {
            if (current_piece + i >= st.pieces.size() || !st.pieces.get_bit(lt::piece_index_t(current_piece + i))
                || (node->memory && !node->memory->contains(current_piece + i))) {
                needs_buffer = true;
                break;
            }
        }
        
        return needs_buffer ? 1 : 0;
    } catch (...) {}
    
    return 0;
}

// ─── SEEK PRIORITIZER: Instant piece fetching at seek target ───
// Called when user drags the seekbar. Clears old deadlines and immediately
// prioritizes pieces at the new position with deadline=0 (fetch NOW).
extern "C" void torrent_seek_prioritize(TorrentSession session, int torrent_id, int file_idx, double percent_pos) {
    if (!session || torrent_id < 0 || file_idx < 0) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;

    try {
        if (!node->alive || !node->handle.is_valid()) return;

        int first_piece, last_piece, total_pieces;
        if (!get_file_piece_range(node->handle, file_idx, first_piece, last_piece, total_pieces))
            return;

        // Clear all existing deadlines — stop fetching old pieces urgently
        node->handle.clear_piece_deadlines();

        // Calculate target piece
        int target_offset = static_cast<int>((percent_pos / 100.0) * total_pieces);
        int target_piece = first_piece + std::max(0, std::min(target_offset, total_pieces - 1));

        // Aggressive window: 30 pieces with tight deadlines
        apply_node_window(node, target_piece, first_piece, last_piece, 30);

        // Update tracking
        node->last_deadline_piece = target_piece;

    } catch (...) {}
}

extern "C" void torrent_set_seek_hint(TorrentSession session, int torrent_id, int file_idx, long long byte_offset) {
    if (!session || torrent_id < 0 || file_idx < 0 || byte_offset < 0) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;

    try {
        if (!node->alive || !node->handle.is_valid()) return;

        int first_piece, last_piece, total_pieces;
        if (!get_file_piece_range(node->handle, file_idx, first_piece, last_piece, total_pieces)) return;

        auto ti = node->handle.torrent_file();
        if (!ti) return;
        const auto size = file_layout(*ti).file_size(lt::file_index_t(file_idx));
        if (size <= 0) return;

        const auto clamped = std::min<std::int64_t>(byte_offset, size - 1);
        const auto mapped = file_layout(*ti).map_file(lt::file_index_t(file_idx), clamped, 0);
        const int target_piece = std::max(first_piece, std::min(static_cast<int>(mapped.piece), last_piece));

        // A reconnect at the current play head needs no deadline churn. A real
        // jump drops urgent requests around the old cursor immediately.
        if (target_piece == node->last_deadline_piece) return;
        node->handle.clear_piece_deadlines();
        apply_node_window(node, target_piece, first_piece, last_piece, 30);
        node->last_deadline_piece = target_piece;
    } catch (...) {}
}

// ─── Seek-aware deadline primitives (planned in Zig) ───
// The offset → piece window, header/tail pins and stale-deadline set are
// computed by player/torrent_deadline_pure.zig. These two calls only expose the
// geometry it needs and execute its plan.

extern "C" int torrent_get_piece_geometry(TorrentSession session, int torrent_id, int file_idx,
                                          long long* out_file_offset, long long* out_file_size,
                                          int* out_piece_size, int* out_num_pieces) {
    if (!session || torrent_id < 0 || file_idx < 0) return -1;
    if (!out_file_offset || !out_file_size || !out_piece_size || !out_num_pieces) return -1;
    auto node = get_node(static_cast<SessionContext*>(session), torrent_id);
    if (!node) return -1;
    try {
        if (!node->alive || !node->handle.is_valid()) return -1;
        auto ti = node->handle.torrent_file();
        if (!ti) return -1;
        const lt::file_storage& files = file_layout(*ti);
        if (file_idx >= files.num_files()) return -1;
        *out_file_offset = files.file_offset(lt::file_index_t(file_idx));
        *out_file_size = files.file_size(lt::file_index_t(file_idx));
        *out_piece_size = ti->piece_length();
        *out_num_pieces = ti->num_pieces();
        return 0;
    } catch (...) {}
    return -1;
}

extern "C" int torrent_apply_piece_deadlines(TorrentSession session, int torrent_id, int clear_all,
                                             const int* reset_pieces, int reset_count,
                                             const int* pieces, const int* deadlines_ms, int count,
                                             int target_piece) {
    if (!session || torrent_id < 0 || count < 0 || reset_count < 0) return -1;
    if ((count > 0 && (!pieces || !deadlines_ms)) || (reset_count > 0 && !reset_pieces)) return -1;
    auto node = get_node(static_cast<SessionContext*>(session), torrent_id);
    if (!node) return -1;
    // RAM streams own a byte-budgeted window (apply_node_window); the caller
    // falls back to torrent_set_seek_hint for them.
    if (node->memory) return -1;
    try {
        if (!node->alive || !node->handle.is_valid()) return -1;
        auto ti = node->handle.torrent_file();
        if (!ti) return -1;
        const int n = ti->num_pieces();
        if (clear_all) {
            node->handle.clear_piece_deadlines();
        } else {
            // Stale cursor pieces go back to normal priority so the background
            // download continues without competing with the new window.
            for (int i = 0; i < reset_count; ++i) {
                const int p = reset_pieces[i];
                if (p < 0 || p >= n) continue;
                node->handle.reset_piece_deadline(lt::piece_index_t(p));
                node->handle.piece_priority(lt::piece_index_t(p), lt::default_priority);
            }
        }
        int applied = 0;
        for (int i = 0; i < count; ++i) {
            const int p = pieces[i];
            if (p < 0 || p >= n) continue;
            node->handle.set_piece_deadline(lt::piece_index_t(p), std::max(0, deadlines_ms[i]));
            node->handle.piece_priority(lt::piece_index_t(p), lt::top_priority);
            ++applied;
        }
        if (target_piece >= 0 && target_piece < n) node->last_deadline_piece = target_piece;
        return applied;
    } catch (...) {}
    return -1;
}

// ─── Transfer policy inputs ───

extern "C" int torrent_get_transfer_facts(TorrentSession session, int torrent_id, TorrentTransferFacts* out) {
    if (!session || torrent_id < 0 || !out) return -1;
    std::memset(out, 0, sizeof(*out));
    auto node = get_node(static_cast<SessionContext*>(session), torrent_id);
    if (!node) return -1;
    try {
        if (!node->alive || !node->handle.is_valid()) return -1;
        const auto st = node->handle.status();
        out->total_wanted = st.total_wanted;
        out->total_wanted_done = st.total_wanted_done;
        out->all_time_upload = st.all_time_upload;
        out->has_metadata = st.has_metadata ? 1 : 0;
        out->paused = (st.flags & lt::torrent_flags::paused) ? 1 : 0;
        out->has_error = st.errc ? 1 : 0;
        out->is_memory = node->memory ? 1 : 0;
        return 0;
    } catch (...) {}
    return -1;
}

extern "C" long long torrent_disk_free_bytes(const char* path) {
    if (!path || !*path) return -1;
    try {
        std::error_code ec;
        const auto info = std::filesystem::space(std::filesystem::path(path), ec);
        if (ec) return -1;
        return static_cast<long long>(info.available);
    } catch (...) {}
    return -1;
}

// ─── TORRENT MANAGEMENT ───

extern "C" void torrent_pause(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;
    try {
        if (node->alive && node->handle.is_valid()) node->handle.pause();
    } catch (...) {}
}

extern "C" void torrent_resume(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;
    try {
        if (node->alive && node->handle.is_valid()) node->handle.resume();
    } catch (...) {}
}

extern "C" int torrent_is_paused(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;
    try {
        if (!node->alive || !node->handle.is_valid()) return 0;
        auto flags = node->handle.flags();
        return (flags & lt::torrent_flags::paused) ? 1 : 0;
    } catch (...) {}
    return 0;
}

extern "C" int torrent_has_error(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;
    try {
        if (!node->alive || !node->handle.is_valid()) return 0;
        return node->handle.status().errc ? 1 : 0;
    } catch (...) {}
    return 0;
}

extern "C" void torrent_force_recheck(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;
    try {
        if (!node->alive || !node->handle.is_valid()) return;
        node->ready_flag = false;
        node->handle.force_recheck();
        node->handle.resume();
    } catch (...) {}
}

extern "C" int torrent_get_num_peers(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;
    try {
        if (!node->alive || !node->handle.is_valid()) return 0;
        return node->handle.status().num_peers;
    } catch (...) {}
    return 0;
}

// The torrent a player is streaming must never sit in libtorrent's auto-managed
// queue: abandoned smart-play attempts and background downloads filled the
// active slots and the playing movie stayed "queued" (paused + auto_managed).
extern "C" void torrent_set_streaming(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node || !node->alive || !node->handle.is_valid()) return;
    try {
        node->handle.unset_flags(lt::torrent_flags::auto_managed);
        node->handle.resume();
    } catch (...) {}
}

// One-line swarm/storage status for diagnostics (UI walk, logs): state,
// flags, peers/seeds, rates, error and save path.
extern "C" int torrent_debug_status(TorrentSession session, int torrent_id, char* out, int out_len) {
    if (!session || torrent_id < 0 || !out || out_len <= 0) return 0;
    out[0] = 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node || !node->alive || !node->handle.is_valid()) return 0;
    try {
        lt::torrent_status st = node->handle.status(lt::torrent_handle::query_save_path);
        const auto f = st.flags;
        int n = std::snprintf(out, out_len, "state=%d paused=%d upload_mode=%d auto=%d peers=%d seeds=%d dl=%d done=%lld err=%s mem=%d path=%s",
            static_cast<int>(st.state), (f & lt::torrent_flags::paused) ? 1 : 0, (f & lt::torrent_flags::upload_mode) ? 1 : 0,
            (f & lt::torrent_flags::auto_managed) ? 1 : 0, st.num_peers, st.num_seeds, st.download_payload_rate,
            static_cast<long long>(st.total_wanted_done), st.errc ? st.errc.message().c_str() : "none", node->memory ? 1 : 0, st.save_path.c_str());
        return n > 0 ? 1 : 0;
    } catch (...) {}
    return 0;
}

extern "C" int torrent_get_upload_rate(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;
    try {
        if (!node->alive || !node->handle.is_valid()) return 0;
        return node->handle.status().upload_rate;
    } catch (...) {}
    return 0;
}

// Bytes verified so far. The stall watchdog needs BYTES, not the float progress
// torrent_poll reports: on a 20 GB torrent a 0..1 float barely moves across a
// whole piece, which reads as "no progress" and would trip a false stall.
extern "C" long long torrent_get_downloaded(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;
    try {
        if (!node->alive || !node->handle.is_valid()) return 0;
        return static_cast<long long>(node->handle.status().total_done);
    } catch (...) {}
    return 0;
}

// Force an immediate re-announce to every tracker, plus a DHT announce.
//
// ignore_min_interval is deliberate and is the whole point: the tracker just
// told us to wait (typically 30 min), and waiting 30 minutes is not an option
// when the thing that stalled is a film someone is watching. The CALLER is
// responsible for not abusing this — the minimum interval, exponential backoff
// and attempt cap live in torrent_stall_pure.zig, where they are unit-tested.
extern "C" void torrent_force_reannounce(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;
    try {
        if (!node->alive || !node->handle.is_valid()) return;
        // seconds=0 (now), idx=-1 (all trackers).
        node->handle.force_reannounce(0, -1, lt::torrent_handle::ignore_min_interval);
        // A dead tracker set is exactly when the DHT is the only way out.
        node->handle.force_dht_announce();
    } catch (...) {}
}

extern "C" long long torrent_get_total_size(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;
    try {
        if (!node->alive || !node->handle.is_valid()) return 0;
        auto ti = node->handle.torrent_file();
        if (ti) return ti->total_size();
    } catch (...) {}
    return 0;
}

// ─── HTTP STREAMING PROXY SUPPORT ───

extern "C" int torrent_get_piece_size(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;
    try {
        if (!node->alive || !node->handle.is_valid()) return 0;
        auto ti = node->handle.torrent_file();
        if (ti) return ti->piece_length();
    } catch (...) {}
    return 0;
}

extern "C" long long torrent_get_file_offset(TorrentSession session, int torrent_id, int file_idx) {
    if (!session || torrent_id < 0 || file_idx < 0) return -1;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return -1;
    try {
        if (!node->alive || !node->handle.is_valid()) return -1;
        auto ti = node->handle.torrent_file();
        if (!ti || file_idx >= file_layout(*ti).num_files()) return -1;
        return file_layout(*ti).file_offset(lt::file_index_t(file_idx));
    } catch (...) {}
    return -1;
}

extern "C" void torrent_cancel_reads(TorrentSession session, int torrent_id) {
    if (!session || torrent_id < 0) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;
    node->read_generation.fetch_add(1, std::memory_order_acq_rel);
}

// Bounded block-read: waits until pieces covering [offset..offset+buf_len) for
// the given file are downloaded, then reads from disk. Returns bytes read, 0 at
// EOF, -1 on a permanent error, or -2 when cancelled / its 15-second no-progress
// deadline expires. This retains back-pressure without pinning a proxy worker or
// application shutdown indefinitely.
extern "C" int torrent_read_bytes(TorrentSession session, int torrent_id, int file_idx,
                                   long long offset, char* out_buf, int buf_len) {
    if (!session || torrent_id < 0 || file_idx < 0 || !out_buf || buf_len <= 0) return -1;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return -1;
    const std::uint64_t read_generation = node->read_generation.load(std::memory_order_acquire);

    try {
        {
            std::lock_guard<std::mutex> lk(ctx->mtx);
            if (!node->alive || !node->handle.is_valid()) return -1;
        }

        auto ti = node->handle.torrent_file();
        if (!ti) return -1;

        const lt::file_storage& files = file_layout(*ti);
        if (file_idx >= files.num_files()) return -1;

        std::int64_t file_size = files.file_size(lt::file_index_t(file_idx));
        if (offset < 0) return -1;
        if (offset >= file_size) return 0; // EOF

        // Clamp read to file bounds
        int to_read = buf_len;
        if (offset + to_read > file_size) to_read = static_cast<int>(file_size - offset);

        // Map file offset to torrent piece indices
        int piece_size = ti->piece_length();
        if (piece_size <= 0) return -1;

        // File offset within the torrent (multi-file torrents have per-file offsets)
        auto pm_start = files.map_file(lt::file_index_t(file_idx), offset, 0);
        auto pm_end = files.map_file(lt::file_index_t(file_idx), offset + to_read - 1, 0);
        int first_piece = static_cast<int>(pm_start.piece);
        int last_piece = static_cast<int>(pm_end.piece);
        opal::MemoryReadPin read_pin(node->memory, first_piece);
        if (node->memory) {
            to_read = std::min(to_read, piece_size - pm_start.start);
            last_piece = first_piece;
            torrent_set_seek_hint(session, torrent_id, file_idx, offset);
            recover_memory_range(node, first_piece, last_piece);
        }

        // Set high-priority deadlines on needed pieces
        for (int p = first_piece; p <= last_piece; ++p) {
            node->handle.set_piece_deadline(lt::piece_index_t(p), 0);
            node->handle.piece_priority(lt::piece_index_t(p), lt::download_priority_t(7));
        }

        // Wait for the pieces. status()/liveness are read under ctx->mtx so a
        // concurrent torrent_remove() can't tear the handle down mid-access; the
        // lock is released during the sleep so add/remove aren't starved.
        //
        // The old timeout here was 30s, after which this returned -1 and the HTTP
        // proxy simply STOPPED WRITING mid-body — having already promised a
        // Content-Length. ffmpeg cannot distinguish a read error from end-of-file
        // (demux_lavf.c collapses both to AVERROR_EOF), so mpv concluded the file
        // had ended and gave up for good. That is why downloading more never
        // rescued a stalled stream: the demuxer was already dead.
        //
        // A bounded wait is safe (mpv is designed to wait on a slow stream), and
        // a deliberately short body drives its reconnect path. Wait only until
        // the recovery deadline, and re-arm periodically — libtorrent converts a
        // deadline to an ABSOLUTE time point, so a stale one stops being urgent.
        const int POLL_MS = 25;
        const int REARM_EVERY = 2000 / POLL_MS;          // re-assert the deadline every 2s
        const int MAX_WAIT_MS = 15 * 1000;               // hard no-progress recovery deadline
        const int MAX_ATTEMPTS = MAX_WAIT_MS / POLL_MS;

        bool ready = false;
        for (int attempt = 0; attempt < MAX_ATTEMPTS && !ready; ++attempt) {
            if (node->read_generation.load(std::memory_order_acquire) != read_generation) return -2;
            {
                std::lock_guard<std::mutex> lk(ctx->mtx);
                if (!node->alive || !node->handle.is_valid()) return -1;
                bool all_ready = true;
                for (int p = first_piece; p <= last_piece; ++p) {
                    // have_piece() instead of status().pieces: the latter allocates
                    // the whole piece bitfield, 40x/sec, per connection.
                    if (!node->handle.have_piece(lt::piece_index_t(p)) || (node->memory && !node->memory->contains(p))) { all_ready = false; break; }
                }
                ready = all_ready;

                if (!ready && attempt > 0 && (attempt % REARM_EVERY) == 0) {
                    for (int p = first_piece; p <= last_piece; ++p) {
                        node->handle.set_piece_deadline(lt::piece_index_t(p), 0);
                    }
                }
            }
            if (!ready && node->memory) {
                recover_memory_range(node, first_piece, last_piece);
                std::lock_guard<std::mutex> lock(node->memory_window_mutex);
                if (!node->memory_reconnect.empty()) {
                    auto status = node->handle.status();
                    if (status.state != lt::torrent_status::checking_files && status.state != lt::torrent_status::checking_resume_data) {
                        for (auto const& peer : node->memory_reconnect) node->handle.connect_peer(peer);
                        node->memory_reconnect.clear();
                    }
                }
            }
            if (!ready) std::this_thread::sleep_for(std::chrono::milliseconds(POLL_MS));
        }
        if (!ready) return -2;

        // Cancellation may race with the final readiness observation. Avoid a
        // disk read for a proxy that is already being torn down.
        if (node->read_generation.load(std::memory_order_acquire) != read_generation) return -2;

        if (node->memory) {
            return node->memory->read(first_piece, pm_start.start, to_read, out_buf, true) ? to_read : -2;
        }

        // Read from disk via a persistent stream kept on the node — opened once
        // per (node,file_index) and reused across chunks instead of reopening
        // an ifstream on every 512KB request.
        {
            std::lock_guard<std::mutex> lk(ctx->mtx);
            if (!node->alive || !node->handle.is_valid()) return -1;

            if (!node->read_stream.is_open() || node->read_stream_file_idx != file_idx) {
                if (node->read_stream.is_open()) node->read_stream.close();
                lt::torrent_status st = node->handle.status();
                std::string full_path = st.save_path + "/" + torrent_file_path(node->handle, *ti, lt::file_index_t(file_idx));
                node->read_stream.clear();
                node->read_stream.open(full_path, std::ios::binary);
                if (!node->read_stream.is_open()) return -1;
                node->read_stream_file_idx = file_idx;
            }

            node->read_stream.clear(); // clear any prior EOF/fail bits before seeking
            node->read_stream.seekg(offset, std::ios::beg);
            node->read_stream.read(out_buf, to_read);
            return static_cast<int>(node->read_stream.gcount());
        }

    } catch (...) {}
    return -1;
}


// ══════════════════════════════════════════════════════════
// Byte-range streaming primitives
//
// These exist because the readiness gate has to reason in BYTES. A container's
// index sits at a byte offset (MKV Cues, MP4 moov), and a piece count is the
// wrong unit for it: "the last 5 pieces" is 5 MB on a 1 MB-piece torrent and
// 80 MB on a 16 MB-piece one.
// ══════════════════════════════════════════════════════════

// Map a byte range within a file to the inclusive piece range covering it.
// Returns false when the range is empty / out of bounds / metadata is missing.
static bool map_range_to_pieces(const std::shared_ptr<TorrentNode>& node, int file_idx,
                                long long offset, long long len,
                                int& first_piece, int& last_piece) {
    if (!node || !node->handle.is_valid() || file_idx < 0 || len <= 0 || offset < 0) return false;
    auto ti = node->handle.torrent_file();
    if (!ti) return false;

    const lt::file_storage& files = file_layout(*ti);
    if (file_idx >= files.num_files()) return false;

    std::int64_t file_size = files.file_size(lt::file_index_t(file_idx));
    if (file_size <= 0 || offset >= file_size) return false;

    long long end = offset + len;
    if (end > file_size) end = file_size;

    first_piece = static_cast<int>(files.map_file(lt::file_index_t(file_idx), offset, 0).piece);
    last_piece  = static_cast<int>(files.map_file(lt::file_index_t(file_idx), end - 1, 0).piece);
    return last_piece >= first_piece;
}

extern "C" int torrent_range_ready(TorrentSession session, int torrent_id, int file_idx,
                                   long long offset, long long len) {
    if (!session) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;

    try {
        if (!node->alive || !node->handle.is_valid()) return 0;

        int first_piece = 0, last_piece = 0;
        if (!map_range_to_pieces(node, file_idx, offset, len, first_piece, last_piece)) return 0;

        // One status snapshot contains the complete piece bitfield. Calling
        // The per-piece accessor performs one synchronous round trip
        // to libtorrent's session thread for every iteration. During startup that
        // put the UI thread to sleep dozens of times per frame and made the player
        // controls appear dead while a torrent was buffering.
        lt::torrent_status st = node->handle.status();
        for (int p = first_piece; p <= last_piece; ++p) {
            if (p < 0 || p >= st.pieces.size()
                || !st.pieces.get_bit(lt::piece_index_t(p)) || (node->memory && !node->memory->contains(p))) return 0;
        }
        return 1;
    } catch (...) {}
    return 0;
}

extern "C" int torrent_range_progress(TorrentSession session, int torrent_id, int file_idx,
                                      long long offset, long long len) {
    if (!session) return 0;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return 0;

    try {
        if (!node->alive || !node->handle.is_valid()) return 0;

        int first_piece = 0, last_piece = 0;
        if (!map_range_to_pieces(node, file_idx, offset, len, first_piece, last_piece)) return 0;

        int total = last_piece - first_piece + 1;
        if (total <= 0) return 0;
        // As above, inspect a single coherent snapshot instead of making a
        // blocking session-thread call for every piece in the range.
        lt::torrent_status st = node->handle.status();
        int have = 0;
        for (int p = first_piece; p <= last_piece; ++p) {
            if (p >= 0 && p < st.pieces.size()
                && st.pieces.get_bit(lt::piece_index_t(p)) && (!node->memory || node->memory->contains(p))) ++have;
        }
        return static_cast<int>((static_cast<long long>(have) * 100) / total);
    } catch (...) {}
    return 0;
}

extern "C" void torrent_prioritize_range(TorrentSession session, int torrent_id, int file_idx,
                                         long long offset, long long len, int deadline_ms, int step_ms) {
    if (!session) return;
    SessionContext* ctx = static_cast<SessionContext*>(session);
    auto node = get_node(ctx, torrent_id);
    if (!node) return;

    try {
        std::lock_guard<std::mutex> lk(ctx->mtx);
        if (!node->alive || !node->handle.is_valid()) return;

        int first_piece = 0, last_piece = 0;
        if (!map_range_to_pieces(node, file_idx, offset, len, first_piece, last_piece)) return;

        if (node->memory) {
            auto ti = node->handle.torrent_file();
            const int max_pieces = std::max(1, int(node->memory->limit / 2 / ti->piece_length()));
            last_piece = std::min(last_piece, first_piece + max_pieces - 1);
            std::lock_guard<std::mutex> window_lock(node->memory_window_mutex);
            std::lock_guard<std::mutex> cache_lock(node->memory->mutex);
            for (int p = first_piece; p <= last_piece; ++p) { node->memory->pinned.insert(p); node->memory_priorities.insert(p); }
        }

        // Priorities FIRST, then deadlines. libtorrent's prioritize_pieces() calls
        // remove_time_critical_pieces(), so setting a priority AFTER a deadline
        // silently drops that deadline. (Setting a deadline already forces the
        // piece to top priority, so the explicit call is belt-and-braces for the
        // case where the piece was previously priority 0.)
        std::vector<std::pair<lt::piece_index_t, lt::download_priority_t>> prios;
        prios.reserve(static_cast<size_t>(last_piece - first_piece + 1));
        for (int p = first_piece; p <= last_piece; ++p) {
            prios.emplace_back(lt::piece_index_t(p), lt::download_priority_t(7));
        }
        node->handle.prioritize_pieces(prios);

        // Then the deadlines, in ONE turn: the first deadline cancels outstanding
        // non-critical requests, so dripping these in from separate calls would
        // thrash the request pipeline.
        const int dl = deadline_ms < 0 ? 0 : deadline_ms;
        // Graduated: later pieces in the range are due later, so the first
        // bytes (probe / playhead) are not starved by a big range pinned beside them.
        const int step = step_ms < 0 ? 0 : step_ms;
        for (int p = first_piece; p <= last_piece; ++p) {
            node->handle.set_piece_deadline(lt::piece_index_t(p), dl + (p - first_piece) * step);
        }
    } catch (...) {}
}
