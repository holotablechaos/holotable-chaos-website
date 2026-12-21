"""Episode sync safeguards, with fictional episodes only.

A partial, reordered or reuploaded feed must never delete or rewrite a page because the feed lacks an
episode, never create a duplicate episode, never hand a number to a different title, and never make an
older episode look like the newest. Dates show the Eastern day.
"""

import json
import sys
import tempfile
import unittest
from pathlib import Path
from xml.sax.saxutils import escape

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import sync_buzzsprout as syncer

DAY = 86400


def iso(day: int, hour: int = 10) -> str:
    """Fictional dates: day 1 is 2030-01-01."""
    return f"2030-01-{day:02d}T{hour:02d}:00:00Z"


def rfc(day: int, hour: int = 10) -> str:
    import datetime
    return datetime.datetime(2030, 1, day, hour, tzinfo=datetime.timezone.utc).strftime("%a, %d %b %Y %H:%M:%S GMT")


def feed_xml(items):
    parts = []
    for it in items:
        number = f"<itunes:episode>{it['number']}</itunes:episode>" if it.get("number") else ""
        parts.append(
            f"<item><title>{escape(it['title'])}</title><guid isPermaLink=\"false\">{it['guid']}</guid>"
            f"<pubDate>{rfc(it['day'], it.get('hour', 10))}</pubDate>"
            f"<enclosure url=\"https://audio.example.test/{it['guid']}.mp3\" type=\"audio/mpeg\" />"
            f"<itunes:duration>{it.get('duration', 600)}</itunes:duration>"
            + (f"<itunes:image href=\"{it['artwork']}\" />" if it.get("artwork") else "") +
            f"<description>{escape(it.get('description', 'Notes for ' + it['title']))}</description>{number}</item>"
        )
    return ('<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel><title>Fictional Show</title>'
            + "".join(parts) + "</channel></rss>")


class Site:
    """A throwaway copy of the files the sync writes, holding fictional episodes 1..count."""

    def __init__(self, count=5):
        self.dir = tempfile.TemporaryDirectory()
        root = Path(self.dir.name)
        self.archive, self.index, self.home, self.pages = root / "episodes.json", root / "index.html", root / "home.html", root / "episodes"
        self.index.write_text(f"<div>{syncer.MANAGED_START}{syncer.MANAGED_END}</div>", encoding="utf-8")
        self.home.write_text(f"<div>{syncer.HOME_LATEST_START}{syncer.HOME_LATEST_END}</div>", encoding="utf-8")
        episodes = []
        for n in range(count, 0, -1):
            episodes.append({
                "guid": f"Fiction-{n}", "alternate_guids": [], "episode_number": n, "title": f"Fiction Episode {n} | Topic {n}",
                "description": f"Notes for fiction {n}.", "summary": f"Notes for fiction {n}.", "published_at": iso(n),
                "audio_url": f"https://audio.example.test/Fiction-{n}.mp3", "audio_type": "audio/mpeg", "duration": "600",
                "link": "", "artwork_url": "", "source": "buzzsprout",
            })
        self.archive.write_text(json.dumps({"feed_url": "x", "episodes": episodes}, indent=2) + "\n", encoding="utf-8")
        self.pages.mkdir()
        for e in episodes:
            (self.pages / f"episode-{e['episode_number']}.html").write_text(syncer._episode_page(e, episodes), encoding="utf-8")

    def feed(self, items, name="feed.xml"):
        path = Path(self.dir.name) / name
        path.write_text(feed_xml(items), encoding="utf-8")
        return path

    def sync(self, items, **kwargs):
        return syncer.sync(feed_file=self.feed(items), archive_path=self.archive, index_path=self.index,
                           episodes_dir=self.pages, home_path=self.home, **kwargs)

    def data(self):
        return json.loads(self.archive.read_text(encoding="utf-8"))

    def run_main(self, items, report, env):
        """Run the command line (as the workflow does) against this throwaway site, with the given environment."""
        import functools
        import os
        from unittest import mock
        real = functools.partial(syncer.sync, archive_path=self.archive, index_path=self.index, episodes_dir=self.pages)
        def against_site(url, feed_file, dry_run=False, home_path=None, accept_smaller_feed=False):
            return real(url, feed_file, dry_run=dry_run, home_path=self.home, accept_smaller_feed=accept_smaller_feed)
        with mock.patch.dict(os.environ, env), mock.patch.object(syncer, "sync", against_site):
            return syncer.main(["--feed-file", str(self.feed(items)), "--held-report", str(report)])

    def episode(self, number):
        return next(e for e in self.data()["episodes"] if e["episode_number"] == number)

    def snapshot(self):
        return {p.name: p.read_bytes() for p in [self.archive, self.index, self.home, *sorted(self.pages.glob("*.html"))]}

    def cleanup(self):
        self.dir.cleanup()


def full_feed(count=5, **overrides):
    """The feed as Buzzsprout would list episodes 1..count (same guids, numbers and titles as the archive)."""
    items = [{"guid": f"Fiction-{n}", "number": n, "title": f"Fiction Episode {n} | Topic {n}", "day": n,
              "description": f"Notes for fiction {n}."} for n in range(count, 0, -1)]
    for n, change in overrides.items():
        items[count - int(n)].update(change)
    return items


class SafeguardTests(unittest.TestCase):
    def setUp(self):
        self.site = Site(5)
        self.addCleanup(self.site.cleanup)
        self.site.sync(full_feed())  # establishes the baseline: nothing to change

    def test_rerun_with_nothing_new_changes_nothing(self):
        before = self.site.snapshot()
        result = self.site.sync(full_feed())
        self.assertEqual((result["added"], result["warnings"]), (0, []))
        self.assertEqual(self.site.snapshot(), before)

    def test_a_reupload_with_a_changed_title_is_the_same_episode(self):
        """New guid, "&" for "and", a new separator: still Episode 3, same number and URL, new notes and date."""
        items = full_feed()
        items[2] = {"guid": "Fiction-REUPLOAD-3", "number": 3, "title": "Fiction Episode 3: Topic 3 & More", "day": 3, "hour": 14,
                    "description": "Brand new notes for episode three."}
        items[2]["title"] = "Fiction Episode 3 | Topic 3 and More"
        archive = self.site.data()
        archive["episodes"][2]["title"] = "Fiction Episode 3 | Topic 3 & More"   # the old copy used "&"
        self.site.archive.write_text(json.dumps(archive), encoding="utf-8")
        result = self.site.sync(items)
        ep = self.site.episode(3)
        self.assertEqual(result["added"], 0)
        self.assertEqual(len(self.site.data()["episodes"]), 5)
        self.assertIn("Fiction-REUPLOAD-3", ep["alternate_guids"])
        self.assertEqual(ep["description"], "Brand new notes for episode three.")
        self.assertEqual(ep["title"], "Fiction Episode 3 | Topic 3 and More")
        self.assertIn("Brand new notes for episode three.", (self.site.pages / "episode-3.html").read_text(encoding="utf-8"))
        # Run again: the reupload's guid now matches by guid for good.
        before = self.site.snapshot()
        self.assertEqual(self.site.sync(items)["added"], 0)
        self.assertEqual(self.site.snapshot(), before)

    def test_a_title_with_a_fixed_typo_is_the_same_episode_but_a_different_title_is_not(self):
        items = full_feed()
        items[1] = {**items[1], "guid": "Fiction-REUP-4", "title": "Fiction Episode 4 | Topick 4"}   # a typo
        result = self.site.sync(items)
        self.assertEqual(result["added"], 0)
        self.assertEqual(self.site.episode(4)["alternate_guids"], ["Fiction-REUP-4"])
        # Same episode, but the wording changed: the stored title is kept and the change is reported.
        self.assertEqual(self.site.episode(4)["title"], "Fiction Episode 4 | Topic 4")
        self.assertEqual(len(result["warnings"]), 1)
        self.assertIn("Title held for Episode 4", result["warnings"][0])
        items[0] = {**items[0], "guid": "Fiction-REUP-5", "title": "Something Else Altogether Now"}  # not alike
        result = self.site.sync(items)
        self.assertEqual(result["added"], 0)            # not newer than the newest episode: held back, not archived
        self.assertEqual(len(result["warnings"]), 2)
        self.assertIn("Held back, not archived", result["warnings"][1])
        self.assertEqual(self.site.episode(5)["title"], "Fiction Episode 5 | Topic 5")
        self.assertEqual(len(self.site.data()["episodes"]), 5)

    def test_titles_follow_the_feed_only_for_case_ampersand_punctuation_or_spacing(self):
        allowed = {
            5: "fiction episode 5 | topic 5",          # case
            4: "Fiction Episode 4 / Topic 4",          # punctuation
            3: "Fiction Episode 3 |Topic 3",           # spaces
        }
        archive = self.site.data()
        archive["episodes"][3]["title"] = "Fiction Episode 2 | Topic 2 and More"   # number 2: "and" in the archive
        self.site.archive.write_text(json.dumps(archive), encoding="utf-8")
        items = full_feed()
        for item in items:
            if item["number"] in allowed:
                item["title"] = allowed[item["number"]]
            if item["number"] == 2:
                item["title"] = "Fiction Episode 2 | Topic 2 & More"
        result = self.site.sync(items)
        self.assertEqual(result["warnings"], [])
        for number, title in allowed.items():
            self.assertEqual(self.site.episode(number)["title"], title)
        self.assertEqual(self.site.episode(2)["title"], "Fiction Episode 2 | Topic 2 & More")
        self.assertIn("Topic 2 &amp; More", (self.site.pages / "episode-2.html").read_text(encoding="utf-8"))

    def test_a_reworded_title_is_held_and_reported_but_the_description_still_updates(self):
        items = full_feed()
        for item in items:
            if item["number"] == 3:
                item.update(title="Fiction Episode 3 | Topic Three", description="Fresh notes for three.")
        before_page = (self.site.pages / "episode-3.html").read_text(encoding="utf-8")
        result = self.site.sync(items)
        ep = self.site.episode(3)
        self.assertEqual((ep["episode_number"], ep["title"]), (3, "Fiction Episode 3 | Topic 3"))
        self.assertEqual(ep["description"], "Fresh notes for three.")
        self.assertEqual(ep["summary"], "Fresh notes for three.")
        self.assertEqual(len(result["warnings"]), 1)
        self.assertIn('Title held for Episode 3: the site keeps "Fiction Episode 3 | Topic 3"', result["warnings"][0])
        self.assertIn('"Fiction Episode 3 | Topic Three"', result["warnings"][0])
        page = (self.site.pages / "episode-3.html").read_text(encoding="utf-8")
        self.assertNotEqual(page, before_page)
        self.assertIn("Fresh notes for three.", page)
        self.assertIn("Fiction Episode 3 | Topic 3</h1>", page)
        self.assertEqual(sorted(p.name for p in self.site.pages.glob("episode-*.html")),
                         [f"episode-{n}.html" for n in range(1, 6)])     # no page renamed or added

    def test_a_hand_written_episode_takes_new_show_notes_on_every_change(self):
        archive = self.site.data()
        for entry in archive["episodes"]:
            if entry["episode_number"] == 2:
                entry["source"] = "manual"
                entry["alternate_guids"] = []
        self.site.archive.write_text(json.dumps(archive), encoding="utf-8")
        for notes in ("First rewrite.", "Second rewrite."):
            items = full_feed()
            for item in items:
                if item["number"] == 2:
                    item["description"] = notes
            self.assertEqual(self.site.sync(items)["warnings"], [])
            self.assertEqual(self.site.episode(2)["description"], notes)

    def test_a_guid_that_changes_while_number_and_title_stay_is_the_same_episode(self):
        items = full_feed()
        items[0]["guid"] = "Fiction-NEW-GUID-5"
        self.assertEqual(self.site.sync(items)["added"], 0)
        self.assertEqual(self.site.episode(5)["alternate_guids"], ["Fiction-NEW-GUID-5"])
        self.assertEqual(len(self.site.data()["episodes"]), 5)

    def test_two_feed_items_with_the_same_number_and_title_make_one_episode(self):
        items = full_feed() + [{"guid": "Fiction-DUP-2", "number": 2, "title": "Fiction Episode 2 | Topic 2", "day": 2}]
        self.assertEqual(self.site.sync(items)["added"], 0)
        self.assertEqual(self.site.episode(2)["alternate_guids"], ["Fiction-DUP-2"])
        self.assertEqual(len(self.site.data()["episodes"]), 5)

    def test_an_old_episode_reuploaded_under_a_different_title_is_held_back_not_archived(self):
        """Dated before the newest episode and matching nothing: it must not become a new, 'latest' episode."""
        items = full_feed() + [{"guid": "Fiction-OLD-NEW-TITLE", "number": None, "title": "Completely Different Wording Entirely", "day": 2}]
        before = self.site.snapshot()
        result = self.site.sync(items)
        self.assertEqual(result["added"], 0)
        self.assertEqual(len(result["warnings"]), 1)
        self.assertIn("Held back", result["warnings"][0])
        self.assertIn("Fiction-OLD-NEW-TITLE", result["warnings"][0])
        self.assertEqual(len(self.site.data()["episodes"]), 5)
        self.assertEqual({k: v for k, v in self.site.snapshot().items() if k != "episodes.json"},
                         {k: v for k, v in before.items() if k != "episodes.json"})

    def test_a_new_episode_numbered_as_an_old_one_is_held_not_renumbered(self):
        """A new, newer episode tagged with a number another title has: held, never filed under another number."""
        items = [{"guid": "Fiction-FRESH", "number": 2, "title": "Nothing Like Episode Two", "day": 9}] + full_feed()
        result = self.site.sync(items)
        self.assertEqual(result["added"], 0)
        self.assertEqual(self.site.episode(2)["title"], "Fiction Episode 2 | Topic 2")
        self.assertEqual(len(self.site.data()["episodes"]), 5)
        self.assertEqual([(h["guid"], h["number"]) for h in result["held"]], [("Fiction-FRESH", 2)])
        self.assertIn("already Episode 2", result["held"][0]["reason"])

    def test_a_new_item_numbered_30_when_the_newest_is_26_is_held(self):
        site = Site(26)
        self.addCleanup(site.cleanup)
        site.sync(full_feed(26))
        before = site.snapshot()
        items = [{"guid": "Fiction-THIRTY", "number": 30, "title": "Fiction Episode Thirty", "day": 28, "hour": 1}] + full_feed(26)
        result = site.sync(items)
        self.assertEqual(result["added"], 0)
        self.assertEqual(max(e["episode_number"] for e in site.data()["episodes"]), 26)
        self.assertFalse((site.pages / "episode-30.html").exists())
        self.assertFalse((site.pages / "episode-27.html").exists())
        self.assertEqual(len(result["held"]), 1)
        held = result["held"][0]
        self.assertEqual((held["title"], held["guid"], held["number"], held["published_at"]),
                         ("Fiction Episode Thirty", "Fiction-THIRTY", 30, iso(28, 1)))
        self.assertIn("not the next episode number (27)", held["reason"])
        self.assertEqual(site.snapshot()["home.html"], before["home.html"])          # the latest episode is still 26

    def test_a_normal_monday_item_numbered_27_publishes_and_nothing_is_held(self):
        site = Site(26)
        self.addCleanup(site.cleanup)
        site.sync(full_feed(26))
        items = [{"guid": "Fiction-27", "number": 27, "title": "Fiction Episode 27 | Monday", "day": 28, "hour": 1}] + full_feed(26)
        result = site.sync(items)
        self.assertEqual((result["added"], result["held"], result["warnings"]), (1, [], []))
        self.assertEqual(site.episode(27)["guid"], "Fiction-27")
        self.assertTrue((site.pages / "episode-27.html").is_file())
        self.assertIn("/ 27", site.home.read_text(encoding="utf-8"))

    def test_a_new_item_with_no_feed_number_is_filed_as_the_next_only_when_newer(self):
        items = [{"guid": "Fiction-NONUM", "number": None, "title": "An Unnumbered New One", "day": 9}] + full_feed()
        result = self.site.sync(items)
        self.assertEqual((result["added"], result["held"]), (1, []))
        self.assertEqual(self.site.episode(6)["guid"], "Fiction-NONUM")
        older = [{"guid": "Fiction-NONUM-OLD", "number": None, "title": "An Unnumbered Old One", "day": 4, "hour": 3}] + items
        result = self.site.sync(older)
        self.assertEqual(result["added"], 0)
        self.assertEqual([h["guid"] for h in result["held"]], ["Fiction-NONUM-OLD"])
        self.assertIn("not newer than the newest", result["held"][0]["reason"])

    def test_a_number_only_mentioned_in_a_title_is_not_the_feed_number(self):
        items = [{"guid": "Fiction-MENTION", "number": None, "title": "What We Learned from Episode 2", "day": 9}] + full_feed()
        result = self.site.sync(items)
        self.assertEqual((result["added"], result["held"]), (1, []))
        self.assertEqual(self.site.episode(6)["title"], "What We Learned from Episode 2")

    def test_a_held_reupload_turns_the_run_red_while_the_rest_of_the_feed_applies(self):
        """A reupload with a new guid and an unrelated title, dated older than the newest: held; the run reports it
        (held=1 for the workflow's failing last step) while the new episode and new show notes still apply."""
        items = full_feed(**{"3": {"description": "Updated notes for three."}})
        items = [{"guid": "Fiction-6", "number": 6, "title": "Fiction Episode 6 | Next", "day": 9},
                 {"guid": "Fiction-REUP-UNRELATED", "number": None, "title": "A Completely Unrelated Name", "day": 2, "hour": 23}] + items
        root = Path(self.site.dir.name)
        output, summary, report = root / "gh-output", root / "gh-summary", root / "held.md"
        code = self.site.run_main(items, report, {"GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(summary)})
        self.assertEqual(code, 0)                                        # the commit and deploy steps still run
        self.assertIn("held=1\n", output.read_text(encoding="utf-8"))   # the workflow's last step fails on this
        lines = report.read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(lines), 1)
        for part in ('"A Completely Unrelated Name"', "guid Fiction-REUP-UNRELATED", "feed number none",
                     f"published {iso(2, 23)} (Eastern: Jan 2, 2030)", "not newer than the newest archived episode"):
            self.assertIn(part, lines[0])
        self.assertEqual(self.site.episode(6)["title"], "Fiction Episode 6 | Next")     # the rest applied
        self.assertEqual(self.site.episode(3)["description"], "Updated notes for three.")
        self.assertEqual(len(self.site.data()["episodes"]), 6)
        self.assertIn("A Completely Unrelated Name", summary.read_text(encoding="utf-8"))

    def test_no_held_items_writes_held_0_and_an_empty_report(self):
        root = Path(self.site.dir.name)
        output, report = root / "gh-output", root / "held.md"
        self.assertEqual(self.site.run_main(full_feed(), report, {"GITHUB_OUTPUT": str(output)}), 0)
        self.assertEqual(output.read_text(encoding="utf-8"), "held=0\n")
        self.assertEqual(report.read_text(encoding="utf-8"), "")

    def test_the_next_new_episode_takes_the_next_number_and_becomes_latest(self):
        items = [{"guid": "Fiction-NEXT", "number": 6, "title": "Fiction Episode 6 | The Newest", "day": 8, "hour": 23,
                  "description": "The newest notes. Question of the Week: Which fiction is best?"}] + full_feed()
        result = self.site.sync(items)
        self.assertEqual(result["added"], 1)
        ep = self.site.episode(6)
        self.assertEqual((ep["title"], ep["published_at"]), ("Fiction Episode 6 | The Newest", iso(8, 23)))
        self.assertTrue((self.site.pages / "episode-6.html").is_file())
        home = self.site.home.read_text(encoding="utf-8")
        self.assertIn("/ 6</span>", home)
        self.assertIn('href="podcast/episodes/episode-6"', home)
        self.assertIn("The Newest", home)
        # Recent episodes tile: the three before the newest.
        for n in (5, 4, 3):
            self.assertIn(f'podcast/episodes/episode-{n}"', home)
        self.assertEqual(syncer.latest_episode(self.site.data()["episodes"])["episode_number"], 6)

    def test_a_feed_with_fewer_episodes_is_refused_and_changes_nothing(self):
        before = self.site.snapshot()
        with self.assertRaises(syncer.FeedError) as caught:
            self.site.sync(full_feed()[:3])
        self.assertIn("lost episodes", str(caught.exception))
        self.assertEqual(self.site.snapshot(), before)
        # Deliberately accepting the smaller feed still never deletes anything.
        self.site.sync(full_feed()[:3], accept_smaller_feed=True)
        self.assertEqual(len(self.site.data()["episodes"]), 5)
        self.assertTrue((self.site.pages / "episode-5.html").is_file())

    def test_a_feed_whose_newest_episode_is_older_than_the_archive_is_refused(self):
        # Same number of items, but the newest one is missing and an old episode was reuploaded as a new item.
        items = full_feed()[1:] + [{"guid": "Fiction-X", "number": 1, "title": "Fiction Episode 1 | Topic 1", "day": 1}]
        before = self.site.snapshot()
        with self.assertRaises(syncer.FeedError) as caught:
            self.site.sync(items)
        self.assertIn("older than the newest archived", str(caught.exception))
        self.assertEqual(self.site.snapshot(), before)

    def test_a_reordered_feed_that_only_grows_is_fine(self):
        items = list(reversed(full_feed())) + [{"guid": "Fiction-6", "number": 6, "title": "Fiction Episode 6 | Six", "day": 7}]
        self.assertEqual(self.site.sync(items)["added"], 1)
        self.assertEqual(self.site.episode(6)["title"], "Fiction Episode 6 | Six")

    def test_a_feed_missing_an_episode_never_deletes_or_rewrites_its_page(self):
        page = self.site.pages / "episode-2.html"
        before = page.read_bytes()
        items = [i for i in full_feed() if i["number"] != 2] + [{"guid": "Fiction-6", "number": 6, "title": "Six", "day": 7}]
        self.site.sync(items)
        self.assertEqual(page.read_bytes(), before)
        self.assertEqual(self.site.episode(2)["guid"], "Fiction-2")

    def test_the_old_guid_of_a_matched_reupload_can_never_make_a_new_episode(self):
        items = full_feed()
        items[0] = {**items[0], "guid": "Fiction-REUP-5"}
        self.site.sync(items)
        both = full_feed() + [items[0]]
        self.assertEqual(self.site.sync(both)["added"], 0)
        self.assertEqual(len(self.site.data()["episodes"]), 5)

    def test_empty_values_in_the_feed_never_empty_what_is_known(self):
        items = full_feed()
        items[0] = {**items[0], "description": ""}
        archive = self.site.data()
        self.site.sync(items)
        self.assertEqual(self.site.episode(5)["description"], archive["episodes"][0]["description"])


class ReuploadTests(unittest.TestCase):
    """A feed item that matches an episode by number or title but has a new guid is a reupload: its enclosure,
    length and artwork supersede the old ones. Fictional data only."""

    def setUp(self):
        self.site = Site(5)
        self.addCleanup(self.site.cleanup)
        archive = self.site.data()
        for entry in archive["episodes"]:
            entry["artwork_url"] = f"https://art.example.test/old-{entry['episode_number']}.jpg"
            entry["link"] = f"https://example.test/old-{entry['episode_number']}"
        self.site.archive.write_text(json.dumps(archive), encoding="utf-8")
        self.site.sync(full_feed())   # baseline: nothing to change

    def reupload(self, number=3, **changes):
        item = {"guid": f"Fiction-REUP-{number}", "number": number, "title": f"Fiction Episode {number} | Topic {number}",
                "day": number, "duration": 725, "artwork": "https://art.example.test/new-3.jpg", **changes}
        return [item if i["number"] == number else i for i in full_feed()]

    def test_a_reupload_replaces_the_audio_length_and_artwork_and_stores_the_new_guid(self):
        result = self.site.sync(self.reupload())
        ep = self.site.episode(3)
        self.assertEqual((result["added"], result["held"]), (0, []))
        self.assertEqual(ep["alternate_guids"], ["Fiction-REUP-3"])
        self.assertEqual(ep["guid"], "Fiction-3")                                 # the episode keeps its identity
        self.assertEqual(ep["audio_url"], "https://audio.example.test/Fiction-REUP-3.mp3")
        self.assertEqual(ep["audio_type"], "audio/mpeg")
        self.assertEqual(str(ep["duration"]), "725")
        self.assertEqual(ep["artwork_url"], "https://art.example.test/new-3.jpg")
        self.assertEqual((ep["episode_number"], ep["published_at"], ep["link"]), (3, iso(3), "https://example.test/old-3"))
        page = (self.site.pages / "episode-3.html").read_text(encoding="utf-8")
        self.assertIn('src="https://audio.example.test/Fiction-REUP-3.mp3"', page)
        self.assertNotIn("Fiction-3.mp3", page)
        self.assertEqual(sorted(p.name for p in self.site.pages.glob("episode-*.html")), [f"episode-{n}.html" for n in range(1, 6)])

    def test_a_reupload_that_is_shorter_replaces_the_length_and_reaches_the_episode_list(self):
        import build_episode_index
        for shorter in (590, 300):                       # a trim of ten seconds, and one that cuts the episode in half
            site = Site(5)
            self.addCleanup(site.cleanup)
            site.sync(full_feed())
            items = [{"guid": "Fiction-REUP-3", "number": 3, "title": "Fiction Episode 3 | Topic 3", "day": 3, "duration": shorter}
                     if i["number"] == 3 else i for i in full_feed()]
            site.sync(items)
            self.assertEqual(str(site.episode(3)["duration"]), str(shorter))
            self.assertEqual(site.episode(3)["audio_url"], "https://audio.example.test/Fiction-REUP-3.mp3")
            staged = Path(site.dir.name) / "staged"
            (staged / "podcast" / "episodes").mkdir(parents=True)
            for page in site.pages.glob("episode-*.html"):
                (staged / "podcast" / "episodes" / page.name).write_text("x", encoding="utf-8")
            listed = {e["number"]: e for e in build_episode_index.build(site.data(), staged)["episodes"]}
            self.assertEqual(listed[3]["duration_seconds"], shorter)
            self.assertEqual(listed[3]["published_at"], iso(3))
            before = site.snapshot()
            site.sync(items)                             # a rerun changes nothing
            self.assertEqual(site.snapshot(), before)

    def test_a_rerun_of_the_same_feed_changes_nothing(self):
        items = self.reupload()
        self.site.sync(items)
        before = self.site.snapshot()
        result = self.site.sync(items)
        self.assertEqual((result["added"], result["metadata_filled"], result["held"], result["warnings"]), (0, 0, [], []))
        self.assertEqual(self.site.snapshot(), before)

    def test_the_old_item_still_in_the_feed_does_not_undo_the_reupload(self):
        items = self.reupload() + [i for i in full_feed() if i["number"] == 3]    # both the old and the new item are listed
        for _ in range(2):
            self.site.sync(items)
            ep = self.site.episode(3)
            self.assertEqual(ep["audio_url"], "https://audio.example.test/Fiction-REUP-3.mp3")
            self.assertEqual(str(ep["duration"]), "725")

    def test_an_item_with_a_known_guid_is_not_a_reupload(self):
        archive = self.site.data()
        next(e for e in archive["episodes"] if e["episode_number"] == 3)["alternate_guids"] = ["Fiction-KNOWN"]
        self.site.archive.write_text(json.dumps(archive), encoding="utf-8")
        items = [{**i, "guid": "Fiction-KNOWN", "duration": 999} if i["number"] == 3 else i for i in full_feed()]
        before = self.site.episode(3)
        self.site.sync(items)
        after = self.site.episode(3)
        self.assertEqual((after["audio_url"], after["duration"], after["artwork_url"]), (before["audio_url"], before["duration"], before["artwork_url"]))

    def test_a_reupload_matched_by_title_alone_is_applied_and_one_matched_by_a_similar_title_too(self):
        no_number = [{**i, "guid": "Fiction-REUP-2", "number": None, "duration": 950} if i["number"] == 2 else i for i in full_feed()]
        self.site.sync(no_number)
        self.assertEqual(str(self.site.episode(2)["duration"]), "950")
        similar = [{**i, "guid": "Fiction-REUP-4", "title": "Fiction Episode 4 | Topic 4 and More", "duration": 575} if i["number"] == 4 else i
                   for i in full_feed()]
        archive = self.site.data()
        next(e for e in archive["episodes"] if e["episode_number"] == 4)["title"] = "Fiction Episode 4 | Topic 4 & More"   # "&" here, "and" in the feed
        self.site.archive.write_text(json.dumps(archive), encoding="utf-8")
        self.site.sync(similar)
        self.assertEqual(str(self.site.episode(4)["duration"]), "575")

    def test_a_held_item_and_an_unmatched_item_never_change_an_episode(self):
        before = self.site.episode(3)
        # Not newer than the newest and matching nothing: held. It borrows episode 3's number-free look but is not it.
        held = {"guid": "Fiction-STRAY", "number": None, "title": "A Completely Unrelated Name", "day": 3, "hour": 23, "duration": 111,
                "artwork": "https://art.example.test/stray.jpg"}
        # A new episode with the wrong number: held.
        wrong = {"guid": "Fiction-NINE", "number": 9, "title": "Fiction Episode Nine", "day": 9, "duration": 222}
        result = self.site.sync([wrong, held] + full_feed())
        self.assertEqual(sorted(h["guid"] for h in result["held"]), ["Fiction-NINE", "Fiction-STRAY"])
        after = self.site.episode(3)
        self.assertEqual({k: after[k] for k in ("audio_url", "duration", "artwork_url", "alternate_guids")},
                         {k: before[k] for k in ("audio_url", "duration", "artwork_url", "alternate_guids")})
        self.assertEqual(len(self.site.data()["episodes"]), 5)

    def test_a_value_the_reupload_leaves_out_never_empties_what_is_known(self):
        item = {"guid": "Fiction-REUP-3", "number": 3, "title": "Fiction Episode 3 | Topic 3", "day": 3, "duration": ""}
        before = self.site.episode(3)
        self.site.sync([item if i["number"] == 3 else i for i in full_feed()])
        after = self.site.episode(3)
        self.assertEqual(after["alternate_guids"], ["Fiction-REUP-3"])
        self.assertEqual(after["duration"], before["duration"])                       # no length given: the old one stays
        self.assertEqual(after["artwork_url"], before["artwork_url"])                 # no artwork given: the old one stays
        self.assertEqual(after["audio_url"], "https://audio.example.test/Fiction-REUP-3.mp3")

    def test_a_reupload_with_a_near_title_applies_its_audio_and_warns_about_the_title(self):
        result = self.site.sync(self.reupload(title="Fiction Episode 3 | Topick 3"))      # a typo fixed: same episode, new wording
        ep = self.site.episode(3)
        self.assertEqual(ep["title"], "Fiction Episode 3 | Topic 3")                      # the stored title stays
        self.assertEqual(ep["audio_url"], "https://audio.example.test/Fiction-REUP-3.mp3")
        self.assertEqual((result["held"], len(result["warnings"])), ([], 1))

    def test_a_reupload_with_an_unrelated_title_does_not_match_and_changes_nothing(self):
        before = self.site.snapshot()
        result = self.site.sync(self.reupload(title="Fiction Episode 3 | A Whole New Name"))
        self.assertEqual([h["guid"] for h in result["held"]], ["Fiction-REUP-3"])          # held (not newer), never applied
        self.assertEqual(self.site.episode(3)["audio_url"], "https://audio.example.test/Fiction-3.mp3")
        self.assertEqual(self.site.snapshot()["episodes.json"].count(b"Fiction-REUP-3"), 1)  # only the held-item memory mentions it
        self.assertEqual({k: v for k, v in self.site.snapshot().items() if k != "episodes.json"},
                         {k: v for k, v in before.items() if k != "episodes.json"})

    def test_the_new_length_reaches_the_episode_list_the_database_reads(self):
        import build_episode_index
        self.site.sync(self.reupload())
        site = Path(self.site.dir.name) / "staged"
        (site / "podcast" / "episodes").mkdir(parents=True)
        for page in self.site.pages.glob("episode-*.html"):
            (site / "podcast" / "episodes" / page.name).write_text("x", encoding="utf-8")
        listed = {e["number"]: e for e in build_episode_index.build(self.site.data(), site)["episodes"]}
        self.assertEqual(listed[3]["duration_seconds"], 725)
        self.assertEqual(listed[3]["published_at"], iso(3))                              # the publish time is untouched
        self.assertEqual(listed[4]["duration_seconds"], 600)


class HeldMemoryTests(unittest.TestCase):
    """A held item fails the run once (the run it is first held); later runs list it as still held and stay green."""

    def setUp(self):
        self.site = Site(5)
        self.addCleanup(self.site.cleanup)
        self.site.sync(full_feed())
        self.root = Path(self.site.dir.name)

    def run_cli(self, items, name):
        output, summary, report = (self.root / f"{name}-{k}" for k in ("output", "summary", "report"))
        code = self.site.run_main(items, report, {"GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(summary)})
        self.assertEqual(code, 0)
        read = lambda path: path.read_text(encoding="utf-8") if path.exists() else ""
        return read(output), read(report), read(summary)

    def assert_fails_once_then_stays_green(self, items, guid, code):
        output, report, _ = self.run_cli(items, "first")
        self.assertEqual(output, "held=1\n")                                     # first run: red
        self.assertIn(f"guid {guid}", report)
        self.assertEqual(self.site.data()["held_items"], [{"guid": guid, "reason": code}])
        before = self.site.snapshot()
        output, report, summary = self.run_cli(items, "second")
        self.assertEqual(output, "held=0\n")                                     # same feed again: green
        self.assertEqual(report, "")
        self.assertIn("### Episode sync: still held", summary)
        self.assertIn(f"guid {guid}", summary)
        self.assertEqual(self.site.snapshot(), before)                            # nothing to commit either

    def test_a_new_episode_not_newer_than_the_newest_fails_once(self):
        items = [{"guid": "Fiction-OLDISH", "number": None, "title": "Unrelated Old Name", "day": 3, "hour": 12}] + full_feed()
        self.assert_fails_once_then_stays_green(items, "Fiction-OLDISH", "not-newer")

    def test_a_number_that_is_not_the_next_fails_once(self):
        items = [{"guid": "Fiction-NINE", "number": 9, "title": "Fiction Episode Nine", "day": 9}] + full_feed()
        self.assert_fails_once_then_stays_green(items, "Fiction-NINE", "number-not-next")

    def test_an_item_that_cannot_be_matched_confidently_fails_once(self):
        items = [{"guid": "Fiction-CLASH", "number": 2, "title": "Nothing Like Episode Two", "day": 9}] + full_feed()
        self.assert_fails_once_then_stays_green(items, "Fiction-CLASH", "number-taken")

    def test_a_title_change_only_warns_and_never_fails_the_run(self):
        items = full_feed(**{"3": {"title": "Fiction Episode 3 | Something Else Entirely"}})
        for name in ("first", "second"):
            output, report, summary = self.run_cli(items, name)
            self.assertEqual((output, report), ("held=0\n", ""))
            self.assertIn("Title held for Episode 3", summary)
        self.assertEqual(self.site.episode(3)["title"], "Fiction Episode 3 | Topic 3")
        self.assertNotIn("held_items", self.site.data())

    def test_a_held_item_that_is_fixed_is_forgotten(self):
        items = [{"guid": "Fiction-NINE", "number": 9, "title": "Fiction Episode Nine", "day": 9}] + full_feed()
        self.run_cli(items, "first")
        items[0]["number"] = 6                                                    # fixed on Buzzsprout
        output, _, summary = self.run_cli(items, "fixed")
        self.assertEqual(output, "held=0\n")
        self.assertNotIn("still held", summary)
        self.assertEqual(self.site.episode(6)["guid"], "Fiction-NINE")
        self.assertNotIn("held_items", self.site.data())

    def test_a_held_item_that_leaves_the_feed_is_forgotten_and_would_fail_again_if_it_returned(self):
        held = [{"guid": "Fiction-OLDISH", "number": None, "title": "Unrelated Old Name", "day": 3, "hour": 12}]
        self.run_cli(held + full_feed(), "first")
        output, _, _ = self.run_cli(full_feed(), "gone")
        self.assertEqual(output, "held=0\n")
        self.assertNotIn("held_items", self.site.data())
        output, _, _ = self.run_cli(held + full_feed(), "back")
        self.assertEqual(output, "held=1\n")

    def test_a_second_held_item_fails_the_run_while_the_first_stays_quiet(self):
        first = [{"guid": "Fiction-OLDISH", "number": None, "title": "Unrelated Old Name", "day": 3, "hour": 12}]
        self.run_cli(first + full_feed(), "first")
        second = [{"guid": "Fiction-NINE", "number": 9, "title": "Fiction Episode Nine", "day": 9}]
        output, report, summary = self.run_cli(second + first + full_feed(), "second")
        self.assertEqual(output, "held=1\n")
        self.assertIn("guid Fiction-NINE", report)
        self.assertNotIn("Fiction-OLDISH", report)
        self.assertIn("guid Fiction-OLDISH", summary.split("### Episode sync: still held")[1])
        self.assertEqual({h["guid"] for h in self.site.data()["held_items"]}, {"Fiction-OLDISH", "Fiction-NINE"})


class WorkflowTests(unittest.TestCase):
    """The scheduled workflow runs these tests and turns red (after publishing) when items were held."""

    def setUp(self):
        self.text = (Path(__file__).resolve().parents[2] / ".github" / "workflows" / "update-episodes.yml").read_text(encoding="utf-8")

    def test_the_safeguard_and_snapshot_date_tests_run_before_the_sync(self):
        tests = self.text.index("-p test_episode_safeguards.py")
        self.assertLess(self.text.index("-p test_render_comment_snapshots.py"), self.text.index("scripts/sync_buzzsprout.py"))
        self.assertLess(tests, self.text.index("scripts/sync_buzzsprout.py"))

    def test_held_items_fail_the_last_step_after_the_deploy(self):
        self.assertIn('run: python3 scripts/sync_buzzsprout.py --held-report "$RUNNER_TEMP/held-episodes.md"', self.text)
        last = self.text.index("- name: Fail when feed items were newly held back")
        self.assertGreater(last, self.text.index("- name: Start the Pages deploy"))
        step = self.text[last:]
        self.assertIn("if: always() && steps.sync.outputs.held != '' && steps.sync.outputs.held != '0'", step)
        self.assertIn("exit 1", step)
        self.assertNotIn("- name:", step[len("- name:"):])   # it is the last step


class DateTests(unittest.TestCase):
    def test_episode_one_is_the_16th_in_eastern_time(self):
        self.assertEqual(syncer.episode_display_date("2026-05-17T03:00:00Z"), "May 16, 2026")

    def test_winter_evening_release_shows_its_own_eastern_date(self):
        self.assertEqual(syncer.episode_display_date("2026-12-15T01:00:00Z"), "Dec 14, 2026")  # 20:00 EST
        self.assertEqual(syncer.episode_display_date("2026-11-24T01:00:00Z"), "Nov 23, 2026")

    def test_summer_evening_release_uses_daylight_time(self):
        self.assertEqual(syncer.episode_display_date("2026-07-14T01:00:00Z"), "Jul 13, 2026")   # 21:00 EDT
        self.assertEqual(syncer.episode_display_date("2026-07-14T03:59:59Z"), "Jul 13, 2026")   # 23:59:59 EDT
        self.assertEqual(syncer.episode_display_date("2026-07-14T04:00:00Z"), "Jul 14, 2026")   # 00:00:00 EDT

    def test_the_november_1_2026_change_from_edt_to_est(self):
        # Clocks go back at 06:00 UTC on 2026-11-01. A fixed -4 or -5 would be wrong on one side.
        self.assertEqual(syncer.episode_display_date("2026-11-01T03:59:59Z"), "Oct 31, 2026")   # 23:59:59 EDT
        self.assertEqual(syncer.episode_display_date("2026-11-01T04:00:00Z"), "Nov 1, 2026")    # 00:00:00 EDT
        self.assertEqual(syncer.episode_display_date("2026-11-01T05:59:59Z"), "Nov 1, 2026")    # 01:59:59 EDT
        self.assertEqual(syncer.episode_display_date("2026-11-01T06:00:00Z"), "Nov 1, 2026")    # 01:00:00 EST
        self.assertEqual(syncer.episode_display_date("2026-11-02T04:59:59Z"), "Nov 1, 2026")    # 23:59:59 EST (fixed -4 says Nov 2)
        self.assertEqual(syncer.episode_display_date("2026-11-02T05:00:00Z"), "Nov 2, 2026")    # 00:00:00 EST

    def test_just_after_midnight_eastern_shows_that_day(self):
        self.assertEqual(syncer.episode_display_date("2026-12-15T05:00:30Z"), "Dec 15, 2026")   # 00:00:30 EST
        self.assertEqual(syncer.episode_display_date("2026-12-15T04:59:59Z"), "Dec 14, 2026")   # 23:59:59 EST

    def test_missing_or_unreadable_times_show_no_date(self):
        self.assertEqual(syncer.episode_display_date(None), "")
        self.assertEqual(syncer.episode_display_date("not a date"), "")
        self.assertEqual(syncer.render_date_block(None), "")

    def test_the_datetime_attribute_keeps_the_full_utc_timestamp(self):
        block = syncer.render_date_block("2026-05-17T03:00:00Z")
        self.assertEqual(block, '<p class="episode-date">Published <time datetime="2026-05-17T03:00:00Z">May 16, 2026</time></p>')

    def test_the_episode_list_the_badges_read_keeps_the_utc_time(self):
        import build_episode_index
        archive = {"episodes": [{"episode_number": 1, "title": "One", "published_at": "2026-05-17T03:00:00Z", "duration": "386"}]}
        with tempfile.TemporaryDirectory() as tmp:
            site = Path(tmp)
            (site / "podcast" / "episodes").mkdir(parents=True)
            (site / "podcast" / "episodes" / "episode-1.html").write_text("x", encoding="utf-8")
            listing = build_episode_index.build(archive, site)
        self.assertEqual(listing["episodes"][0]["published_at"], "2026-05-17T03:00:00Z")

    def test_existing_pages_are_corrected_and_pages_without_a_date_get_one(self):
        with tempfile.TemporaryDirectory() as tmp:
            pages = Path(tmp)
            episode = {"episode_number": 4, "title": "Four", "published_at": "2026-12-15T01:00:00Z", "source": "buzzsprout"}
            old = ('<section class="page-intro"><h1>Four</h1><p class="episode-date">Published '
                   '<time datetime="2026-12-15T01:00:00Z">2026-12-15</time></p><p>x</p></section>')
            (pages / "episode-4.html").write_text(old, encoding="utf-8")
            hand = {"episode_number": 7, "title": "Seven", "published_at": "2026-05-17T03:00:00Z", "source": "manual"}
            (pages / "episode-7.html").write_text('<section class="page-intro"><h1>Seven</h1><p>Hand text.</p></section>', encoding="utf-8")
            self.assertEqual(syncer.update_episode_dates([episode, hand], pages), 2)
            self.assertIn(">Dec 14, 2026</time>", (pages / "episode-4.html").read_text(encoding="utf-8"))
            seven = (pages / "episode-7.html").read_text(encoding="utf-8")
            self.assertIn(">May 16, 2026</time>", seven)
            self.assertIn("<p>Hand text.</p>", seven)
            self.assertEqual(syncer.update_episode_dates([episode, hand], pages), 0)  # idempotent


if __name__ == "__main__":
    unittest.main()
