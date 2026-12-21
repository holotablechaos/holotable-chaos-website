"""Tests for the static comment copy built into episode pages at deploy time. Fictional data only."""

import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import render_comment_snapshots as rcs  # noqa: E402

PAGE = ("<html><body><section id=\"comments\"><div id=\"comments-body\">"
        f"{rcs.START}<p class=\"empty-note\">Turn on JavaScript.</p>{rcs.END}<span id=\"comments-newest\"></span>"
        "</div></section></body></html>")


def comment(cid, body, *, name="Fictional Ana", state="visible", replies=(), reply_count=None, edited=False, reply_to=None):
    return {"id": cid, "created_at": "2026-11-20T12:00:00+00:00", "state": state, "edited": edited,
            "body": body if state == "visible" else None, "author": {"name": name} if state == "visible" else None,
            "reply_to": reply_to, "replies": list(replies),
            "reply_count": len(replies) if reply_count is None else reply_count}


class RenderTests(unittest.TestCase):
    def test_comments_keep_their_order_and_escape_text(self):
        data = {"comments": [comment("1", "First <b>fictional</b> comment"), comment("2", "Second & last")], "has_older": False}
        html = rcs.render_episode(data, "2026-11-28T10:00:00+00:00")
        self.assertLess(html.index("First"), html.index("Second"))
        self.assertIn("First &lt;b&gt;fictional&lt;/b&gt; comment", html)
        self.assertIn("Second &amp; last", html)
        self.assertIn("Fictional Ana", html)
        self.assertNotIn("<b>", html)
        self.assertNotRegex(html, r"\bnull\b|\bundefined\b|None")

    def test_hidden_and_deleted_comments_show_placeholders_only(self):
        data = {"comments": [comment("1", "secret", state="hidden"), comment("2", "gone", state="deleted")]}
        html = rcs.render_episode(data, "2026-11-28T10:00:00+00:00")
        self.assertIn("This comment was removed by a moderator.", html)
        self.assertIn("[deleted]", html)
        self.assertNotIn("secret", html)
        self.assertNotIn("gone", html)

    def test_replies_render_under_their_comment_with_a_note_for_the_rest(self):
        replies = [comment(f"r{n}", f"Fictional reply {n}", name="Fictional Ben", reply_to="Fictional Ana") for n in range(3)]
        data = {"comments": [comment("1", "Thread start", replies=replies, reply_count=7, edited=True)], "has_older": True}
        html = rcs.render_episode(data, "2026-11-28T10:00:00+00:00")
        self.assertIn('<ol class="comment-replies">', html)
        self.assertIn("Replying to Fictional Ana", html)
        self.assertIn("4 more replies", html)
        self.assertIn("· edited", html)
        self.assertIn("Older comments are available", html)

    def test_no_comments_says_so(self):
        self.assertIn("No comments yet.", rcs.render_episode(None, "2026-11-28T10:00:00+00:00"))
        self.assertIn("No comments yet.", rcs.render_episode({"comments": []}, "2026-11-28T10:00:00+00:00"))


class ApplyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.site = Path(self.tmp.name)
        (self.site / "podcast" / "episodes").mkdir(parents=True)
        for n in (1, 2):
            (self.site / "podcast" / "episodes" / f"episode-{n}.html").write_text(PAGE, encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def test_only_the_marked_block_changes_and_reruns_are_stable(self):
        snapshot = {"1": {"comments": [comment("1", "A fictional comment")]}}
        self.assertEqual(rcs.apply(self.site, snapshot, "2026-11-28T10:00:00+00:00"), 2)
        first = (self.site / "podcast" / "episodes" / "episode-1.html").read_text(encoding="utf-8")
        self.assertIn("A fictional comment", first)
        self.assertTrue(first.startswith("<html><body><section"))
        self.assertTrue(first.endswith('<span id="comments-newest"></span></div></section></body></html>'))
        self.assertIn("No comments yet.", (self.site / "podcast" / "episodes" / "episode-2.html").read_text(encoding="utf-8"))
        self.assertEqual(rcs.apply(self.site, snapshot, "2026-11-28T10:00:00+00:00"), 0)

    def test_a_failed_read_leaves_the_pages_alone_and_does_not_fail_the_deploy(self):
        missing = self.site / "missing.json"
        out = io.StringIO()
        with redirect_stdout(out):
            code = rcs.main([str(self.site), "--snapshot-file", str(missing)])
        self.assertEqual(code, 0)
        self.assertIn("::warning::", out.getvalue())
        self.assertEqual((self.site / "podcast" / "episodes" / "episode-1.html").read_text(encoding="utf-8"), PAGE)

    def test_snapshot_file_is_used_without_the_network(self):
        path = self.site / "snapshot.json"
        path.write_text(json.dumps({"2": {"comments": [comment("9", "From a file")]}}), encoding="utf-8")
        with redirect_stdout(io.StringIO()):
            self.assertEqual(rcs.main([str(self.site), "--snapshot-file", str(path)]), 0)
        self.assertIn("From a file", (self.site / "podcast" / "episodes" / "episode-2.html").read_text(encoding="utf-8"))

    def test_the_site_config_supplies_the_public_url_and_key(self):
        url, key = rcs.read_config()
        self.assertTrue(url.startswith("https://") and url.endswith(".supabase.co"))
        self.assertTrue(key.startswith("sb_publishable_"))


class DateTests(unittest.TestCase):
    """Comment dates are the Eastern calendar day, like the episode pages (the same cases as their tests)."""

    def test_a_late_evening_eastern_comment_is_that_day(self):
        self.assertEqual(rcs._when("2026-05-17T03:00:00Z"), "May 16, 2026")                # 23:00 EDT

    def test_winter_evening_comment_shows_its_own_eastern_date(self):
        self.assertEqual(rcs._when("2026-12-15T01:00:00Z"), "Dec 14, 2026")                # 20:00 EST
        self.assertEqual(rcs._when("2026-11-24T01:00:00+00:00"), "Nov 23, 2026")

    def test_summer_evening_comment_uses_daylight_time(self):
        self.assertEqual(rcs._when("2026-07-14T01:00:00Z"), "Jul 13, 2026")                # 21:00 EDT
        self.assertEqual(rcs._when("2026-07-14T03:59:59Z"), "Jul 13, 2026")                # 23:59:59 EDT
        self.assertEqual(rcs._when("2026-07-14T04:00:00Z"), "Jul 14, 2026")                # 00:00:00 EDT

    def test_the_november_1_2026_change_from_edt_to_est(self):
        self.assertEqual(rcs._when("2026-11-01T03:59:59Z"), "Oct 31, 2026")                # 23:59:59 EDT
        self.assertEqual(rcs._when("2026-11-01T04:00:00Z"), "Nov 1, 2026")                 # 00:00:00 EDT
        self.assertEqual(rcs._when("2026-11-01T05:59:59Z"), "Nov 1, 2026")                 # 01:59:59 EDT
        self.assertEqual(rcs._when("2026-11-01T06:00:00Z"), "Nov 1, 2026")                 # 01:00:00 EST
        self.assertEqual(rcs._when("2026-11-02T04:59:59Z"), "Nov 1, 2026")                 # 23:59:59 EST
        self.assertEqual(rcs._when("2026-11-02T05:00:00Z"), "Nov 2, 2026")                 # 00:00:00 EST

    def test_just_after_midnight_eastern_shows_that_day(self):
        self.assertEqual(rcs._when("2026-12-15T05:00:30Z"), "Dec 15, 2026")                # 00:00:30 EST
        self.assertEqual(rcs._when("2026-12-15T04:59:59Z"), "Dec 14, 2026")                # 23:59:59 EST

    def test_the_database_microsecond_format_is_read(self):
        self.assertEqual(rcs._when("2026-12-06T05:22:30.884501+00:00"), "Dec 6, 2026")     # 00:22 EST

    def test_missing_or_unreadable_times_show_no_date(self):
        self.assertEqual(rcs._when(None), "")
        self.assertEqual(rcs._when(""), "")
        self.assertEqual(rcs._when("not a date"), "")

    def test_the_datetime_attribute_keeps_the_stored_utc_time(self):
        page = rcs.render_episode({"comments": [{**comment("1", "Late one"), "created_at": "2026-12-15T01:00:00+00:00"}]},
                                  "2026-12-15T02:00:00+00:00")
        self.assertIn('<time datetime="2026-12-15T01:00:00+00:00">Dec 14, 2026</time>', page)


class EpisodePagesTests(unittest.TestCase):
    def test_every_episode_page_has_one_comments_block(self):
        root = Path(__file__).resolve().parents[2]
        pages = sorted((root / "podcast" / "episodes").glob("episode-*.html"))
        self.assertTrue(pages)
        for page in pages:
            text = page.read_text(encoding="utf-8")
            self.assertEqual(text.count(rcs.START), 1, page.name)
            self.assertEqual(text.count(rcs.END), 1, page.name)
            self.assertIn('<script src="../comments.js" defer></script>', text, page.name)


if __name__ == "__main__":
    unittest.main()
