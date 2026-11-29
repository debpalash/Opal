#!/usr/bin/env python3
"""Fresh-profile category actions with optional public podcast and ComicFury playback checks."""
import argparse
import io
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import threading
import time
import unittest
from urllib.parse import urlencode, urlsplit
import wave
import test_setup_token_live as live

LIVE_PROVIDERS = False
WINDOWED = False

class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path == '/rotating.xml':
            ticket = self.server.audio_ticket
            body = (f'<rss><channel><title>Field Notes</title><item>'
                    f'<guid isPermaLink="false">field-notes-17</guid>'
                    f'<title>Inside the listening room</title><pubDate>Wed, 12 Mar 2025 10:00:00 GMT</pubDate>'
                    f'<itunes:duration>120</itunes:duration>'
                    f'<enclosure type="audio/wav" url="{self.server.base}/recording.wav?ticket={ticket}"/>'
                    f'</item></channel></rss>').encode()
            kind = 'application/rss+xml'
        elif urlsplit(self.path).path == '/recording.wav':
            if self.path.partition('?ticket=')[2] != self.server.audio_ticket:
                self.send_error(403)
                return
            self.server.accepted_ticket = self.server.audio_ticket
            output = io.BytesIO()
            with wave.open(output, 'wb') as wav:
                wav.setparams((1, 1, 8000, 0, 'NONE', ''))
                wav.writeframes(bytes([128]) * (120 * 8000))
            data = output.getvalue()
            start = 0
            range_header = self.headers.get('Range')
            if range_header:
                start = int(range_header.removeprefix('bytes=').partition('-')[0])
                if start >= len(data):
                    self.send_error(416)
                    return
            self.send_response(206 if range_header else 200)
            self.send_header('Content-Type', 'audio/wav')
            self.send_header('Accept-Ranges', 'bytes')
            if range_header:
                self.send_header('Content-Range', f'bytes {start}-{len(data)-1}/{len(data)}')
            self.send_header('Content-Length', str(len(data) - start))
            self.end_headers()
            try:
                self.wfile.write(data[start:])
            except (ConnectionResetError, BrokenPipeError):
                pass
            return
        elif urlsplit(self.path).path == '/feed.xml':
            base = self.server.base
            body = (f"<rss><channel><title>Fixture podcast</title><item><title>Fixture episode</title>"
                    f"<enclosure url='{base}/cover.jpg' type='image/jpeg'/>"
                    f"<enclosure url='{base}/silence.wav' type='audio/wav'/></item></channel></rss>").encode()
            kind = 'application/rss+xml'
        elif urlsplit(self.path).path in ('/missing.xml', '/gone.xml', '/long.xml', '/temporary.xml'):
            target = {'/missing.xml': '/missing.mp3', '/gone.xml': '/gone.mp3',
                      '/long.xml': '/silence.wav?ticket=' + 'a' * 3000,
                      '/temporary.xml': '/temporary.wav'}[self.path]
            body = (f'<rss><channel><title>Fixture</title><item><title>{self.path[1:-4]} episode</title>'
                    f'<enclosure type="audio/mpeg" url="{self.server.base}{target}"/>'
                    '</item></channel></rss>').encode()
            kind = 'application/rss+xml'
        elif urlsplit(self.path).path in ('/missing.mp3', '/gone.mp3'):
            self.server.missing_requests += 1
            self.send_error(410 if self.path == '/gone.mp3' else 404)
            return
        elif urlsplit(self.path).path == '/linux-outlaws.xml':
            body = (b'<rss><channel><title>Linux Outlaws</title><item><title>Linux Outlaws 370</title>'
                    b'<enclosure type="audio/mpeg" url="http://content.sixgun.org/linuxoutlaws370.mp3"/>'
                    b'</item></channel></rss>')
            kind = 'application/rss+xml'
        elif urlsplit(self.path).path in ('/silence.wav', '/temporary.wav'):
            if self.path == '/temporary.wav':
                self.server.temporary_requests += 1
                if self.server.temporary_requests == 1:
                    self.send_error(503)
                    return
            if '?' in self.path and self.path != '/silence.wav?ticket=' + 'a' * 3000:
                self.send_error(403)
                return
            output = io.BytesIO()
            with wave.open(output, 'wb') as wav:
                wav.setnchannels(1)
                wav.setsampwidth(2)
                wav.setframerate(8000)
                wav.writeframes(b'\0\0' * 80000)
            body = output.getvalue()
            kind = 'audio/wav'
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

class CategoryActions(unittest.TestCase):
    def setUp(self):
        self.fixture = ThreadingHTTPServer(('127.0.0.1', 0), Fixture)
        self.fixture.base = f'http://127.0.0.1:{self.fixture.server_port}'
        self.fixture.audio_ticket = 'first-' + 'a' * 3000
        self.fixture.accepted_ticket = None
        self.fixture.missing_requests = 0
        self.fixture.temporary_requests = 0
        threading.Thread(target=self.fixture.serve_forever, daemon=True).start()
        self.addCleanup(self.fixture.server_close)
        self.addCleanup(self.fixture.shutdown)
        self.opal = live.IsolatedOpal(self)
        self.addCleanup(self.opal.stop)
        profile = self.opal.config_root / 'opal'
        sources = profile / 'plugins' / 'sources'
        sources.mkdir(parents=True)
        (sources / 'comicfury.json').write_text(json.dumps({'base': 'https://comicfury.com'}))
        (sources / 'podcast-waveform.json').write_text(json.dumps({'feed': self.fixture.base + '/feed.xml'}))
        with live.database(profile / 'opal.db') as db:
            db.execute("CREATE TABLE config(key TEXT PRIMARY KEY,value TEXT NOT NULL DEFAULT '')")
            db.executemany('INSERT INTO config VALUES(?,?)', [('web_port', str(live.PORT)), ('web_bind', 'loopback'), ('search_sources', '32'), ('auto_download_subs', '0'), ('playback_volume', '0'), ('content_cache_enabled', '0')])
            if WINDOWED:
                db.executemany('INSERT INTO config VALUES(?,?)', [('web_remote', '1'), ('onboarded', '1')])
        token = self.opal.start(windowed=WINDOWED)
        account = live.register('category-fixture', host=self.opal.loopback_authority, setup_token=token)
        self.assertEqual(account.status, 200, account.body)
        self.headers = (('Cookie', account.session_cookie()),)

    def api(self, path, method='GET'):
        reply = live.request(method, '/api/' + path, host=self.opal.loopback_authority, extra_headers=self.headers)
        self.assertEqual(reply.status, 200, reply.body[:1024])
        return reply.json()

    def until(self, path, predicate, timeout=55):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            data = self.api(path)
            if predicate(data):
                return data
            time.sleep(.15)
        self.fail(f'{path} did not settle: {data}')

    def test_podcast_audio_selection_reaches_opal_decoder(self):
        self.api('podcasts/search?' + urlencode({'q': self.fixture.base + '/feed.xml'}))
        self.until('podcasts', lambda d: bool(d['results']) and not d.get('loading'))
        self.api('podcasts/episodes?idx=0')
        data = self.until('podcasts', lambda d: bool(d['episodes']) and not d.get('episodes_loading'))
        self.assertEqual(len(data['episodes']), 1)
        self.assertEqual(data['episodes'][0]['url'], self.fixture.base + '/silence.wav')
        self.api('podcasts/play?' + urlencode({'idx': 0, 'generation': data['generation']}), 'POST')
        self.until('status', lambda d: d.get('active') and d.get('dur', 0) > 0)
        print('Podcast fixture: real Opal decoder active, duration > 0; image enclosure skipped', flush=True)

    def play_test_feed(self, feed):
        self.api('podcasts/search?' + urlencode({'q': self.fixture.base + feed}))
        self.until('podcasts', lambda d: d['results'] and not d['loading'])
        self.api('podcasts/episodes?idx=0')
        data = self.until('podcasts', lambda d: d['selected'] == 0 and not d['episodes_loading'])
        self.assertEqual(len(data['episodes']), 1)
        self.api('podcasts/play?' + urlencode({'idx': 0, 'generation': data['generation']}), 'POST')
        return data['episodes'][0]['url']

    def test_missing_podcast_stops_after_one_request(self):
        for count, (feed, code) in enumerate((('/missing.xml', 404), ('/gone.xml', 410)), 1):
            with self.subTest(feed=feed):
                self.play_test_feed(feed)
                status = self.until('status', lambda d: str(code) in (d.get('error') or ''))
                self.assertTrue(status['podcast'])
                self.assertFalse(status['retryable'])
                self.assertEqual(status['alternate_label'], '')
                reply = live.request('POST', '/api/player/action?action=retry',
                                     host=self.opal.loopback_authority, extra_headers=self.headers)
                self.assertEqual(reply.status, 409)
                self.assertEqual(self.fixture.missing_requests, count)

    def test_temporary_podcast_outage_recovers(self):
        self.play_test_feed('/temporary.xml')
        status = self.until('status', lambda d: d.get('pos', 0) > .3)
        self.assertFalse(status.get('error'))
        self.assertGreaterEqual(self.fixture.temporary_requests, 2)

    def test_invalid_podcast_selections_leave_app_responsive(self):
        for query, status in (('', 400), ('idx=null', 400), ('idx=NaN', 400),
                              ('idx=-1', 400), ('idx=999999', 404)):
            with self.subTest(query=query):
                reply = live.request('GET', '/api/podcasts/episodes?' + query,
                                     host=self.opal.loopback_authority, extra_headers=self.headers)
                self.assertEqual(reply.status, status, reply.body)
                self.assertTrue(reply.json()['error'])
        self.play_test_feed('/feed.xml')
        self.until('status', lambda d: d.get('pos', 0) > .3)

    def test_corrupt_numeric_settings_survive_restart(self):
        self.opal.stop_process()
        with live.database(self.opal.config_root / 'opal' / 'opal.db') as db:
            db.executemany('INSERT OR REPLACE INTO config(key,value) VALUES(?,?)',
                           [('tts_speed', 'NaN'), ('drawer_width_px', 'inf'),
                            ('session_position', '1e200')])
        self.opal.start(require_setup=False, windowed=WINDOWED)
        settings = {row['name']: row['value'] for row in self.api('settings')['settings']}
        self.assertEqual(settings['tts_speed'], 100)
        self.play_test_feed('/feed.xml')
        self.until('status', lambda d: d.get('pos', 0) > .3)

    def test_long_podcast_enclosure_plays_intact(self):
        url = self.play_test_feed('/long.xml')
        self.assertEqual(url, self.fixture.base + '/silence.wav?ticket=' + 'a' * 3000)
        self.until('status', lambda d: d.get('pos', 0) > .3 and d.get('dur', 0) > 0)

    def test_signed_podcast_resume_survives_restart(self):
        self.play_test_feed('/rotating.xml')
        self.until('status', lambda d: d.get('pos', 0) > .3)
        self.api('player/action?action=seek&value=42', 'POST')
        self.until('status', lambda d: 35 <= d.get('pos', 0) < 65)
        profile_db = self.opal.config_root / 'opal' / 'opal.db'
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            with live.database(profile_db) as db:
                row = db.execute("SELECT item_id, deep_link FROM library_items "
                                 "WHERE kind='podcast' AND resume_secs >= 35").fetchone()
            if row:
                break
            time.sleep(.2)
        self.assertIsNotNone(row, 'Continue never received the podcast position')
        key, link = row
        self.assertTrue(key.startswith('opal://podcast/'))
        self.assertIn(key, link)
        self.assertNotIn('ticket=', link)
        self.opal.stop_process()
        self.fixture.audio_ticket = 'second-' + 'b' * 3000
        self.opal.start(require_setup=False, windowed=WINDOWED)
        self.play_test_feed('/rotating.xml')
        self.until('status', lambda d: d.get('pos', 0) >= 35, timeout=15)
        self.assertEqual(self.fixture.accepted_ticket, self.fixture.audio_ticket)

    def test_archived_podcast_episode_plays_from_legacy_feed(self):
        if not LIVE_PROVIDERS:
            self.skipTest('public archive playback requires --live-providers')
        self.api('podcasts/search?' + urlencode({'q': self.fixture.base + '/linux-outlaws.xml'}))
        self.until('podcasts', lambda d: d['results'] and not d['loading'])
        self.api('podcasts/episodes?idx=0')
        data = self.until('podcasts', lambda d: d['episodes'] and not d['episodes_loading'])
        self.api('podcasts/play?' + urlencode({'idx': 0, 'generation': data['generation']}), 'POST')
        status = self.until('status', lambda d: d.get('error') or d.get('pos', 0) > .3)
        self.assertFalse(status.get('error'), status.get('error'))
        self.assertGreater(status['dur'], 10000)

    def test_manual_podcast_archive_plays_same_episode(self):
        if not LIVE_PROVIDERS:
            self.skipTest('public archive playback requires --live-providers')
        self.play_test_feed('/long.xml')
        self.until('status', lambda d: d.get('pos', 0) > .3)
        self.api('player/action?action=source_fallback&value=false', 'POST')
        self.play_test_feed('/linux-outlaws.xml')
        status = self.until('status', lambda d: d.get('error') and d.get('alternate_label'))
        self.assertEqual(status['alternate_label'], 'Play archived recording')
        self.api('player/action?action=try_alternate', 'POST')
        status = self.until('status', lambda d: d.get('pos', 0) > .3 and d.get('dur', 0) > 10000)
        self.assertFalse(status.get('error'))
        self.assertEqual(status['title'], 'Linux Outlaws 370')

    def test_comicfury_public_search_action_keeps_browse_and_serves_png(self):
        if not LIVE_PROVIDERS:
            self.skipTest('real provider reading requires --live-providers')
        before = self.until('comics/results', lambda d: not d.get('loading'))
        self.api('unified_search?' + urlencode({'q': 'The Dragon in you'}))
        data = self.until('unified_search', lambda d: not d['loading'])
        rows = [r for r in data['results'] if r.get('provider') == 'comicfury']
        self.assertTrue(rows, data)
        row = next((r for r in rows if r['title'] == 'The Dragon in you'), rows[0])
        self.assertTrue(row.get('poster_url'), row)
        self.api('unified_search/play?' + urlencode({'generation': data['generation'], 'key': row['key']}), 'POST')
        reader = self.until('comics', lambda d: d.get('pages', 0) > 0 and d.get('downloaded', 0) > 0 and not d['loading'])
        after = self.api('comics/results')
        self.assertEqual(after['results'], before['results'])
        reply = live.request('GET', '/api/comics/page?i=0', host=self.opal.loopback_authority, extra_headers=self.headers)
        self.assertEqual(reply.status, 200)
        self.assertTrue(reply.body.startswith(b'\x89PNG\r\n\x1a\n'), reply.body[:40])
        print(f'ComicFury: {len(rows)} universal works; {reader["pages"]} reader pages; PNG {len(reply.body)} bytes; Browse preserved', flush=True)

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--binary', required=True)
    parser.add_argument('--port', type=int, default=41712)
    parser.add_argument('--live-providers', action='store_true')
    parser.add_argument('--desktop', action='store_true', help='exercise the windowed player and its default visualizer')
    args, rest = parser.parse_known_args()
    live.BINARY = Path(args.binary).resolve()
    live.PORT = args.port
    LIVE_PROVIDERS = args.live_providers
    WINDOWED = args.desktop
    unittest.main(argv=[__file__, *rest], verbosity=2)
