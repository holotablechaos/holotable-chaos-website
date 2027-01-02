"""Tests for the episode list written into the staged site for the database's episode sync. Fictional data."""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import build_episode_index as bei  # noqa: E402


class BuildTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.site = Path(self.tmp.name)
        (self.site / "podcast" / "episodes").mkdir(parents=True)
        for n in (1, 2, 3):
            (self.site / "podcast" / "episodes" / f"episode-{n}.html").write_text("<html></html>", encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def test_lists_staged_episodes_with_exact_times_and_lengths(self):
        archive = {"episodes": [
            {"episode_number": 2, "title": "Fictional two", "published_at": "2026-02-01T12:34:56Z", "duration": "1200"},
            {"episode_number": 1, "title": "Fictional one", "published_at": None, "duration": None},
            {"episode_number": 9, "title": "Not staged", "published_at": "2026-03-01T00:00:00Z", "duration": "100"},
        ]}
        index = bei.build(archive, self.site)
        self.assertEqual([e["number"] for e in index["episodes"]], [1, 2, 3])
        two = index["episodes"][1]
        self.assertEqual(two["published_at"], "2026-02-01T12:34:56Z")
        self.assertEqual(two["duration_seconds"], 1200)
        self.assertIsNone(index["episodes"][0]["published_at"])
        self.assertEqual(index["episodes"][2]["title"], "Episode 3")

    def test_bad_values_are_dropped(self):
        archive = {"episodes": [{"episode_number": 1, "title": "Fictional", "published_at": "soon", "duration": "-5"}]}
        one = bei.build(archive, self.site)["episodes"][0]
        self.assertIsNone(one["published_at"])
        self.assertIsNone(one["duration_seconds"])

    def test_main_writes_the_file_and_reruns_are_identical(self):
        archive = self.site / "archive.json"
        archive.write_text(json.dumps({"episodes": [{"episode_number": 1, "title": "Fictional", "published_at": "2026-01-01T00:00:00Z", "duration": "60"}]}))
        self.assertEqual(bei.main([str(self.site), "--archive", str(archive)]), 0)
        first = (self.site / "podcast" / "episodes.json").read_text()
        bei.main([str(self.site), "--archive", str(archive)])
        self.assertEqual(first, (self.site / "podcast" / "episodes.json").read_text())
        self.assertEqual(json.loads(first)["schema"], 1)

    def test_the_real_archive_builds(self):
        index = bei.build(json.loads(bei.ARCHIVE.read_text(encoding="utf-8")), self.site)
        self.assertEqual([e["number"] for e in index["episodes"]], [1, 2, 3])


if __name__ == "__main__":
    unittest.main()


class AnnouncementFieldsTests(unittest.TestCase):
    """The episode list carries each episode's Discord summary and whether it has a Question of the Week."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.site = Path(self.tmp.name)
        (self.site / "podcast" / "episodes").mkdir(parents=True)
        (self.site / "community").mkdir()
        for n in (1, 2):
            (self.site / "podcast" / "episodes" / f"episode-{n}.html").write_text("<html></html>", encoding="utf-8")
        (self.site / "community" / "qotw.json").write_text(json.dumps({"questions": [{"episode": 2, "text": "Fictional?"}]}), encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def test_summary_is_plain_short_and_footer_free(self):
        description = ("<p>We talk about <b>Jabba</b> &amp; friends, @everyone see https://example.test/x or me@example.test.</p> "
                       "Question of the Week: What is your favorite? Send us a message! Support the show Want your roster reviewed? Email us.")
        summary = bei.announcement_summary(description)
        self.assertNotIn("Question of the Week", summary)
        self.assertNotIn("Support the show", summary)
        self.assertNotIn("<", summary)
        self.assertNotIn("@", summary)
        self.assertNotIn("http", summary)
        self.assertTrue(summary.startswith("We talk about Jabba & friends"))

    def test_summary_is_at_most_300_characters(self):
        summary = bei.announcement_summary("word " * 200)
        self.assertLessEqual(len(summary), 300)
        self.assertTrue(summary.endswith("\u2026"))

    def test_has_question_comes_from_the_published_question_list(self):
        archive = {"episodes": [
            {"episode_number": 1, "title": "One", "description": "First."},
            {"episode_number": 2, "title": "Two", "description": "Second."},
        ]}
        listed = {e["number"]: e for e in bei.build(archive, self.site)["episodes"]}
        self.assertFalse(listed[1]["has_question"])
        self.assertTrue(listed[2]["has_question"])
        self.assertEqual(listed[2]["summary"], "Second.")

    def test_a_missing_question_list_means_no_questions(self):
        (self.site / "community" / "qotw.json").unlink()
        archive = {"episodes": [{"episode_number": 2, "title": "Two", "description": "Second."}]}
        self.assertFalse(bei.build(archive, self.site)["episodes"][1]["has_question"])
