import json
import re
import shutil
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import sync_buzzsprout as syncer


PROJECT_ROOT = Path(__file__).resolve().parents[2]
FIXTURES = Path(__file__).resolve().parents[1] / "fixtures"
PROMO_COPY = (
    "Want your roster reviewed, have a Question of the Week answer, or a Chaos of the Week submission? "
    "Send your ally code, questions, and stories to holotablechaos@gmail.com, check out the website for "
    "SWGoH resources and past episodes, or join the Holotable Chaos Discord."
)


class BuzzsproutSyncTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent)
        self.work = Path(self.temp.name)
        self.archive = self.work / "episodes.json"
        self.index = self.work / "podcast-index.html"
        self.pages = self.work / "episodes"
        source_archive = syncer.read_archive(PROJECT_ROOT / "content" / "episodes.json")
        source_archive["episodes"] = [
            entry for entry in source_archive["episodes"] if int(entry.get("episode_number", 0)) <= 17
        ]
        source_archive.pop("feed_state", None)  # these fixtures are small feeds; the real archive's feed memory is not theirs
        self.archive.write_text(json.dumps(source_archive, ensure_ascii=False, indent=2), encoding="utf-8")
        self.index.write_text(
            '<div class="episode-grid">\n'
            f"{syncer.MANAGED_START}{syncer.MANAGED_END}"
            '<article class="episode-card">manual episode</article>\n</div>',
            encoding="utf-8",
        )

    def tearDown(self):
        self.temp.cleanup()

    def run_fixture(self, name):
        return syncer.sync(
            feed_file=FIXTURES / name,
            archive_path=self.archive,
            index_path=self.index,
            episodes_dir=self.pages,
        )

    def test_import_duplicate_detection_and_manual_content_preservation(self):
        before = json.loads(self.archive.read_text(encoding="utf-8"))
        manual_17 = next(entry for entry in before["episodes"] if entry["episode_number"] == 17)
        result = self.run_fixture("buzzsprout-sample.xml")
        archive = json.loads(self.archive.read_text(encoding="utf-8"))
        new_items = [entry for entry in archive["episodes"] if entry["guid"] == "buzzsprout-18000018"]
        self.assertEqual(result["added"], 2)
        self.assertEqual(len(new_items), 1)
        self.assertEqual(new_items[0]["episode_number"], 18)
        self.assertEqual(new_items[0]["published_at"], "2026-10-08T16:00:00Z")
        self.assertEqual(new_items[0]["audio_url"], "https://www.buzzsprout.com/2606659/episodes/18000018-a-sample-new-holotable.mp3")
        minimal = next(entry for entry in archive["episodes"] if entry["guid"] == "buzzsprout-19000019")
        self.assertEqual(minimal["episode_number"], 19)
        self.assertEqual(minimal["audio_url"], "")
        updated_17 = next(entry for entry in archive["episodes"] if entry["episode_number"] == 17)
        # The feed is the source of truth for the show notes: reuploaded copy replaces the old copy.
        self.assertEqual(updated_17["description"], "Feed copy for episode 17 must not replace its manually maintained notes.")
        self.assertNotEqual(updated_17["description"], manual_17["description"])
        self.assertIn("buzzsprout-17000017", updated_17["alternate_guids"])
        # A feed item with a guid the episode never had is a reupload: its enclosure supersedes the old audio.
        self.assertEqual(updated_17["audio_url"], "https://www.buzzsprout.com/2606659/episodes/17000017-droid-destruction.mp3")
        self.assertNotEqual(updated_17["audio_url"], manual_17["audio_url"])
        self.assertTrue((self.pages / "episode-18.html").exists())
        self.assertTrue((self.pages / "episode-19.html").exists())
        rendered_index = self.index.read_text(encoding="utf-8")
        self.assertLess(rendered_index.index("EPISODE 19"), rendered_index.index("EPISODE 18"))
        self.assertIn('href="episodes/episode-18"', rendered_index)
        before_repeat = self.archive.read_bytes()
        index_before_repeat = self.index.read_bytes()
        repeated = self.run_fixture("buzzsprout-sample.xml")
        self.assertEqual(repeated["added"], 0)
        self.assertEqual(self.archive.read_bytes(), before_repeat)
        self.assertEqual(self.index.read_bytes(), index_before_repeat)

    def test_rss_disappearance_does_not_remove_saved_episodes(self):
        self.run_fixture("buzzsprout-sample.xml")
        # A valid feed with no items must not remove feed-imported or manual history.
        empty_feed = self.work / "empty.xml"
        empty_feed.write_text('<rss version="2.0"><channel><title>Holotable Chaos</title></channel></rss>', encoding="utf-8")
        before = self.archive.read_bytes()
        # A feed that lost every episode is refused outright (see the feed-safety tests); nothing is removed.
        with self.assertRaises(syncer.FeedError):
            syncer.sync(feed_file=empty_feed, archive_path=self.archive, index_path=self.index, episodes_dir=self.pages)
        self.assertEqual(self.archive.read_bytes(), before)
        archive = json.loads(self.archive.read_text(encoding="utf-8"))
        numbers = {entry["episode_number"] for entry in archive["episodes"]}
        self.assertEqual(numbers, set(range(1, 20)))
        self.assertIn('href="episodes/episode-18"', self.index.read_text(encoding="utf-8"))

    def test_malformed_feed_and_network_failure_leave_outputs_unchanged(self):
        bad_feed = self.work / "bad.xml"
        bad_feed.write_text("<rss><channel>", encoding="utf-8")
        before = {path: path.read_bytes() for path in (self.archive, self.index)}
        with self.assertRaises(syncer.FeedError):
            syncer.sync(feed_file=bad_feed, archive_path=self.archive, index_path=self.index, episodes_dir=self.pages)
        after = {path: path.read_bytes() for path in (self.archive, self.index)}
        self.assertEqual(before, after)
        self.assertFalse(self.pages.exists())
        with mock.patch("urllib.request.urlopen", side_effect=syncer.urllib.error.URLError("offline")):
            with self.assertRaises(syncer.FeedError):
                syncer.sync(archive_path=self.archive, index_path=self.index, episodes_dir=self.pages)
        self.assertEqual(before, {path: path.read_bytes() for path in (self.archive, self.index)})

    def test_navigation_is_generated_and_updates_as_archive_grows(self):
        # Retain representative older pages (generated from the feed like every other episode page).
        self.pages.mkdir(parents=True)
        for number in (1, 17):
            shutil.copyfile(PROJECT_ROOT / "podcast" / "episodes" / f"episode-{number}.html",
                            self.pages / f"episode-{number}.html")
        ep17_before = (self.pages / "episode-17.html").read_text(encoding="utf-8")
        result = self.run_fixture("buzzsprout-sample.xml")
        self.assertEqual(result["added"], 2)
        ep19 = (self.pages / "episode-19.html").read_text(encoding="utf-8")
        ep18 = (self.pages / "episode-18.html").read_text(encoding="utf-8")
        ep17 = (self.pages / "episode-17.html").read_text(encoding="utf-8")
        ep1 = (self.pages / "episode-1.html").read_text(encoding="utf-8")
        self.assertIn('href="episode-18">Older episode →', ep19)
        self.assertNotIn("Newer episode", ep19)
        self.assertLess(ep19.index("</article>"), ep19.index('class="episode-notes"'))
        self.assertIn("Listen to the", ep19)
        self.assertIn("fleet plans", ep18)
        self.assertIn('src="https://www.buzzsprout.com/2606659/episodes/18000018-a-sample-new-holotable.mp3"', ep18)
        self.assertIn('href="episode-19">← Newer episode', ep18)
        self.assertIn('href="episode-17">Older episode →', ep18)
        self.assertIn('href="episode-18">← Newer episode', ep17)
        self.assertIn('href="episode-16">Older episode →', ep17)
        self.assertIn('href="episode-2">← Newer episode', ep1)
        self.assertNotIn("Older episode", ep1)
        self.assertIn("Droid Destruction", ep17)
        # Episode 17 is generated like the rest: Buzzsprout audio from the archive, one notes section.
        self.assertIn('src="https://www.buzzsprout.com/2606659/episodes/17000017-droid-destruction.mp3"', ep17)   # the reupload's audio
        self.assertNotIn("Holotable%20Chaos/", ep17)
        self.assertEqual(ep17.count('class="episode-notes"'), 1)
        self.assertEqual(ep17_before.count('class="episode-notes"'), 1)

        newest = self.work / "episode-20.xml"
        newest.write_text('''<rss version="2.0"><channel><item><title>Episode 20: Newest</title>
          <guid>buzzsprout-20000020</guid><pubDate>Sat, 10 Oct 2026 16:00:00 GMT</pubDate>
          <enclosure url="https://example.test/20.mp3" type="audio/mpeg" /></item></channel></rss>''', encoding="utf-8")
        # This one-item fixture is a partial feed, so the smaller-feed guard is overridden on purpose.
        syncer.sync(feed_file=newest, archive_path=self.archive, index_path=self.index, episodes_dir=self.pages,
                    accept_smaller_feed=True)
        ep20 = (self.pages / "episode-20.html").read_text(encoding="utf-8")
        ep19 = (self.pages / "episode-19.html").read_text(encoding="utf-8")
        ep18 = (self.pages / "episode-18.html").read_text(encoding="utf-8")
        self.assertIn('href="episode-19">Older episode →', ep20)
        self.assertNotIn("Newer episode", ep20)
        self.assertLess(ep20.index("</article>"), ep20.index('class="episode-notes"'))
        self.assertIn('src="https://example.test/20.mp3"', ep20)
        self.assertIn("Listen to the latest Holotable Chaos episode.", ep20)
        self.assertIn('href="episode-20">← Newer episode', ep19)
        self.assertIn('href="episode-18">Older episode →', ep19)
        self.assertIn('href="episode-19">← Newer episode', ep18)
        self.assertIn('href="episode-17">Older episode →', ep18)

    def test_existing_imported_page_is_repaired_without_losing_audio_or_description(self):
        archive = json.loads(self.archive.read_text(encoding="utf-8"))
        archive["episodes"].append({
            "guid": "buzzsprout-18000018", "alternate_guids": [], "episode_number": 18,
            "title": "A Preserved Episode 18", "description": "Hand-maintained full description.",
            "summary": "Hand-maintained summary", "published_at": "2026-10-08T16:00:00Z",
            "audio_url": "https://audio.example.test/episode-18.mp3", "audio_type": "audio/mpeg",
            "source": "buzzsprout",
        })
        self.archive.write_text(json.dumps(archive), encoding="utf-8")
        self.pages.mkdir(parents=True)
        old_page = '''<html><body><main>
          <section class="page-intro"><h1>Episode 18</h1><p>Hand-maintained full description.</p>
            <p><a href="../">Back to all episodes</a></p></section>
          <section class="page-content"><article class="episode-card"><audio controls>
            <source src="https://audio.example.test/episode-18.mp3" type="audio/mpeg" /></audio></article></section>
          </main></body></html>'''
        (self.pages / "episode-18.html").write_text(old_page, encoding="utf-8")
        self.run_fixture("buzzsprout-sample.xml")
        repaired = (self.pages / "episode-18.html").read_text(encoding="utf-8")
        self.assertLess(repaired.index("</article>"), repaired.index('class="episode-notes"'))
        self.assertIn("Jonny and Gavin cover the latest sample update", repaired)  # the page follows the feed's description
        self.assertIn('src="https://audio.example.test/episode-18.mp3"', repaired)
        self.assertIn('href="episode-19">← Newer episode', repaired)
        self.assertIn('href="episode-17">Older episode →', repaired)
        self.assertIn("Back to all episodes", repaired)

    def test_unwanted_about_episode_15_is_excluded_narrowly_and_permanently(self):
        archive = json.loads(self.archive.read_text(encoding="utf-8"))
        archive["episodes"].append({
            "guid": "unwanted-about-15-guid", "episode_number": 99,
            "title": "About Episode 15...", "description": "Auto-generated item",
            "source": "buzzsprout", "published_at": "2026-10-10T00:00:00Z",
        })
        self.archive.write_text(json.dumps(archive), encoding="utf-8")
        feed = self.work / "exclusion.xml"
        feed.write_text('''<rss version="2.0"><channel>
          <item><title>About Episode 15...</title><guid>unwanted-about-15-guid</guid>
            <pubDate>Sat, 10 Oct 2026 16:00:00 GMT</pubDate></item>
          <item><title>What We Learned from Episode 15</title><guid>legitimate-episode-20</guid>
            <description>This discussion mentions Episode 15 in the description.</description>
            <pubDate>Sun, 11 Oct 2026 16:00:00 GMT</pubDate></item>
        </channel></rss>''', encoding="utf-8")
        first = syncer.sync(feed_file=feed, archive_path=self.archive, index_path=self.index, episodes_dir=self.pages)
        saved = json.loads(self.archive.read_text(encoding="utf-8"))["episodes"]
        self.assertEqual(first["added"], 1)
        self.assertNotIn("unwanted-about-15-guid", {entry.get("guid") for entry in saved})
        self.assertIn("What We Learned from Episode 15", {entry["title"] for entry in saved})
        listing = self.index.read_text(encoding="utf-8")
        self.assertNotIn("About Episode 15", listing)
        self.assertIn("What We Learned from Episode 15", listing)
        second = syncer.sync(feed_file=feed, archive_path=self.archive, index_path=self.index, episodes_dir=self.pages)
        self.assertEqual(second["added"], 0)
        self.assertEqual(len([entry for entry in json.loads(self.archive.read_text(encoding="utf-8"))["episodes"]
                              if entry.get("guid") == "legitimate-episode-20"]), 1)

    def test_guid_anchor_corrects_episode_numbers_and_new_import_continues_sequentially(self):
        archive = json.loads(self.archive.read_text(encoding="utf-8"))
        zeta = {
            "guid": "Buzzsprout-19951449", "alternate_guids": [], "episode_number": 18,
            "title": "The Zeta Guide | Stop Wasting Your Zetas",
            "description": "Manually preserved Zeta description", "summary": "Manual Zeta summary",
            "published_at": "2026-10-12T21:00:00Z", "audio_url": "https://audio.example/zeta.mp3",
            "audio_type": "audio/mpeg", "source": "buzzsprout",
        }
        mini = {
            "guid": "Buzzsprout-20003110", "alternate_guids": [], "episode_number": 19,
            "title": "The Mini Era | Who Gets Left Behind?",
            "description": "Manually preserved Mini Era description", "summary": "Manual Mini summary",
            "published_at": "2026-10-22T12:00:00Z", "audio_url": "https://audio.example/mini.mp3",
            "audio_type": "audio/mpeg", "source": "buzzsprout",
        }
        archive["episodes"].extend([zeta, mini, {
            "guid": "Buzzsprout-19836447", "episode_number": 20,
            "title": "About Episode 15...", "source": "buzzsprout",
        }])
        feed = self.work / "anchored-renumbering.xml"
        feed.write_text('''<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel>
          <item><title>The Zeta Guide | Stop Wasting Your Zetas</title><guid>Buzzsprout-19951449</guid>
            <pubDate>Mon, 12 Oct 2026 17:00:00 -0400</pubDate><itunes:episode>19</itunes:episode></item>
          <item><title>The Mini Era | Who Gets Left Behind?</title><guid>Buzzsprout-20003110</guid>
            <pubDate>Thu, 22 Oct 2026 08:00:00 -0400</pubDate><itunes:episode>20</itunes:episode></item>
          <item><title>About Episode 15...</title><guid>Buzzsprout-19836447</guid>
            <pubDate>Mon, 21 Sep 2026 08:00:00 -0400</pubDate><itunes:episode>18</itunes:episode></item>
          <item><title>Next Legitimate Episode</title><guid>Buzzsprout-20100000</guid>
            <pubDate>Sun, 01 Nov 2026 08:00:00 -0500</pubDate><itunes:episode>21</itunes:episode>
            <enclosure url="https://audio.example/next.mp3" type="audio/mpeg" /></item>
        </channel></rss>''', encoding="utf-8")
        held = []
        merged, additions, _ = syncer.merge_items(json.loads(json.dumps(archive)), syncer.parse_feed(feed.read_bytes()), held=held)
        by_guid = {entry["guid"]: entry for entry in merged["episodes"]}
        self.assertEqual(by_guid["Buzzsprout-19951449"]["episode_number"], 18)
        self.assertEqual(by_guid["Buzzsprout-20003110"]["episode_number"], 19)
        # The feed numbers the new episode 21 but the next number is 20: held, not filed under a number we pick.
        self.assertNotIn("Buzzsprout-20100000", by_guid)
        self.assertEqual(additions, [])
        self.assertEqual([(h["guid"], h["number"]) for h in held], [("Buzzsprout-20100000", 21)])
        self.assertIn("not the next episode number (20)", held[0]["reason"])
        # Once Buzzsprout numbers it 20, it is imported as Episode 20.
        feed.write_text(feed.read_text(encoding="utf-8").replace("<itunes:episode>21</itunes:episode>", "<itunes:episode>20</itunes:episode>"), encoding="utf-8")
        merged, additions, _ = syncer.merge_items(archive, syncer.parse_feed(feed.read_bytes()))
        by_guid = {entry["guid"]: entry for entry in merged["episodes"]}
        self.assertEqual(by_guid["Buzzsprout-20100000"]["episode_number"], 20)
        self.assertEqual(by_guid["Buzzsprout-19951449"]["description"], "Manually preserved Zeta description")
        self.assertEqual(by_guid["Buzzsprout-19951449"]["audio_url"], "https://audio.example/zeta.mp3")
        self.assertEqual(by_guid["Buzzsprout-20003110"]["description"], "Manually preserved Mini Era description")
        self.assertNotIn("Buzzsprout-19836447", by_guid)
        self.assertEqual([entry["episode_number"] for entry in additions], [20])

    def test_navigation_uses_permanent_archive_order_not_episode_numbers(self):
        episodes = [
            {"episode_number": 42}, {"episode_number": 9}, {"episode_number": 15},
        ]
        middle = syncer._episode_navigation(episodes[1], episodes)
        self.assertIn('href="episode-42">← Newer episode', middle)
        self.assertIn('href="episode-15">Older episode →', middle)
        self.assertNotIn('episode-10"', middle)

    def test_episode_generator_removes_only_the_standard_promotional_footer(self):
        page = syncer._episode_page({
            "episode_number": 20,
            "title": "A New Episode",
            "description": f"The full episode description stays. {PROMO_COPY}",
            "audio_url": "https://example.test/new-episode.mp3",
        })
        self.assertIn("The full episode description stays.", page)
        self.assertNotIn("Want your roster reviewed", page)
        self.assertNotIn("check out the website for SWGoH resources", page)
        self.assertIn('src="https://example.test/new-episode.mp3"', page)

    def test_existing_episode_page_cleanup_preserves_description_and_navigation(self):
        self.pages.mkdir(parents=True)
        path = self.pages / "episode-18.html"
        path.write_text(f'''<html><body><main>
          <section class="page-content"><article class="episode-card"><audio controls><source src="https://example.test/18.mp3" /></audio></article>
          <section class="episode-notes"><p>Manually maintained description. {PROMO_COPY}</p></section>
          <nav class="episode-navigation" aria-label="Episode navigation"><a href="episode-19">← Newer episode</a><a href="episode-17">Older episode →</a></nav></section>
          </main></body></html>''', encoding="utf-8")
        episodes = [
            {"episode_number": 19, "source": "buzzsprout"},
            {"episode_number": 18, "source": "buzzsprout"},
            {"episode_number": 17, "source": "manual"},
        ]
        self.assertEqual(syncer.update_episode_navigation(episodes, self.pages), 1)
        updated = path.read_text(encoding="utf-8")
        self.assertIn("Manually maintained description.", updated)
        self.assertNotIn("Want your roster reviewed", updated)
        self.assertIn('href="episode-19"', updated)
        self.assertIn('href="episode-17"', updated)

    def test_all_existing_episode_pages_are_free_of_the_promotional_footer(self):
        pages = sorted((PROJECT_ROOT / "podcast" / "episodes").glob("episode-*.html"))
        matching = [page.name for page in pages if "Want your roster reviewed, have a Question of the Week answer" in page.read_text(encoding="utf-8")]
        self.assertEqual(matching, [])

    def test_same_date_new_import_numbering_is_independent_of_feed_position(self):
        base = json.loads(self.archive.read_text(encoding="utf-8"))
        base["episodes"].extend([
            {"guid": "Buzzsprout-19951449", "episode_number": 18, "title": "The Zeta Guide", "source": "buzzsprout"},
            {"guid": "Buzzsprout-20003110", "episode_number": 19, "title": "The Mini Era", "source": "buzzsprout"},
        ])
        entries = [
            {"guid": "guid-b", "title": "Episode B", "episode_number": 88, "published_at": "2026-11-01T12:00:00Z", "_position": 0},
            {"guid": "guid-a", "title": "Episode A", "episode_number": 87, "published_at": "2026-11-01T12:00:00Z", "_position": 1},
        ]
        first, _, _ = syncer.merge_items(json.loads(json.dumps(base)), entries)
        second, _, _ = syncer.merge_items(json.loads(json.dumps(base)), list(reversed(entries)))
        first_numbers = {item["guid"]: item["episode_number"] for item in first["episodes"]}
        second_numbers = {item["guid"]: item["episode_number"] for item in second["episodes"]}
        self.assertEqual(first_numbers["guid-a"], 20)
        self.assertEqual(first_numbers["guid-b"], 21)
        self.assertEqual(first_numbers, second_numbers)

    def test_known_durations_are_never_replaced_or_emptied_by_the_feed(self):
        base = {"episodes": [
            {"guid": "legacy:episode-901", "alternate_guids": ["fictional-guid-901"], "episode_number": 901,
             "title": "Fictional Episode", "duration": "1290", "source": "manual"},
            {"guid": "legacy:episode-902", "alternate_guids": [], "episode_number": 902,
             "title": "Another Fictional Episode", "duration": None, "source": "manual"},
        ]}
        entries = [
            {"guid": "fictional-guid-901", "title": "Fictional Episode", "duration": None},
            {"guid": "fictional-guid-901", "title": "Fictional Episode", "duration": ""},
        ]
        merged, additions, _ = syncer.merge_items(json.loads(json.dumps(base)), entries)
        self.assertEqual(additions, [])
        self.assertEqual({e["episode_number"]: e["duration"] for e in merged["episodes"]}, {901: "1290", 902: None})
        # Every real length in the archive survives feed items that carry none.
        archive = syncer.read_archive(PROJECT_ROOT / "content" / "episodes.json")
        lengths = {e["episode_number"]: e["duration"] for e in archive["episodes"]}
        self.assertTrue(all(str(v).isdigit() for v in lengths.values()), "every episode has a length in seconds")
        stripped = [{"guid": e["guid"], "title": e["title"], "duration": None} for e in archive["episodes"]]
        again, added, _ = syncer.merge_items(json.loads(json.dumps(archive)), stripped)
        self.assertEqual(added, [])
        self.assertEqual({e["episode_number"]: e["duration"] for e in again["episodes"]}, lengths)


class ShowFooterTests(unittest.TestCase):
    BODY = "We break down the new raid and the best teams. Question of the Week: Which team surprised you most?"

    def test_any_footer_wording_is_removed(self):
        footers = [
            PROMO_COPY,
            "Want your roster reviewed or have a Question of the Week answer? Send them to holotablechaos@gmail.com!",
            "Got a roster you want us to look at? Email holotablechaos@gmail.com and join our Discord.",
            "Send us your answers and ally codes. Check out the website for past episodes.",
            "Reach us at holotablechaos@gmail.com, or join the Holotable Chaos community Discord.",
        ]
        for footer in footers:
            with self.subTest(footer=footer):
                self.assertEqual(syncer.strip_show_footer(f"{self.BODY} {footer}"), self.BODY)
                self.assertEqual(syncer._episode_display_description(f"{self.BODY} {footer}"), self.BODY)

    def test_notes_without_a_footer_are_unchanged(self):
        self.assertEqual(syncer.strip_show_footer(self.BODY), self.BODY)
        self.assertEqual(syncer.strip_show_footer(""), "")
        self.assertEqual(syncer.strip_show_footer(None), "")

    def test_a_mention_in_the_middle_of_long_notes_is_kept(self):
        rest = " ".join(["We go deep on every phase of the raid and every counter we tried."] * 10)
        notes = f"Big thanks to everyone who joined our Discord watch party. {rest}"
        self.assertEqual(syncer.strip_show_footer(notes), notes)

    def test_archive_search_text_and_summary_leave_the_footer_out(self):
        episode = {"episode_number": 99, "title": "Raid Night", "source": "buzzsprout",
                   "description": f"{self.BODY} Send your answers to holotablechaos@gmail.com or join our Discord."}
        card = syncer.render_archive_cards([episode])
        self.assertIn("Which team surprised you most?", card)
        self.assertNotIn("holotablechaos@gmail.com", card)
        self.assertNotIn("Discord", card)

    def test_live_archive_keeps_every_question_of_the_week(self):
        archive = syncer.read_archive(PROJECT_ROOT / "content" / "episodes.json")
        for episode in archive["episodes"]:
            description = episode.get("description", "")
            if "Question of the Week:" in description:
                with self.subTest(episode=episode["episode_number"]):
                    self.assertIn("Question of the Week:", syncer.strip_show_footer(description))


class BuzzsproutInsertedLineTests(unittest.TestCase):
    BODY = "A fictional deep dive into droid squads. Question of the Week: Which droid would you bring?"
    FOOTER = "Want your roster reviewed? Send your ally code to holotablechaos@gmail.com."

    def test_inserted_lines_are_stripped_with_the_footer(self):
        for inserted in ("Send us a message!", "Send us a message", "Send us a text!", "send us a text message!"):
            with self.subTest(inserted=inserted):
                notes = f"{self.BODY} {inserted} Support the show {self.FOOTER}"
                self.assertEqual(syncer.strip_show_footer(notes), self.BODY)
                self.assertEqual(syncer._episode_display_description(notes), self.BODY)
                self.assertEqual(syncer.strip_show_footer(f"{self.BODY} {inserted}"), self.BODY)

    def test_a_short_description_does_not_carry_the_inserted_lines_into_its_summary(self):
        notes = f"{self.BODY} Send us a message! Support the show {self.FOOTER}"
        self.assertEqual(syncer._clean_summary(notes), self.BODY)

    def test_stripping_is_stable_and_leaves_mid_sentence_mentions_alone(self):
        once = syncer.strip_show_footer(f"{self.BODY} Send us a message! Support the show {self.FOOTER}")
        self.assertEqual(syncer.strip_show_footer(once), once)
        notes = "We say thanks to everyone who helps support the show. Question of the Week: Which droid? Plus more notes."
        self.assertEqual(syncer.strip_show_footer(notes), notes)


class HomeLatestEpisodeTests(unittest.TestCase):
    """The home page "Latest episode" card always shows the newest episode. Fictional episodes only."""

    HOME = (
        '<div class="latest-grid">\n'
        f"          {syncer.HOME_LATEST_START}\n"
        '          <article class="latest-card">old card</article>\n'
        f"          {syncer.HOME_LATEST_END}\n"
        '          <article class="latest-card">toolkit card stays</article>\n</div>\n'
    )

    @staticmethod
    def episode(number, title="Fictional Episode", description="A fictional chat about fictional teams.", **extra):
        return {"episode_number": number, "title": title, "description": description, "source": "buzzsprout", **extra}

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent)
        self.home = Path(self.temp.name) / "index.html"
        self.home.write_text(self.HOME, encoding="utf-8")

    def tearDown(self):
        self.temp.cleanup()

    def block(self):
        text = self.home.read_text(encoding="utf-8")
        return text[text.index(syncer.HOME_LATEST_START):text.index(syncer.HOME_LATEST_END)]

    def card(self):
        block = self.block()
        return block[block.index('<article class="latest-card">'):block.index("</article>") + len("</article>")]

    def tile(self):
        block = self.block()
        return block[block.index('<div class="recent-episodes">'):block.index("</ol></div>") + len("</ol></div>")] if "recent-episodes" in block else ""

    @staticmethod
    def label(number):
        return f'LATEST EPISODE<span class="episode-number-tag"> / {number}</span>'

    def test_newest_episode_is_picked_whatever_the_order_in_the_file(self):
        episodes = [self.episode(7, "Seventh Fictional Show"), self.episode(41, "Newest Fictional Show"),
                    self.episode("12", "Twelfth Fictional Show"), self.episode(3, "Third Fictional Show")]
        for ordering in (episodes, list(reversed(episodes)), sorted(episodes, key=lambda e: str(e["title"]))):
            with self.subTest(order=[e["episode_number"] for e in ordering]):
                self.home.write_text(self.HOME, encoding="utf-8")
                syncer.update_home(ordering, self.home)
                card = self.card()
                self.assertIn(self.label(41), card)
                self.assertIn("Newest Fictional Show", card)
                self.assertIn('href="podcast/episodes/episode-41"', card)
                self.assertIn("Open episode 41", card)
                self.assertNotIn("Seventh", card)
        self.assertIn("toolkit card stays", self.home.read_text(encoding="utf-8"))

    def test_show_notes_footer_is_not_shown(self):
        notes = f"We rank fictional raid teams. Question of the Week: Which fictional droid is best? {PROMO_COPY}"
        syncer.update_home([self.episode(5, description=notes)], self.home)
        card = self.card()
        self.assertIn("We rank fictional raid teams.", card)
        for footer_bit in ("holotablechaos@gmail.com", "Discord", "Want your roster reviewed"):
            self.assertNotIn(footer_bit, card)

    def test_empty_or_missing_descriptions_never_print_null_or_undefined(self):
        variants = [
            self.episode(9, description=""),
            self.episode(9, description=None),
            {"episode_number": 9, "source": "buzzsprout"},
            self.episode(9, title=None, description=None, summary=None),
            self.episode(9, description=PROMO_COPY),  # only a footer
        ]
        for variant in variants:
            with self.subTest(variant=variant):
                self.home.write_text(self.HOME, encoding="utf-8")
                syncer.update_home([variant], self.home)
                card = self.card()
                self.assertNotRegex(card, r"(?i)\bnone\b|null|undefined|nan\b|<p></p>|<h3></h3>")
                self.assertIn(self.label(9), card)
                self.assertRegex(card, r"<h3>[^<]+</h3><p>[^<]+</p>")
        syncer.update_home([], self.home)
        self.assertNotRegex(self.block(), r"(?i)\bnone\b|null|undefined")

    def test_recent_tile_lists_the_three_episodes_before_the_latest(self):
        episodes = [self.episode(n, f"Fictional Show {n}") for n in (3, 9, 5, 12, 7, 10)]
        syncer.update_home(episodes, self.home)
        tile = self.tile()
        self.assertIn("RECENT EPISODES", tile)
        self.assertEqual(re.findall(r'href="podcast/episodes/episode-(\d+)"', tile), ["10", "9", "7"])
        self.assertNotIn("Fictional Show 12", tile)  # the latest is the card, not the tile
        self.assertIn("Fictional Show 12", self.card())
        for number in (10, 9, 7):
            # the number stays in the link's text for screen readers, even where phones hide it visually
            self.assertIn(f'<a href="podcast/episodes/episode-{number}" aria-label="Episode {number}: Fictional Show {number}">'
                          f'<span class="recent-number" aria-hidden="true">{number}</span> '
                          f'<span class="recent-title">Fictional Show {number}</span></a>', tile)
        self.assertNotRegex(tile, r"<p>")  # no summaries

    def test_recent_tile_with_few_episodes(self):
        syncer.update_home([self.episode(2, "Fictional Two"), self.episode(1, "Fictional One")], self.home)
        self.assertEqual(re.findall(r'href="podcast/episodes/episode-(\d+)"', self.tile()), ["1"])
        syncer.update_home([self.episode(1, "Fictional One")], self.home)
        self.assertEqual(self.tile(), "")
        self.assertNotIn("recent-episodes", self.block())
        syncer.update_home([], self.home)
        self.assertEqual(self.tile(), "")

    def test_recent_titles_are_escaped_and_never_blank(self):
        syncer.update_home([self.episode(3), self.episode(2, title="Fictional <b>Two</b>"), self.episode(1, title=None)], self.home)
        tile = self.tile()
        self.assertIn("Fictional &lt;b&gt;Two&lt;/b&gt;", tile)
        self.assertIn('aria-label="Episode 2: Fictional &lt;b&gt;Two&lt;/b&gt;"', tile)
        self.assertIn('aria-label="Episode 1">', tile)
        self.assertIn('<span class="recent-title">Episode 1</span>', tile)
        self.assertNotRegex(tile, r"(?i)\bnone\b|null|undefined|<b>")

    def test_a_new_episode_updates_both_the_card_and_the_tile(self):
        episodes = [self.episode(n, f"Fictional Show {n}") for n in (1, 2, 3, 4)]
        syncer.update_home(episodes, self.home)
        self.assertIn(self.label(4), self.card())
        self.assertEqual(re.findall(r'episode-(\d+)"', self.tile()), ["3", "2", "1"])
        self.assertTrue(syncer.update_home(episodes + [self.episode(5, "Fictional Show 5")], self.home))
        self.assertIn(self.label(5), self.card())
        self.assertIn("Fictional Show 5", self.card())
        self.assertEqual(re.findall(r'episode-(\d+)"', self.tile()), ["4", "3", "2"])

    def test_titles_and_descriptions_are_escaped(self):
        syncer.update_home([self.episode(2, title="Fictional <b>Show</b>", description="Ships & <script>x</script>")], self.home)
        card = self.card()
        self.assertNotIn("<script>", card)
        self.assertIn("Fictional &lt;b&gt;Show&lt;/b&gt;", card)

    def test_rerun_with_no_new_episode_changes_nothing(self):
        episodes = [self.episode(4), self.episode(6, "Fictional Six")]
        self.assertTrue(syncer.update_home(episodes, self.home))
        before = self.home.read_bytes()
        stamp = self.home.stat().st_mtime_ns
        self.assertFalse(syncer.update_home(list(reversed(episodes)), self.home))
        self.assertEqual(self.home.read_bytes(), before)
        self.assertEqual(self.home.stat().st_mtime_ns, stamp)

    def test_missing_markers_stop_the_import_before_anything_is_written(self):
        self.home.write_text("<p>no markers</p>", encoding="utf-8")
        with self.assertRaises(syncer.FeedError):
            syncer.update_home([self.episode(1)], self.home)
        self.assertEqual(self.home.read_text(encoding="utf-8"), "<p>no markers</p>")

    def test_full_sync_updates_the_home_card_and_a_rerun_changes_nothing(self):
        work = Path(self.temp.name)
        archive_path, index_path, pages = work / "episodes.json", work / "podcast-index.html", work / "episodes"
        archive_path.write_text(json.dumps({"episodes": [
            {**self.episode(n, f"Fictional Legacy {n}"), "guid": f"legacy:fictional-{n}", "alternate_guids": [], "source": "manual"}
            for n in (2, 1, 17, 3)
        ]}), encoding="utf-8")
        index_path.write_text(f"{syncer.MANAGED_START}{syncer.MANAGED_END}", encoding="utf-8")
        run = lambda: syncer.sync(feed_file=FIXTURES / "buzzsprout-sample.xml", archive_path=archive_path,
                                  index_path=index_path, episodes_dir=pages, home_path=self.home)
        run()
        newest = max(int(e["episode_number"]) for e in json.loads(archive_path.read_text(encoding="utf-8"))["episodes"])
        self.assertGreater(newest, 17)
        self.assertIn(self.label(newest), self.card())
        before = self.home.read_bytes()
        repeat = run()
        self.assertEqual(repeat["added"], 0)
        self.assertEqual(self.home.read_bytes(), before)

    def test_live_home_page_shows_the_newest_archived_episode(self):
        archive = syncer.read_archive(PROJECT_ROOT / "content" / "episodes.json")
        newest = syncer.latest_episode(archive["episodes"])
        home = (PROJECT_ROOT / "index.html").read_text(encoding="utf-8")
        self.assertIn(syncer.render_home_latest(archive["episodes"]), home)
        self.assertIn(self.label(int(newest['episode_number'])), home)


class SupportLinkTests(unittest.TestCase):
    def test_episode_page_has_one_support_link_under_the_player(self):
        episode = {"episode_number": 7, "title": "T", "description": "D", "audio_url": "https://example.test/a.mp3",
                   "audio_type": "audio/mpeg", "source": "buzzsprout"}
        page = syncer._episode_page(episode, [episode])
        self.assertEqual(page.count("Support the show"), 1)
        self.assertIn('href="https://www.buzzsprout.com/2606659/support" target="_blank" rel="noopener noreferrer"', page)
        self.assertLess(page.index("</audio>"), page.index("Support the show"))


if __name__ == "__main__":
    unittest.main()

