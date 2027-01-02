#!/usr/bin/env python3
"""Write podcast/episodes.json into the staged site (_site/) for the database's hourly episode sync.

It lists each published episode's number, title, original publication time (to the second) and length,
taken from content/episodes.json. Badges such as Archive and Early Listener use it. It runs in the Pages
deploy after scripts/stage_pages.py and only writes into the staged folder, never the repository.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ARCHIVE = ROOT / "content" / "episodes.json"
sys.path.insert(0, str(Path(__file__).resolve().parent))
import sync_buzzsprout  # noqa: E402  (plain_text and strip_show_footer)

SUMMARY_MAX = 300
# Where the summary stops: the question is announced on its own line, and Buzzsprout adds "Send us a message".
SUMMARY_CUT = re.compile(r"question of the week\s*:|send us a (?:text message|text|message)", re.IGNORECASE)


def announcement_summary(description: str | None) -> str:
    """Plain text for the Discord announcement: no markup, links, mentions or footer, at most 300 characters."""
    text = sync_buzzsprout.strip_show_footer(str(description or ""))
    cut = SUMMARY_CUT.search(text)
    if cut:
        text = text[: cut.start()]
    text = sync_buzzsprout.plain_text(text)
    text = re.sub(r"https?://\S+|\S+@\S+", "", text)
    text = re.sub(r"[@<>]", "", text)  # no mentions, and nothing Discord could read as a tag
    text = " ".join(text.split())
    if len(text) <= SUMMARY_MAX:
        return text
    clipped = text[: SUMMARY_MAX - 1]
    if " " in clipped[SUMMARY_MAX // 2:]:
        clipped = clipped[: clipped.rfind(" ")]
    return clipped.rstrip(" ,;:-") + "\u2026"


def published_question_episodes(site: Path) -> set[int]:
    """Episodes that have a Question of the Week, as the site publishes them (community/qotw.json)."""
    try:
        feed = json.loads((site / "community" / "qotw.json").read_text(encoding="utf-8"))
        return {int(q["episode"]) for q in feed.get("questions", []) if isinstance(q.get("episode"), int)}
    except (OSError, ValueError, AttributeError, KeyError):
        return set()


def build(archive: dict, site: Path) -> dict:
    staged = {int(m.group(1)) for p in (site / "podcast" / "episodes").glob("episode-*.html")
              if (m := re.fullmatch(r"episode-(\d+)\.html", p.name))}
    has_question = published_question_episodes(site)
    episodes = []
    for item in archive.get("episodes", []):
        number = item.get("episode_number")
        if not isinstance(number, int) or number not in staged:
            continue
        published = item.get("published_at")
        duration = item.get("duration")
        episodes.append({
            "number": number,
            "title": item.get("title") or f"Episode {number}",
            "published_at": published if isinstance(published, str) and re.match(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}", published) else None,
            "summary": announcement_summary(item.get("description")),
            "has_question": number in has_question,
            "duration_seconds": int(duration) if isinstance(duration, (int, str)) and str(duration).isdigit() and 0 < int(duration) <= 86400 else None,
        })
    # Episodes with a page but no archive entry still count as existing.
    known = {e["number"] for e in episodes}
    episodes += [{"number": n, "title": f"Episode {n}", "published_at": None, "summary": "", "has_question": n in has_question, "duration_seconds": None} for n in sorted(staged - known)]
    episodes.sort(key=lambda e: e["number"])
    return {"schema": 1, "episodes": episodes}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("site", type=Path, help="the staged site folder (normally _site)")
    parser.add_argument("--archive", type=Path, default=ARCHIVE)
    args = parser.parse_args(argv)
    if not (args.site / "podcast" / "episodes").is_dir():
        print(f"No staged episode pages in {args.site}; nothing to do.")
        return 0
    index = build(json.loads(args.archive.read_text(encoding="utf-8")), args.site)
    (args.site / "podcast" / "episodes.json").write_text(json.dumps(index, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"Episode list written with {len(index['episodes'])} episodes.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
