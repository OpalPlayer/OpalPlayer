#!/usr/bin/env python3
"""Reading position on a host with no desktop reader (live tier: MangaDex).

A remote reader reports its page; the owner loop applies and saves it, and
reopening the chapter lands on that page. Switching chapters inside the save
debounce must not lose the last page turn.

Uses the keyless MangaDex source, because the reader's other loaders refuse
loopback fixtures (private-network guard, HTTPS-only, derived API hosts). The
profile is isolated; nothing is read from or written to the user's Opal."""
import argparse
from pathlib import Path
import time
import unittest
from urllib.parse import urlencode
import test_setup_token_live as live

MIN_PAGES = 5


class ComicProgress(unittest.TestCase):
    def setUp(self):
        self.opal = live.IsolatedOpal(self)
        self.addCleanup(self.opal.stop)
        profile = self.opal.config_root / 'opal'
        profile.mkdir(parents=True)
        with live.database(profile / 'opal.db') as db:
            db.execute("CREATE TABLE config(key TEXT PRIMARY KEY,value TEXT NOT NULL DEFAULT '')")
            db.executemany('INSERT INTO config VALUES(?,?)', [('web_port', str(live.PORT)), ('web_bind', 'loopback'), ('auto_download_subs', '0'), ('content_cache_enabled', '0')])
        token = self.opal.start()
        account = live.register('comic-progress', host=self.opal.loopback_authority, setup_token=token)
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
        self.fail(f'{path} did not settle: {str(data)[:600]}')

    def open(self, url):
        self.api('comics/load?' + urlencode({'url': url}))
        return self.until('comics', lambda d: d['url'] == url and not d['loading'] and (d['pages'] > 0 or d.get('load_message')))

    def series_with_a_next_chapter(self):
        """A MangaDex title whose first chapter has enough pages and a successor."""
        self.api('comics/search?' + urlencode({'q': '', 'source': 'mangadex'}))
        listing = self.until('comics/results', lambda d: not d['loading'] and d['source'] == 'mangadex')
        if not listing['results']:
            self.skipTest('MangaDex returned no titles from this network')
        for row in listing['results'][:8]:
            opened = self.open(row['url'])
            if opened['pages'] >= MIN_PAGES and opened['next_url']:
                return row['url'], opened
        self.skipTest('no MangaDex title with a multi-page first chapter and a next chapter')

    def report(self, url, page):
        return self.get('comics/progress?' + urlencode({'page': page, 'url': url}))

    def close(self):
        self.api('comics/close')
        self.until('comics', lambda d: d['pages'] == 0 and not d['loading'])

    def test_remote_page_is_applied_saved_and_restored_without_a_desktop_reader(self):
        url, opened = self.series_with_a_next_chapter()
        self.assertEqual(opened['current'], 0)
        # The web reader's chapter list: one row selected, and one release per
        # chapter even when several groups translated it.
        chapters = opened['chapters']
        self.assertEqual(sum(c['selected'] for c in chapters), 1, chapters[:5])
        numbered = [c['title'].split(' · ')[0] for c in chapters if 'Ch. ' in c['title']]
        self.assertEqual(len(numbered), len(set(numbered)), numbered[:20])
        self.assertTrue(opened['next_url'].startswith(url + '#ch='), opened['next_url'])

        self.assertEqual(self.report(url, 3).status, 200)
        self.until('comics', lambda d: d['current'] == 3)

        # Refused: another comic's page, a page past the end, and junk.
        self.assertEqual(self.report(opened['next_url'], 1).status, 409)
        self.assertEqual(self.report(url, opened['pages']).status, 409)
        self.assertEqual(self.get('comics/progress?' + urlencode({'page': 'two', 'url': url})).status, 400)
        self.assertEqual(self.api('comics')['current'], 3)

        self.close()
        self.assertEqual(self.open(url)['current'], 3)

    def test_switching_chapter_inside_the_save_debounce_keeps_the_last_page(self):
        url, opened = self.series_with_a_next_chapter()
        self.assertEqual(self.report(url, 2).status, 200)
        self.until('comics', lambda d: d['current'] == 2)
        # A second turn, then straight to the next chapter: the 1.5 s debounce
        # is still holding page 4 when the switch happens.
        self.assertEqual(self.report(url, 4).status, 200)
        self.until('comics', lambda d: d['current'] == 4)
        following = self.open(opened['next_url'])
        self.assertGreater(following['pages'], 0, following)
        # A late report from the reader that was on the first chapter must not
        # move the chapter that is open now.
        self.assertEqual(self.report(url, 1).status, 409)

        self.assertEqual(self.open(url)['current'], 4)

    def test_last_page_marks_the_chapter_read_at_once_and_the_shelf_keeps_the_card(self):
        url, opened = self.series_with_a_next_chapter()
        self.close()
        # Picked from a web card: its title and cover go with the load.
        cover = 'https://uploads.mangadex.org/covers/x/cover.jpg'
        self.api('comics/load?' + urlencode({'url': url, 'title': 'Shelf Test', 'cover': cover}))
        self.until('comics', lambda d: d['url'] == url and not d['loading'] and d['pages'] > 0)
        last = opened['pages'] - 1
        self.assertEqual(self.report(url, 1).status, 200)
        self.until('comics', lambda d: d['current'] == 1)
        # The last page lands inside the save debounce; it is what finishes
        # the chapter, so it is written at once rather than when (or if) the
        # host's loop next ticks.
        self.assertEqual(self.report(url, last).status, 200)
        shelf = self.until('comics/shelf', lambda d: any(i['finished'] for i in d['items']), 1.2)
        item = shelf['items'][0]
        self.assertEqual(item['cover'], cover)
        self.assertEqual(item['title'], 'Shelf Test')
        # Read just now: the chapters after it are unread, none of them new.
        self.assertEqual(item['new'], 0, item)
        self.assertGreater(item['unread'], 0, item)

        # Continue from the shelf in a fresh session, as the desktop shelf
        # does: the link carries no name, so the header (and the About
        # lookup) take the one the library saved, not the bare chapter title.
        self.opal.stop_process()
        self.opal.start(require_setup=False)
        resumed = self.open(item['continue_url'])
        self.assertTrue(resumed['title'].startswith('Shelf Test · '), resumed['title'])


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--binary', required=True)
    parser.add_argument('--port', type=int, default=41817)
    args, rest = parser.parse_known_args()
    live.BINARY = Path(args.binary).resolve()
    live.PORT = args.port
    unittest.main(argv=[__file__, *rest], verbosity=2)
