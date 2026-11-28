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
