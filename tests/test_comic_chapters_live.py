#!/usr/bin/env python3
"""Chapter-to-chapter reading against a local Suwayomi fixture (live tier).

A series opens at its first chapter; next and previous follow chapter numbers
(a .5 extra sits in order, another group's copy of a chapter is skipped); the
web reader gets the same chapter list as the desktop drawer; stepping on does
not fetch the series list again; each chapter keeps its own reading position.
The profile is isolated; nothing is read from or written to the user's Opal."""
import argparse
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import struct
import threading
import time
import unittest
from urllib.parse import parse_qs, urlencode, urlsplit
import zlib
import test_setup_token_live as live

MANGA = 7


def png():
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)
    rows = b'\0' + b'\xff\0\0' * 2 + b'\0' + b'\0\xff\0' * 2
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 2, 2, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(rows)) + chunk(b'IEND', b'')


PIXELS = png()
# Newest first, as Suwayomi lists them. Chapter 3 is missing on this source,
# 2.5 is an extra, and index 5 is a second group's copy of chapter 2.
CHAPTERS = [
    {'id': 104, 'index': 4, 'name': 'Chapter 4', 'chapterNumber': 4.0, 'scanlator': 'Alpha', 'sourceOrder': 4},
    {'id': 105, 'index': 5, 'name': 'Chapter 2', 'chapterNumber': 2.0, 'scanlator': 'Beta', 'sourceOrder': 3},
    {'id': 103, 'index': 3, 'name': 'Chapter 2.5', 'chapterNumber': 2.5, 'scanlator': 'Alpha', 'sourceOrder': 2},
    {'id': 102, 'index': 2, 'name': 'Chapter 2', 'chapterNumber': 2.0, 'scanlator': 'Alpha', 'sourceOrder': 1},
    {'id': 101, 'index': 1, 'name': 'Chapter 1', 'chapterNumber': 1.0, 'scanlator': 'Alpha', 'sourceOrder': 0},
]


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        # AniList stand-in: the series asked about, finished at 6 chapters.
        if urlsplit(self.path).path != '/graphql':
            self.send_error(404)
            return
        asked = json.loads(self.rfile.read(int(self.headers.get('Content-Length', '0'))))['variables']['s']
        self.server.anilist_requests += 1
        self.server.anilist_asked.append(asked)
        if asked == 'Saga':
            # A western comic: AniList has no such manga, and says so with a 404.
            self.reply(json.dumps({'errors': [{'message': 'Not Found.', 'status': 404}], 'data': {'Media': None}}).encode(), 'application/json', 404)
            return
        media = {
            'siteUrl': 'https://anilist.co/manga/7', 'title': {'romaji': asked, 'english': None}, 'synonyms': [],
            'description': 'A band forms.<br><br>Then it <i>plays</i> &amp; tours.', 'genres': ['Drama', 'Music'],
            'status': 'FINISHED', 'chapters': 6, 'volumes': 1, 'averageScore': 81, 'startDate': {'year': 2001},
            'relations': {'edges': [{'relationType': 'ADAPTATION', 'node': {'type': 'ANIME', 'title': {'romaji': 'The Anime', 'english': None}}},
                                    {'relationType': 'SEQUEL', 'node': {'type': 'MANGA', 'title': {'romaji': 'The Sequel', 'english': None}}}]},
            'recommendations': {'nodes': [{'mediaRecommendation': {'type': 'MANGA', 'title': {'romaji': 'Another Band', 'english': None}}}]},
        }
        body = json.dumps({'data': {'Media': media}}).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def reply(self, body, kind, status=200):
        self.send_response(status)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == '/cv/search/':
            # ComicVine stand-in: answers only with the key set in Opal.
            query = parse_qs(urlsplit(self.path).query)
            self.server.comicvine_requests.append(query)
            if query.get('api_key') != ['cv-test-key']:
                self.reply(json.dumps({'error': 'Invalid API Key', 'status_code': 100, 'results': []}).encode(), 'application/json')
                return
            results = [{'name': 'Saga', 'aliases': 'Saga (Image)', 'start_year': '2012', 'count_of_issues': 66,
                        'publisher': {'name': 'Image'}, 'deck': 'Lovers on the run.', 'site_detail_url': 'https://comicvine.example/saga'}]
            self.reply(json.dumps({'error': 'OK', 'status_code': 1, 'results': results}).encode(), 'application/json')
            return
        # MangaThemesia stand-in: a series page, chapter pages, page images
        # that need the chapter as Referer.
        if path == '/manga/beck/':
            rows = ''.join(f'<li><a href="/beck-chapter-{n}/"><span class="chapternum">Chapter {n}</span></a></li>' for n in (3, 2, 1))
            self.reply(f'<html><body><div class="eplister"><ul class="chapterlist">{rows}</ul></div></body></html>'.encode(), 'text/html')
            return
        if path.startswith('/beck-chapter-'):
            n = path.strip('/').rsplit('-', 1)[1]
            imgs = ''.join(f'<img src="/img/{n}/{p}.png">' for p in range(3))
            self.reply(f'<html><body><div id="readerarea">{imgs}</div></body></html>'.encode(), 'text/html')
            return
        if path.startswith('/img/'):
            chapter = path.split('/')[2]
            if not (self.headers.get('Referer') or '').endswith(f'/beck-chapter-{chapter}/'):
                self.send_error(403)
                return
            self.server.page_requests['mt' + chapter] = self.server.page_requests.get('mt' + chapter, 0) + 1
            self.reply(PIXELS, 'image/png')
            return
        # Madara stand-in: the series page lists its chapters inline; page
        # images also need the chapter as Referer.
        if path == '/manga/blue/':
            rows = ''.join(f'<li class="wp-manga-chapter"><a href="{self.server.base}/manga/blue/chapter-{n}/">Chapter {n}</a></li>' for n in (3, 2, 1))
            self.reply(f'<html><body><div class="post-title"><h1>Blue Period</h1></div><ul>{rows}</ul></body></html>'.encode(), 'text/html')
            return
        if path.startswith('/manga/blue/chapter-'):
            n = path.strip('/').rsplit('-', 1)[1]
            imgs = ''.join(f'<div class="page-break"><img src="{self.server.base}/mimg/{n}/{p}.png"></div>' for p in range(3))
            self.reply(f'<html><body><div class="reading-content">{imgs}</div></body></html>'.encode(), 'text/html')
            return
        if path.startswith('/mimg/'):
            chapter = path.split('/')[2]
            if not (self.headers.get('Referer') or '').endswith(f'/manga/blue/chapter-{chapter}/'):
                self.send_error(403)
                return
            self.server.page_requests['md' + chapter] = self.server.page_requests.get('md' + chapter, 0) + 1
            self.reply(PIXELS, 'image/png')
            return
        prefix = f'/api/v1/manga/{MANGA}/'
        if not path.startswith(prefix):
            self.send_error(404)
            return
        tail = path[len(prefix):].split('/')
        if tail == ['chapters']:
            self.server.list_requests += 1
            body, kind = json.dumps(self.server.chapters, separators=(',', ':')).encode(), 'application/json'
        elif len(tail) == 2 and tail[0] == 'chapter':
            body, kind = json.dumps({'index': int(tail[1]), 'pageCount': 3}, separators=(',', ':')).encode(), 'application/json'
        elif len(tail) == 4 and tail[0] == 'chapter' and tail[2] == 'page':
            self.server.page_requests[tail[1]] = self.server.page_requests.get(tail[1], 0) + 1
            body, kind = PIXELS, 'image/png'
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class ChapterNavigation(unittest.TestCase):
    def setUp(self):
        self.fixture = ThreadingHTTPServer(('127.0.0.1', 0), Fixture)
        self.fixture.list_requests = 0
        # Per test, so one can add a chapter as a source would.
        self.fixture.chapters = [dict(c) for c in CHAPTERS]
        self.fixture.anilist_requests = 0
        self.fixture.anilist_asked = []
        self.fixture.comicvine_requests = []
        self.fixture.page_requests = {}
        threading.Thread(target=self.fixture.serve_forever, daemon=True).start()
        self.addCleanup(self.fixture.server_close)
        self.addCleanup(self.fixture.shutdown)
        self.opal = live.IsolatedOpal(self)
        self.addCleanup(self.opal.stop)
        profile = self.opal.config_root / 'opal'
        sources = profile / 'plugins' / 'sources'
        sources.mkdir(parents=True)
        base = f'http://127.0.0.1:{self.fixture.server_port}'
        # "About this series" asks the fixture, not AniList.
        os.environ['OPAL_ANILIST_URL'] = base + '/graphql'
        self.addCleanup(os.environ.pop, 'OPAL_ANILIST_URL', None)
        os.environ['OPAL_COMICVINE_URL'] = base + '/cv'
        # The MangaThemesia stand-in is a scraped site on loopback (Debug builds).
        os.environ['OPAL_ALLOW_LOOPBACK_DOWNLOAD'] = '1'
        self.addCleanup(os.environ.pop, 'OPAL_ALLOW_LOOPBACK_DOWNLOAD', None)
        self.addCleanup(os.environ.pop, 'OPAL_COMICVINE_URL', None)
        (sources / 'suwayomi.json').write_text(json.dumps({'base': base, 'source': '1', '_v': '1.0.0'}))
        (sources / 'mangathemesia.json').write_text(json.dumps({'base': base, '_v': '1.0.0'}))
        (sources / 'madara.json').write_text(json.dumps({'base': base, '_v': '1.0.0'}))
        self.base = base
        self.fixture.base = base
        with live.database(profile / 'opal.db') as db:
            db.execute("CREATE TABLE config(key TEXT PRIMARY KEY,value TEXT NOT NULL DEFAULT '')")
            db.executemany('INSERT INTO config VALUES(?,?)', [('web_port', str(live.PORT)), ('web_bind', 'loopback'), ('auto_download_subs', '0'), ('content_cache_enabled', '0')])
        token = self.opal.start()
        account = live.register('comic-chapters', host=self.opal.loopback_authority, setup_token=token)
        self.assertEqual(account.status, 200)
        self.headers = (('Cookie', account.session_cookie()),)

    def get(self, path):
        return live.request('GET', '/api/' + path, host=self.opal.loopback_authority, extra_headers=self.headers)

    def api(self, path):
        r = self.get(path)
        self.assertEqual(r.status, 200, r.body[:512])
        return r.json()

    def until(self, path, predicate, seconds=60):
        end = time.monotonic() + seconds
        data = None
        while time.monotonic() < end:
            data = self.api(path)
            if predicate(data):
                return data
            time.sleep(.1)
        self.fail(f'{path} did not settle: {str(data)[:800]}')

    def open(self, url):
        self.api('comics/load?' + urlencode({'url': url}))
        opened = self.until('comics', lambda d: d['url'] == url and not d['loading'] and (d['downloaded'] == d['pages'] > 0 or d.get('load_message')))
        self.assertEqual(opened['pages'], 3, opened)
        return opened

    def test_series_reads_chapter_to_chapter_in_number_order(self):
        series = f'suwayomi:{MANGA}'
        first = self.open(series)
        self.assertEqual(first['title'], 'Chapter 1')
        self.assertFalse(first['has_prev'])
        self.assertEqual(first['next_url'], series + '#ch=2')
        # The web reader gets the desktop drawer's rows: reading order, one
        # release per chapter, the extra in place.
        self.assertEqual([c['title'] for c in first['chapters']], ['Chapter 1', 'Chapter 2', 'Chapter 2.5', 'Chapter 4'])
        self.assertEqual([c['selected'] for c in first['chapters']], [True, False, False, False])
        self.assertEqual(first['chapters'][0]['url'], series)

        second = self.open(first['next_url'])
        self.assertEqual(second['title'], 'Chapter 2')
        self.assertEqual(second['prev_url'], series)
        self.assertEqual(second['next_url'], series + '#ch=3')
        extra = self.open(second['next_url'])
        self.assertEqual(extra['next_url'], series + '#ch=4')
        latest = self.open(extra['next_url'])
        self.assertFalse(latest['has_next'])
        self.assertEqual(latest['prev_url'], series + '#ch=3')
        # Stepping on reused the list published by the first chapter.
        self.assertEqual(self.fixture.list_requests, 1)

        # Back from chapter 2 is the series route, so chapter 1 keeps one place.
        self.open(series + '#ch=2')
        self.assertEqual(self.get('comics/progress?' + urlencode({'page': 2, 'url': series + '#ch=2'})).status, 200)
        self.until('comics', lambda d: d['current'] == 2)
        self.api('comics/close')
        self.until('comics', lambda d: d['pages'] == 0 and not d['loading'])
        self.assertEqual(self.open(series + '#ch=2')['current'], 2)
        self.assertEqual(self.open(series)['current'], 0)

    def test_read_chapters_are_marked_saved_and_continued_after(self):
        series = f'suwayomi:{MANGA}'
        first = self.open(series)
        self.assertEqual(first['series']['chapters'], 4)
        self.assertEqual(first['series']['read'], 0)
        # Chapter 3 is not on this source.
        self.assertEqual(first['series']['missing'], 1)
        self.assertEqual(first['series']['continue_url'], series)
        self.assertEqual({c['read'] for c in first['chapters']}, {''})

        # The last page finishes chapter 1; the next chapter is the one to continue.
        self.assertEqual(self.get('comics/progress?' + urlencode({'page': 2, 'url': series})).status, 200)
        done = self.until('comics', lambda d: d['chapters'] and d['chapters'][0]['read'] == 'finished')
        self.assertEqual(done['series']['read'], 1)
        self.assertEqual(done['series']['continue_url'], series + '#ch=2')

        # Part-way through chapter 2: it is marked with its page and continued.
        self.open(series + '#ch=2')
        self.assertEqual(self.get('comics/progress?' + urlencode({'page': 1, 'url': series + '#ch=2'})).status, 200)
        started = self.until('comics', lambda d: d['chapters'] and d['chapters'][1]['read'] == 'started')
        self.assertEqual((started['chapters'][1]['page'], started['chapters'][1]['page_count']), (1, 3))
        self.assertEqual(started['series']['continue_url'], series + '#ch=2')

        # Saved, not just remembered by the open list: a fresh open reads them back.
        self.api('comics/close')
        self.until('comics', lambda d: d['pages'] == 0 and not d['loading'])
        again = self.open(series + '#ch=4')
        self.assertEqual([c['read'] for c in again['chapters']], ['finished', 'started', '', ''])
        self.assertEqual(again['series']['continue_url'], series + '#ch=2')

    def test_chapter_end_names_the_next_chapter_and_a_series_card_continues(self):
        series = f'suwayomi:{MANGA}'
        first = self.open(series)
        self.assertEqual((first['series']['chapter_title'], first['series']['next_title']), ('Chapter 1', 'Chapter 2'))
        self.assertNotIn('gap_from', first['series'])
        # Chapter 3 is not on this source: the end of 2.5 says so before 4.
        extra = self.open(series + '#ch=3')
        self.assertEqual(extra['series']['next_title'], 'Chapter 4')
        self.assertEqual((extra['series']['gap_from'], extra['series']['gap_to']), (3, 3))
        latest = self.open(series + '#ch=4')
        self.assertEqual(latest['series']['next_title'], '')

        # A series card (continue=1) opens the chapter read last, at its page.
        self.open(series + '#ch=2')
        self.assertEqual(self.get('comics/progress?' + urlencode({'page': 1, 'url': series + '#ch=2'})).status, 200)
        self.until('comics', lambda d: d['chapters'] and d['chapters'][1]['read'] == 'started')
        self.api('comics/close')
        self.until('comics', lambda d: d['pages'] == 0 and not d['loading'])
        self.api('comics/load?' + urlencode({'url': series, 'continue': '1'}))
        resumed = self.until('comics', lambda d: d['url'] == series + '#ch=2' and not d['loading'] and d['downloaded'] == d['pages'] > 0)
        self.assertEqual(resumed['current'], 1)
        # Without continue=1 the series route still opens chapter 1.
        self.assertEqual(self.open(series)['title'], 'Chapter 1')

    def test_reading_shelf_lists_the_series_and_counts_new_and_unread_chapters(self):
        series = f'suwayomi:{MANGA}'
        self.assertEqual(self.api('comics/shelf')['items'], [])
        self.open(series + '#ch=2')
        self.assertEqual(self.get('comics/progress?' + urlencode({'page': 1, 'url': series + '#ch=2'})).status, 200)
        shelf = self.until('comics/shelf', lambda d: d['items'])
        item = shelf['items'][0]
        self.assertEqual((item['url'], item['continue_url'], item['last_title']), (series, series + '#ch=2', 'Chapter 2'))
        # After chapter 2 the source lists 2.5 and 4: unread, but they were
        # there when the series was read, so not new.
        self.assertEqual((item['new'], item['unread'], item['finished']), (0, 2, False))

        # The source adds chapter 5: a refresh counts it as new without opening the series.
        self.fixture.chapters.append({'id': 106, 'index': 6, 'name': 'Chapter 5', 'chapterNumber': 5.0, 'scanlator': 'Alpha', 'sourceOrder': 5})
        self.api('comics/shelf/refresh')
        fresh = self.until('comics/shelf', lambda d: not d['refreshing'] and d['items'][0]['unread'] == 3)
        self.assertEqual(fresh['items'][0]['new'], 1)

        # Removed from the shelf, and back once read again; what was read is kept.
        self.api('comics/shelf/hide?' + urlencode({'url': series}))
        self.assertEqual(self.api('comics/shelf')['items'], [])
        self.assertEqual(self.get('comics/progress?' + urlencode({'page': 2, 'url': series + '#ch=2'})).status, 200)
        back = self.until('comics/shelf', lambda d: d['items'] and d['items'][0]['finished'])
        # Reading the series again has seen chapter 5: still unread, no longer new.
        self.assertEqual((back['items'][0]['new'], back['items'][0]['unread']), (0, 3))

    def test_find_elsewhere_opens_the_series_at_the_chapter_looked_for(self):
        series = f'suwayomi:{MANGA}'
        self.open(series)
        found = self.api('comics/find?' + urlencode({'chapter': '4'}))
        self.assertTrue(found['query'])
        self.assertEqual(found['chapter'], 4)
        # The reader gives way to a search of every source.
        self.until('comics', lambda d: d['pages'] == 0 and not d['loading'])
        # Picking the series from the results opens chapter 4, and the route names it.
        self.api('comics/load?' + urlencode({'url': series}))
        picked = self.until('comics', lambda d: d['url'] == series + '#ch=4' and not d['loading'] and d['downloaded'] == d['pages'] > 0)
        self.assertEqual(picked['title'], 'Chapter 4')
        self.assertEqual(picked['prev_url'], series + '#ch=3')
        # Only that pick: the series route opens chapter 1 again after.
        self.assertEqual(self.open(series)['title'], 'Chapter 1')

    def test_the_end_of_the_newest_chapter_offers_newer_chapters_elsewhere(self):
        series = f'suwayomi:{MANGA}'
        self.assertEqual(self.open(series + '#ch=3')['series']['find_chapter'], 3)
        self.assertEqual(self.open(series + '#ch=4')['series']['find_chapter'], 5)
        self.assertNotIn('find_chapter', self.open(series)['series'])

    def test_about_this_series_comes_from_anilist_and_compares_chapter_counts(self):
        series = f'suwayomi:{MANGA}'
        # Opened from a card: its title names the series.
        self.api('comics/load?' + urlencode({'url': series, 'title': 'Beck'}))
        opened = self.until('comics', lambda d: d['url'] == series and not d['loading'] and d['downloaded'] == d['pages'] > 0)
        self.assertEqual(opened['title'], 'Beck · Chapter 1')
        about = self.until('comics/info', lambda d: d['status'] != 'loading')
        self.assertEqual(about['status'], 'found')
        self.assertEqual((about['series_status'], about['year'], about['chapters'], about['score']), ('Completed', 2001, 6, 81))
        self.assertEqual(about['genres'], 'Drama, Music')
        self.assertEqual(about['synopsis'], 'A band forms.\n\nThen it plays & tours.')
        # The source lists 4 of the series' 6 chapters.
        self.assertEqual(about['coverage'], 'AniList lists 6 chapters; this source has 4.')
        self.assertEqual([(r['relation'], r['title'], r['anime']) for r in about['related']],
                         [('Adaptation', 'The Anime', True), ('Sequel', 'The Sequel', False)])
        self.assertEqual([r['title'] for r in about['recommended']], ['Another Band'])
        # Asked once per series: the next chapter reuses it.
        self.open(series + '#ch=2')
        self.assertEqual(self.api('comics/info')['status'], 'found')
        self.assertEqual(self.fixture.anilist_requests, 1)

    def test_about_falls_back_to_comicvine_with_the_users_key(self):
        series = f'suwayomi:{MANGA}'
        # The tags a source adds are not part of the name asked about.
        self.api('comics/load?' + urlencode({'url': series, 'title': 'Saga [Official]'}))
        self.until('comics', lambda d: d['url'] == series and not d['loading'] and d['downloaded'] == d['pages'] > 0)
        # No key yet: only AniList is asked, and it does not know the series.
        self.assertEqual(self.until('comics/info', lambda d: d['status'] != 'loading')['status'], 'not_found')
        self.assertEqual(self.fixture.anilist_asked, ['Saga'])
        self.assertEqual(self.fixture.comicvine_requests, [])
        authority = self.opal.loopback_authority
        saved = live.request('POST', '/api/setup/comicvine', host=authority, origin='http://' + authority,
                             form={'key': 'cv-test-key'}, extra_headers=self.headers)
        self.assertEqual(saved.status, 200, saved.body[:300])
        self.assertTrue(self.api('setup')['has_comicvine'])
        # The key asks again; AniList still has nothing, so ComicVine answers.
        about = self.until('comics/info', lambda d: d['status'] not in ('loading', 'not_found'))
        self.assertEqual(about['status'], 'found', about)
        self.assertEqual((about['provider'], about['unit'], about['title'], about['publisher'], about['year'], about['chapters']),
                         ('ComicVine', 'issues', 'Saga', 'Image', 2012, 66))
        self.assertEqual(about['synopsis'], 'Lovers on the run.')
        self.assertEqual([r['title'] for r in about['aliases']], ['Saga (Image)'])
        self.assertEqual(len(self.fixture.comicvine_requests), 1)
        self.assertEqual(self.fixture.comicvine_requests[0]['query'], ['Saga'])
        self.assertNotIn('coverage', about)

    def test_the_next_chapter_is_downloaded_while_this_one_is_read(self):
        series = f'suwayomi:{MANGA}'
        self.open(series)
        # Chapter 1 is complete: chapter 2's three pages arrive in the background.
        self.until('comics', lambda d: d['next_ready'] == 3)
        self.assertEqual(self.fixture.page_requests.get('2'), 3)
        # Opening it uses them: no page of chapter 2 is fetched again.
        second = self.open(series + '#ch=2')
        self.assertEqual(second['downloaded'], 3)
        self.assertEqual(self.fixture.page_requests.get('2'), 3)

    def test_a_scraped_sites_next_chapter_is_downloaded_too(self):
        series = f'themesia:{self.base}/manga/beck/'
        self.open(series)
        # Its images need the chapter's address as Referer, as the reader sends it.
        self.until('comics', lambda d: d['next_ready'] == 3)
        self.assertEqual(self.fixture.page_requests.get('mt2'), 3)
        second = self.open(series + '#ch=/beck-chapter-2/')
        self.assertEqual(second['downloaded'], 3)
        self.assertEqual(self.fixture.page_requests.get('mt2'), 3)

    def test_a_madara_sites_next_chapter_is_downloaded_too(self):
        series = f'madara:{self.base}/manga/blue/'
        first = self.open(series)
        self.assertEqual(first['title'], 'Blue Period · Chapter 1')
        self.until('comics', lambda d: d['next_ready'] == 3)
        self.assertEqual(self.fixture.page_requests.get('md2'), 3)
        second = self.open(first['next_url'])
        self.assertEqual(second['downloaded'], 3)
        self.assertEqual(self.fixture.page_requests.get('md2'), 3)

    def test_a_chapter_the_list_no_longer_has_fetches_the_list_again(self):
        series = f'suwayomi:{MANGA}'
        self.open(series)
        self.assertEqual(self.fixture.list_requests, 1)
        self.api('comics/load?' + urlencode({'url': series + '#ch=99'}))
        failed = self.until('comics', lambda d: d['url'] == series + '#ch=99' and not d['loading'])
        self.assertEqual(failed['pages'], 0)
        self.assertEqual(self.fixture.list_requests, 2)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--binary', required=True)
    parser.add_argument('--port', type=int, default=41818)
    args, rest = parser.parse_known_args()
    live.BINARY = Path(args.binary).resolve()
    live.PORT = args.port
    unittest.main(argv=[__file__, *rest], verbosity=2)
