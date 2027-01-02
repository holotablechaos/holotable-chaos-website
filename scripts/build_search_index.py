#!/usr/bin/env python3
"""Build the static search index (search-index.json) into the staged site (_site/).

It covers public content only: episode titles and descriptions, Question of the Week questions, the
Resources cards and a fixed list of the site's pages and account tabs (PAGES: names, descriptions and
keywords, never anything about a person). Comments and people are searched live through database functions instead, and are
never written here. Runs in the Pages deploy after scripts/stage_pages.py and only writes into the
staged folder, never the repository. The site loads the file only when search is first opened.
"""

from __future__ import annotations

import argparse
import html
import json
import re
import sys
from html.parser import HTMLParser
from pathlib import Path


def _clean(text: str) -> str:
    return re.sub(r"\s+", " ", html.unescape(text or "")).strip()


class _EpisodePage(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.title = ""
        self.description = ""
        self._in_h1 = False

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "meta" and attrs.get("name") == "description":
            self.description = attrs.get("content") or ""
        if tag == "h1":
            self._in_h1 = True

    def handle_endtag(self, tag):
        if tag == "h1":
            self._in_h1 = False

    def handle_data(self, data):
        if self._in_h1:
            self.title += data


class _ResourcesPage(HTMLParser):
    """Collects each card (kicker, title, description, link) and the group heading it sits under."""

    def __init__(self) -> None:
        super().__init__()
        self.cards: list[dict] = []
        self.group_id = ""
        self.group_title = ""
        self._card: dict | None = None
        self._field: str | None = None

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        classes = (attrs.get("class") or "").split()
        if tag == "section" and "resource-group" in classes:
            self.group_id = attrs.get("aria-labelledby") or ""
            self.group_title = ""
        elif tag == "h2" and self._card is None and attrs.get("id") == self.group_id and self.group_id:
            self._field = "group"
        elif tag == "article" and "episode-card" in classes and self.group_id:
            self._card = {"kicker": "", "title": "", "description": "", "link": "", "group_id": self.group_id, "group": self.group_title}
        elif self._card is not None:
            if tag == "span" and "card-kicker" in classes:
                self._field = "kicker"
            elif tag == "h2":
                self._field = "title"
            elif tag == "p" and "episode-description" in classes:
                self._field = "description"
            elif tag == "a" and attrs.get("href", "").startswith("https://"):
                self._card["link"] = attrs["href"]

    def handle_endtag(self, tag):
        if tag in ("span", "h2", "p"):
            self._field = None
        if tag == "article" and self._card is not None:
            if self._card["title"]:
                self.cards.append(self._card)
            self._card = None

    def handle_data(self, data):
        if self._field == "group":
            self.group_title += data
        elif self._field and self._card is not None:
            self._card[self._field] += data


# The "Pages" group: the main pages and every account tab, with words people would type. Fixed text only,
# never anything about a person. Account links work signed out too (they lead to the sign-in screen).
PAGES: tuple[dict, ...] = (
    {"title": "Podcast", "url": "podcast/", "text": "Every Holotable Chaos episode, with a topic filter.",
     "keywords": "episodes archive listen show audio"},
    {"title": "Resources", "url": "resources/", "text": "Community tools and the upcoming SWGoH events calendar.",
     "keywords": "tools guides calculators events calendar links"},
    {"title": "Community", "url": "community/", "text": "Community segments: Question of the Week, leaderboards, topic voting and feedback.",
     "keywords": "segments qotw contact feedback questions suggestions"},
    {"title": "Roster review", "url": "roster-review/", "text": "Apply to have your SWGoH roster reviewed on the show.",
     "keywords": "apply application roster review ally code"},
    {"title": "Be a guest on the show", "url": "community/be-a-guest/", "text": "Want to talk SWGoH on Holotable Chaos? Tell us about yourself and what you would like to talk about.",
     "keywords": "guest apply application be a guest interview appear on the show talk"},
    {"title": "About", "url": "about/", "text": "Who makes Holotable Chaos and what the show is about.",
     "keywords": "hosts crew about the show who"},
    {"title": "Members", "url": "members/", "text": "The member list: listeners who chose to be listed.",
     "keywords": "member list directory listeners people profiles"},
    {"title": "Leaderboards", "url": "community/#leaderboards", "text": "Who has commented and answered the most.",
     "keywords": "leaderboard rankings top listeners scores"},
    {"title": "Topic voting", "url": "community/#topic-voting", "text": "Suggest and vote on topics for future episodes.",
     "keywords": "topics vote voting suggest ideas future episodes"},
    {"title": "Privacy policy", "url": "privacy/", "text": "What the site stores and how it is used.",
     "keywords": "privacy policy data cookies gdpr personal information"},
    {"title": "Terms", "url": "terms/", "text": "The terms of use for the site.",
     "keywords": "terms of use rules conditions"},
    {"title": "Search", "url": "search/", "text": "Search episodes, resources, questions, comments and pages.",
     "keywords": "search find"},
    {"title": "Account: Profile", "url": "account/#profile", "text": "Your display name, avatar, in-game name, ally code and bio.",
     "keywords": "profile display name avatar picture in-game name ally code swgoh.gg bio about you account settings"},
    {"title": "Account: Privacy", "url": "account/#privacy", "text": "Choose whether you appear in the member list and who sees your profile and badges.",
     "keywords": "privacy member list listed who sees my profile visibility badges hide"},
    {"title": "Account: Sign-in", "url": "account/#sign-in-methods", "text": "Connect Discord or Google and sync your Discord role.",
     "keywords": "sign-in sign in login discord google connect link accounts sync my role"},
    {"title": "Account: Alerts", "url": "account/#alerts", "text": "Choose which Discord notifications you get.",
     "keywords": "alerts notifications new episodes digest discord ping notify"},
    {"title": "Account: Activity", "url": "account/#activity", "text": "Your badges, streak, history and roster review status.",
     "keywords": "activity badges streak history roster review status achievements"},
    {"title": "Account: Listening", "url": "account/#listening", "text": "Your favorites, listen later list, listened episodes and listening history.",
     "keywords": "listening favorites favourites listen later listened history episodes progress"},
    {"title": "Account: Your data", "url": "account/#your-data", "text": "Download your data or delete your account.",
     "keywords": "your data download export delete account remove close"},
)


def build(site: Path) -> dict:
    items: list[dict] = []
    pages = sorted((site / "podcast" / "episodes").glob("episode-*.html"),
                   key=lambda p: -int(re.search(r"(\d+)", p.name).group(1)))
    for page in pages:
        number = int(re.search(r"(\d+)", page.name).group(1))
        parser = _EpisodePage()
        parser.feed(page.read_text(encoding="utf-8"))
        items.append({"type": "episode", "title": f"Episode {number}: {_clean(parser.title)}", "text": _clean(parser.description),
                      "url": f"podcast/episodes/episode-{number}"})
    qotw = site / "community" / "qotw.json"
    if qotw.exists():
        feed = json.loads(qotw.read_text(encoding="utf-8"))
        current = feed.get("current_episode")
        for question in sorted(feed.get("questions") or [], key=lambda q: -(q.get("episode") or 0)):
            if not isinstance(question, dict) or not question.get("text"):
                continue
            anchor = "current-question-title" if question.get("episode") == current else "qotw-archive-title"
            items.append({"type": "qotw", "title": f"QotW #{question.get('episode')}: {_clean(question['text'])}",
                          "text": _clean(question.get("episode_title") or ""), "url": f"community/question-of-the-week#{anchor}"})
    resources = site / "resources" / "index.html"
    if resources.exists():
        parser = _ResourcesPage()
        parser.feed(resources.read_text(encoding="utf-8"))
        for card in parser.cards:
            items.append({"type": "resource", "title": _clean(card["title"]),
                          "text": " · ".join(x for x in (_clean(card["kicker"]), _clean(card["description"])) if x),
                          "url": f"resources/#{card['group_id']}", "link": card["link"], "group": _clean(card["group"])})
    for page in PAGES:
        items.append({"type": "page", "title": page["title"], "text": page["text"], "url": page["url"], "keywords": page["keywords"]})
    return {"schema": 1, "items": items}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("site", type=Path, help="the staged site folder (normally _site)")
    args = parser.parse_args(argv)
    if not args.site.is_dir():
        print(f"No staged site in {args.site}; nothing to do.")
        return 0
    index = build(args.site)
    (args.site / "search-index.json").write_text(json.dumps(index, ensure_ascii=False, separators=(",", ":")) + "\n", encoding="utf-8")
    counts = {t: sum(1 for i in index["items"] if i["type"] == t) for t in ("episode", "qotw", "resource", "page")}
    print(f"Search index written: {counts['episode']} episodes, {counts['qotw']} questions, {counts['resource']} resources, {counts['page']} pages.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
