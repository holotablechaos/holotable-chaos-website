"""Tests for the static search index built into the staged site. Uses the real staged pages (no network)."""

import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import build_search_index as bsi  # noqa: E402


class SearchIndexTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        site = Path(cls.tmp.name)
        (site / "podcast" / "episodes").mkdir(parents=True)
        for page in (ROOT / "podcast" / "episodes").glob("episode-*.html"):
            shutil.copy(page, site / "podcast" / "episodes" / page.name)
        (site / "community").mkdir()
        shutil.copy(ROOT / "community" / "qotw.json", site / "community" / "qotw.json")
        (site / "resources").mkdir()
        shutil.copy(ROOT / "resources" / "index.html", site / "resources" / "index.html")
        cls.site = site
        cls.index = bsi.build(site)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def of(self, kind):
        return [i for i in self.index["items"] if i["type"] == kind]

    def test_every_episode_page_is_indexed_newest_first(self):
        episodes = self.of("episode")
        self.assertEqual(len(episodes), len(list((ROOT / "podcast" / "episodes").glob("episode-*.html"))))
        newest = max(int(p.stem.split("-")[1]) for p in (ROOT / "podcast" / "episodes").glob("episode-*.html"))
        self.assertTrue(episodes[0]["title"].startswith(f"Episode {newest}: "))
        self.assertEqual(episodes[0]["url"], f"podcast/episodes/episode-{newest}")
        self.assertTrue(all(e["text"] for e in episodes))

    def test_questions_and_resources_are_indexed(self):
        self.assertTrue(self.of("qotw"))
        self.assertTrue(all(q["url"].startswith("community/question-of-the-week#") for q in self.of("qotw")))
        resources = self.of("resource")
        self.assertGreaterEqual(len(resources), 5)
        darksaber = next(r for r in resources if r["title"] == "DarkSaber")
        self.assertEqual(darksaber["link"], "https://darksaber.win/")
        self.assertTrue(darksaber["url"].startswith("resources/#"))
        self.assertIn("Grand Arena", darksaber["text"])

    def test_one_word_finds_episodes_and_resources_at_once(self):
        hits = {i["type"] for i in self.index["items"] if "grand arena" in (i["title"] + " " + i["text"]).lower()}
        self.assertTrue({"episode", "resource"} <= hits)

    def test_only_public_page_content_is_included(self):
        text = json.dumps(self.index)
        for private in ('"ally_code"', '"author"', '"body"', '"bio"', "@example", '"email"', '"in_game_name"'):
            self.assertNotIn(private, text)
        self.assertNotRegex(text, r"\bundefined\b|: null")
        self.assertEqual(set(i["type"] for i in self.index["items"]), {"episode", "qotw", "resource", "page"})

    def test_main_writes_the_file_and_reruns_are_identical(self):
        self.assertEqual(bsi.main([str(self.site)]), 0)
        first = (self.site / "search-index.json").read_text()
        bsi.main([str(self.site)])
        self.assertEqual(first, (self.site / "search-index.json").read_text())

    # ---------- the Pages group ----------
    def find(self, query, kind="page"):
        """Mirrors matchStatic() in assets/js/site-search.js: every word must appear; title matches rank first."""
        terms = query.lower().split()
        hits = []
        for item in self.of(kind):
            title = item["title"].lower()
            text = " ".join([title, item.get("text", ""), item.get("group", ""), item.get("keywords", "")]).lower()
            if all(t in text for t in terms):
                hits.append((-sum(t in title for t in terms), len(hits), item["title"]))
        return [title for _, _, title in sorted(hits)]

    def test_pages_cover_the_main_pages_and_every_account_tab(self):
        pages = {p["title"]: p["url"] for p in self.of("page")}
        for title in ("Podcast", "Resources", "Community", "Roster review", "About", "Members", "Leaderboards", "Topic voting",
                      "Privacy policy", "Terms", "Search"):
            self.assertIn(title, pages)
        tabs = {"Profile": "profile", "Privacy": "privacy", "Sign-in": "sign-in-methods", "Alerts": "alerts",
                "Activity": "activity", "Listening": "listening", "Your data": "your-data"}
        for name, tab in tabs.items():
            self.assertEqual(pages[f"Account: {name}"], f"account/#{tab}")
            self.assertIn(f'id="{tab}"', (ROOT / "account" / "index.html").read_text(encoding="utf-8"))
        for page in self.of("page"):
            self.assertTrue(page["text"] and page["keywords"])
            path = page["url"].split("#")[0]
            target = ROOT / (path + "index.html" if path.endswith("/") else path)  # clean address: folder -> index.html
            self.assertTrue(target.is_file(), page["url"])

    def test_people_find_the_account_tabs_by_the_words_they_type(self):
        self.assertIn("Account: Activity", self.find("badges"))
        self.assertIn("Account: Activity", self.find("milestones"))
        self.assertIn("Account: Listening", self.find("favorites"))
        self.assertEqual(self.find("delete account"), ["Account: Your data"])
        self.assertIn("Account: Sign-in", self.find("sync my role"))
        self.assertIn("Account: Alerts", self.find("notifications"))
        self.assertIn("Account: Privacy", self.find("who sees my profile"))

    def test_pages_hold_no_personal_data(self):
        pages = json.dumps(self.of("page"))
        self.assertNotRegex(pages, r"@|\bundefined\b|\bnull\b|members/profile\.html|\?id=|https?://")
        for page in self.of("page"):
            self.assertEqual(set(page), {"type", "title", "text", "url", "keywords"})
        self.assertEqual(len(self.of("page")), len(bsi.PAGES))


if __name__ == "__main__":
    unittest.main()
