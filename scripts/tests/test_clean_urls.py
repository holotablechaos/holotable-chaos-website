"""Clean addresses: internal links use the folder form (podcast/, not podcast/index.html) and extensionless
pages (episodes/episode-23, not episode-23.html); old addresses keep working (real file names are unchanged);
canonical links go on indexable pages only; the address cleanup keeps the query string and hash. No network."""

import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import add_canonical_links as canon  # noqa: E402
import build_qotw  # noqa: E402
import stage_pages  # noqa: E402
import sync_buzzsprout as sb  # noqa: E402

LINK = re.compile(r'(?:href|action|data-admin-href)="([^"]*)"')
OLD_FORM = re.compile(r'(?:^|/)index\.html(?:[?#]|$)|(?:episode-\d+|profile|question-of-the-week)\.html(?:[?#]|$)')
JS_OLD_FORM = re.compile(r'''(?:href:|new URL\(|accountHref =)\s*[`"'][^`"']*(?:index\.html|(?:episode-(?:\d+|\$\{[^}]+\})|profile|question-of-the-week)\.html)''')


def internal_links(text):
    return [u for u in LINK.findall(text) if not re.match(r"^(?:[a-z]+:|//|#)", u)]


def site_pages():
    return [ROOT / p for p in stage_pages.make_plan(ROOT, ROOT / "_site").files if p.endswith(".html")]


class CleanLinkTests(unittest.TestCase):
    def test_no_page_links_to_an_index_html_or_html_page_address(self):
        pages = site_pages()
        self.assertGreaterEqual(len(pages), 38)
        for page in pages:
            with self.subTest(page=page.relative_to(ROOT).as_posix()):
                bad = [u for u in internal_links(page.read_text(encoding="utf-8")) if OLD_FORM.search(u)]
                self.assertEqual(bad, [])

    def test_links_keep_their_hash_and_query(self):
        account = (ROOT / "members" / "index.html").read_text(encoding="utf-8")
        home = (ROOT / "index.html").read_text(encoding="utf-8")
        self.assertIn('href="community/#general-questions-feedback"', home)
        self.assertIn('href="podcast/"', home)
        self.assertIn('href="./"', (ROOT / "podcast" / "index.html").read_text(encoding="utf-8"))
        self.assertIn('href="episodes/episode-1"', (ROOT / "podcast" / "index.html").read_text(encoding="utf-8"))
        self.assertIn('href="../../"', (ROOT / "podcast" / "episodes" / "episode-1.html").read_text(encoding="utf-8"))
        self.assertIn('href="../account/"', account)

    def test_scripts_build_clean_links(self):
        for path in sorted(ROOT.glob("**/*.js")):
            relative = path.relative_to(ROOT).as_posix()
            if relative.startswith(("scripts/", "_site/", "node_modules/", "tests/")):  # tests/browser holds test code and its node_modules
                continue
            with self.subTest(script=relative):
                self.assertIsNone(JS_OLD_FORM.search(path.read_text(encoding="utf-8")))
        search = (ROOT / "assets" / "js" / "site-search.js").read_text(encoding="utf-8")
        self.assertIn("podcast/episodes/episode-${c.episode}?comment=${encodeURIComponent(c.id)}#comments", search)
        self.assertIn("members/profile?id=", search)

    def test_search_index_links_are_clean(self):
        import build_search_index
        items = build_search_index.build(ROOT)["items"]
        self.assertTrue(any(i["type"] == "page" for i in items))
        self.assertEqual([i["url"] for i in items if OLD_FORM.search(i["url"])], [])
        pages = {i["title"]: i["url"] for i in items if i["type"] == "page"}
        self.assertEqual(pages["Account: Activity"], "account/#activity")
        self.assertEqual(pages["Podcast"], "podcast/")

    def test_generated_templates_use_clean_links(self):
        episode = {"episode_number": 42, "title": "A fictional episode", "description": "Fictional notes.", "published_at": "2026-12-01T05:00:00Z",
                   "audio_url": "https://example.test/42.mp3"}
        page = sb._episode_page(episode)
        self.assertEqual([u for u in internal_links(page) if OLD_FORM.search(u)], [])
        self.assertIn('href="../../"', page)
        self.assertIn('<script src="../../assets/js/clean-url.js"></script>', page)
        self.assertIn('href="podcast/episodes/episode-42"', sb.render_home_latest([episode]))
        state = build_qotw.resolve(build_qotw.load_content(), build_qotw.load_episodes())
        qotw = build_qotw.render_page(state)
        self.assertEqual([u for u in internal_links(qotw) if OLD_FORM.search(u)], [])
        self.assertIn('<script src="../assets/js/clean-url.js"></script>', qotw)

    def test_rerunning_the_generators_with_no_new_episode_changes_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for relative in ("index.html", "community/index.html", "community/question-of-the-week.html", "community/qotw.json", "podcast/index.html"):
                (root / relative).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy(ROOT / relative, root / relative)
            shutil.copytree(ROOT / "podcast" / "episodes", root / "podcast" / "episodes")
            before = {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}
            build_qotw.build_site(build_qotw.load_content(), build_qotw.load_episodes(), root)
            episodes = sb.read_archive()["episodes"]
            sb.update_index(episodes, root / "podcast" / "index.html")
            sb.update_home(episodes, root / "index.html")
            sb.update_episode_navigation(episodes, root / "podcast" / "episodes")
            after = {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}
            changed = sorted(p.relative_to(root).as_posix() for p in after if before.get(p) != after[p])
            self.assertEqual(changed, [])

    def test_old_addresses_keep_working(self):
        # Every page is still published under its real file name, so /podcast/index.html and
        # /podcast/episodes/episode-23.html still load; nothing was renamed.
        files = set(stage_pages.make_plan(ROOT, ROOT / "_site").files)
        for relative in ("index.html", "podcast/index.html", "account/index.html", "admin/index.html", "members/profile.html",
                         "community/question-of-the-week.html", "podcast/episodes/episode-23.html"):
            self.assertIn(relative, files)

    def test_every_page_loads_the_address_cleanup_early(self):
        for page in site_pages():
            text = page.read_text(encoding="utf-8")
            depth = len(page.relative_to(ROOT).parts) - 1
            with self.subTest(page=page.relative_to(ROOT).as_posix()):
                head = text.split("</head>")[0]
                self.assertIn(f'<script src="{"../" * depth}assets/js/clean-url.js"></script>', head)
                first_script = re.search(r"<script\b[^>]*>", text).group(0)
                self.assertIn("clean-url.js", first_script)


class AddressCleanupTests(unittest.TestCase):
    """Runs assets/js/clean-url.js with a stand-in window and checks the address it shows."""

    @unittest.skipUnless(shutil.which("node"), "node is not installed")
    def test_index_html_is_dropped_and_query_and_hash_are_kept(self):
        harness = r"""
const fs = require("fs");
const code = fs.readFileSync(process.argv[1], "utf8");
const out = [];
for (const href of JSON.parse(process.argv[2])) {
  const url = new URL(href);
  let shown = url.pathname + url.search + url.hash;
  const window = { location: { pathname: url.pathname, search: url.search, hash: url.hash },
                   history: { state: null, replaceState: (s, t, u) => { shown = u; } } };
  new Function("window", code)(window);
  out.push(shown);
}
console.log(JSON.stringify(out));
"""
        cases = {
            "https://holotablechaos.com/index.html": "/",
            "https://holotablechaos.com/podcast/index.html": "/podcast/",
            "https://holotablechaos.com/account/index.html?code=abc123#activity": "/account/?code=abc123#activity",
            "https://holotablechaos.com/account/index.html#error=access_denied&error_description=x": "/account/#error=access_denied&error_description=x",
            "https://holotablechaos.com/search/index.html?q=grand+arena": "/search/?q=grand+arena",
            "https://holotablechaos.com/podcast/episodes/episode-23.html?comment=1#comments": "/podcast/episodes/episode-23.html?comment=1#comments",
            "https://holotablechaos.com/podcast/episodes/episode-23?comment=1#comments": "/podcast/episodes/episode-23?comment=1#comments",
            "https://holotablechaos.com/account/": "/account/",
            "https://holotablechaos.com/members/profile?id=x": "/members/profile?id=x",
        }
        result = subprocess.run(["node", "-e", harness, str(ROOT / "assets" / "js" / "clean-url.js"), json.dumps(list(cases))],
                                capture_output=True, text=True, check=True)
        self.assertEqual(json.loads(result.stdout), list(cases.values()))


class CanonicalLinkTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.site = Path(cls.tmp.name)
        for page in site_pages():
            target = cls.site / page.relative_to(ROOT)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(page, target)
        canon.main([str(cls.site)])

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def canonical(self, relative):
        found = re.findall(r'<link rel="canonical" href="([^"]*)" />', (self.site / relative).read_text(encoding="utf-8"))
        return found

    def test_indexable_pages_get_their_clean_address(self):
        self.assertEqual(canon.SITE_URL, "https://holotablechaos.com")
        expected = {
            "index.html": "https://holotablechaos.com/",
            "podcast/index.html": "https://holotablechaos.com/podcast/",
            "podcast/episodes/episode-23.html": "https://holotablechaos.com/podcast/episodes/episode-23",
            "community/question-of-the-week.html": "https://holotablechaos.com/community/question-of-the-week",
            "resources/index.html": "https://holotablechaos.com/resources/",
            "about/index.html": "https://holotablechaos.com/about/",
            "privacy/index.html": "https://holotablechaos.com/privacy/",
            "terms/index.html": "https://holotablechaos.com/terms/",
            "roster-review/index.html": "https://holotablechaos.com/roster-review/",
            "community/index.html": "https://holotablechaos.com/community/",
        }
        for relative, url in expected.items():
            self.assertEqual(self.canonical(relative), [url], relative)

    def test_noindex_pages_and_search_get_none(self):
        for relative in ("account/index.html", "admin/index.html", "members/index.html", "members/profile.html", "search/index.html"):
            self.assertEqual(self.canonical(relative), [], relative)
        for page in self.site.rglob("*.html"):
            text = page.read_text(encoding="utf-8")
            if "noindex" in text:
                self.assertNotIn('rel="canonical"', text, page.name)

    def test_every_canonical_matches_its_page_and_a_rerun_changes_nothing(self):
        before = {p: p.read_bytes() for p in self.site.rglob("*.html")}
        canon.main([str(self.site)])
        self.assertEqual(before, {p: p.read_bytes() for p in self.site.rglob("*.html")})
        count = 0
        for page in self.site.rglob("*.html"):
            relative = page.relative_to(self.site).as_posix()
            for url in self.canonical(relative):
                count += 1
                self.assertEqual(url, canon.canonical_url(relative))
                self.assertNotRegex(url, r"index\.html|\.html$")
        self.assertGreaterEqual(count, 33)

    def test_the_repository_pages_are_untouched(self):
        self.assertNotIn('rel="canonical"', (ROOT / "index.html").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
