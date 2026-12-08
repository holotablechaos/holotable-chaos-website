#!/usr/bin/env python3
"""Merge Buzzsprout RSS episodes into the permanent static site archive.

Run from any directory with: python scripts/sync_buzzsprout.py
For offline checks: python scripts/sync_buzzsprout.py --feed-file scripts/fixtures/buzzsprout-sample.xml
"""

from __future__ import annotations

import argparse
import email.utils
import html
import json
import os
import re
import sys
import tempfile
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from datetime import timezone
from html.parser import HTMLParser
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
ARCHIVE_PATH = ROOT / "content" / "episodes.json"
PODCAST_INDEX = ROOT / "podcast" / "index.html"
EPISODES_DIR = ROOT / "podcast" / "episodes"
HOME_INDEX = ROOT / "index.html"
FEED_URL = "https://rss.buzzsprout.com/2606659.rss"
MANAGED_START = "<!-- BUZZSPROUT_IMPORTS_START -->"
MANAGED_END = "<!-- BUZZSPROUT_IMPORTS_END -->"
HOME_LATEST_START = "<!-- LATEST_EPISODE_HOME_START -->"
HOME_LATEST_END = "<!-- LATEST_EPISODE_HOME_END -->"
HOME_FALLBACK_SUMMARY = "Listen to the latest Holotable Chaos episode."
EPISODE_NAV_START = "<!-- HOLOTABLE_EPISODE_NAV_START -->"
EPISODE_NAV_END = "<!-- HOLOTABLE_EPISODE_NAV_END -->"
UNWANTED_TITLE_PREFIX = re.compile(r"^\s*about\s+episode\s+15\b", re.IGNORECASE)
EPISODE_PROMO_COPY = re.compile(
    r"\s*Want your roster reviewed,\s*have a Question of the Week answer,\s*or a Chaos of the Week submission\?"
    r"\s*Send your ally code,\s*questions,\s*and stories to\s+holotablechaos@gmail\.com\s*,?\s*"
    r"check out the website for SWGoH resources and past episodes,\s*or join the Holotable Chaos Discord\s*\.?",
    re.IGNORECASE,
)
NS = {
    "itunes": "http://www.itunes.com/dtds/podcast-1.0.dtd",
    "content": "http://purl.org/rss/1.0/modules/content/",
}


class FeedError(Exception):
    """An unavailable, invalid, or unusable RSS feed."""


class TextExtractor(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.parts: list[str] = []

    def handle_data(self, data: str) -> None:
        value = " ".join(data.split())
        if value:
            self.parts.append(value)


def plain_text(value: str | None) -> str:
    if not value:
        return ""
    parser = TextExtractor()
    parser.feed(html.unescape(value))
    parser.close()
    return " ".join(" ".join(parser.parts).split())


def child_text(parent: ET.Element, path: str) -> str:
    child = parent.find(path, NS)
    return (child.text or "").strip() if child is not None else ""


def parse_date(value: str) -> str | None:
    if not value:
        return None
    try:
        parsed = email.utils.parsedate_to_datetime(value)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
        return parsed.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")
    except (TypeError, ValueError, OverflowError):
        return None


def episode_number(item: ET.Element, title: str) -> int | None:
    number = child_text(item, "itunes:episode")
    if number.isdigit() and int(number) > 0:
        return int(number)
    match = re.search(r"\b(?:episode|ep\.?)[\s#:-]*(\d+)\b", title, re.IGNORECASE)
    return int(match.group(1)) if match else None


def parse_feed(xml_bytes: bytes) -> list[dict[str, Any]]:
    """Parse RSS 2.0 before any archive or site file is modified."""
    if re.search(br"<!\s*(?:DOCTYPE|ENTITY)\b", xml_bytes, re.IGNORECASE):
        raise FeedError("The feed contains a prohibited XML declaration.")
    try:
        root = ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        raise FeedError(f"The RSS feed is malformed: {exc}") from exc
    if root.tag != "rss":
        raise FeedError("The response is not an RSS 2.0 feed.")
    channel = root.find("channel")
    if channel is None:
        raise FeedError("The RSS feed is missing its channel.")

    items: list[dict[str, Any]] = []
    for position, item in enumerate(channel.findall("item")):
        title = child_text(item, "title")
        enclosure = item.find("enclosure")
        audio_url = enclosure.get("url", "").strip() if enclosure is not None else ""
        link = child_text(item, "link")
        guid = child_text(item, "guid") or audio_url or link
        if not title or not guid:
            # An item without an identity or title cannot be safely archived.
            continue
        description = (
            child_text(item, "content:encoded")
            or child_text(item, "itunes:summary")
            or child_text(item, "description")
        )
        artwork_element = item.find("itunes:image", NS)
        artwork = artwork_element.get("href", "").strip() if artwork_element is not None else ""
        items.append(
            {
                "guid": guid,
                "episode_number": episode_number(item, title),
                "title": plain_text(title),
                "description": plain_text(description),
                "published_at": parse_date(child_text(item, "pubDate")),
                "audio_url": audio_url,
                "audio_type": enclosure.get("type", "").strip() if enclosure is not None else "",
                "duration": child_text(item, "itunes:duration") or None,
                "link": link,
                "artwork_url": artwork,
                "_position": position,
            }
        )
    if not items and channel.findall("item"):
        raise FeedError("The RSS feed has items, but none have a usable title and stable identifier.")
    return items


def read_feed(url: str, feed_file: Path | None = None) -> bytes:
    if feed_file:
        try:
            return feed_file.read_bytes()
        except OSError as exc:
            raise FeedError(f"Could not read fixture {feed_file}: {exc}") from exc
    request = urllib.request.Request(url, headers={"User-Agent": "HolotableChaosRSSSync/1.0"})
    try:
        with urllib.request.urlopen(request, timeout=25) as response:
            if response.status < 200 or response.status >= 300:
                raise FeedError(f"RSS server returned HTTP {response.status}.")
            data = response.read(10 * 1024 * 1024 + 1)
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise FeedError(f"Could not fetch Buzzsprout RSS: {exc}") from exc
    if len(data) > 10 * 1024 * 1024:
        raise FeedError("The RSS response exceeded the 10 MB safety limit.")
    return data


def read_archive(path: Path = ARCHIVE_PATH) -> dict[str, Any]:
    try:
        archive = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise FeedError(f"Could not read the permanent episode archive: {exc}") from exc
    if not isinstance(archive, dict) or not isinstance(archive.get("episodes"), list):
        raise FeedError("The permanent episode archive has an invalid structure.")
    return archive


def _clean_summary(description: str) -> str:
    if not description:
        return "Listen to the latest Holotable Chaos episode."
    if len(description) <= 210:
        return description
    return description[:207].rsplit(" ", 1)[0].rstrip(" .,;:") + "…"


# Phrases that open the show's call-to-action footer, whatever its exact wording.
FOOTER_MARKERS = re.compile(
    r"want (?:your|us to (?:review|look at) your) roster|roster (?:you )?want (?:us )?to (?:review|look at)"
    r"|have a question of the week answer|send (?:us )?your (?:ally codes?|answers?|questions|stories|rosters?)"
    r"|(?:e-?mail|reach|contact) us\b|holotablechaos@gmail\.com|check out the website|visit (?:the|our) website"
    r"|join (?:the|our) (?:[\w ]{0,30})?discord|follow us on",
    re.IGNORECASE,
)
MAX_FOOTER_LENGTH = 500


def strip_show_footer(description: str) -> str:
    """Remove the call-to-action footer at the end of show notes, whatever its wording.

    The cut starts at the beginning of the sentence holding the first footer phrase, and only
    when what follows is short enough to be a footer, so a mention of Discord or the show's
    email address in the middle of real show notes never removes the rest of them.
    """
    text = str(description or "")
    match = FOOTER_MARKERS.search(text)
    if not match:
        return text.strip()
    boundary = max((m.end() for m in re.finditer(r"[.!?\u2026](?:[\"')\]]*)\s", text[: match.start()])), default=0)
    if len(text) - boundary > MAX_FOOTER_LENGTH:
        return text.strip()
    return text[:boundary].strip()


def _episode_display_description(description: str) -> str:
    """Remove the show-submission footer from episode page copy."""
    return strip_show_footer(EPISODE_PROMO_COPY.sub("", str(description or "")))


def _is_unwanted_episode(episode: dict[str, Any]) -> bool:
    """Match the unwanted RSS item by its title prefix, not mentions in copy."""
    return bool(UNWANTED_TITLE_PREFIX.match(str(episode.get("title") or "")))


def _find_match(episodes: list[dict[str, Any]], item: dict[str, Any]) -> dict[str, Any] | None:
    guid = item["guid"]
    number = item.get("episode_number")
    def title_key(value: str) -> str:
        value = re.sub(r"^(?:episode|ep\.?)\s*\d+\s*[:—–-]?\s*", "", value, flags=re.IGNORECASE)
        return re.sub(r"[^a-z0-9]+", "", value.lower())

    current_title_key = title_key(item["title"])
    for episode in episodes:
        if guid == episode.get("guid") or guid in episode.get("alternate_guids", []):
            return episode
    # Pre-GUID catalog entries and feed records from a republished item can
    # still be associated by matching number and title, never by number alone.
    for episode in episodes:
        existing_title = title_key(episode.get("title", ""))
        same_title = current_title_key and current_title_key == existing_title
        same_number = number and episode.get("episode_number") == number
        if same_title and (same_number or not number):
            return episode
    return None


def merge_items(archive: dict[str, Any], feed_items: list[dict[str, Any]]) -> tuple[dict[str, Any], list[dict[str, Any]], int]:
    excluded_guids = {
        item["guid"] for item in feed_items if _is_unwanted_episode(item) and item.get("guid")
    }
    episodes = [
        episode for episode in archive["episodes"]
        if not (
            episode.get("guid") in excluded_guids
            or excluded_guids.intersection(episode.get("alternate_guids", []))
            or (episode.get("source") == "buzzsprout" and _is_unwanted_episode(episode))
        )
    ]
    by_guid: dict[str, dict[str, Any]] = {}
    for episode in episodes:
        if episode.get("guid"):
            by_guid[episode["guid"]] = episode
        for alias in episode.get("alternate_guids", []):
            by_guid[alias] = episode

    additions: list[dict[str, Any]] = []
    updated = 0
    max_number = max((int(entry.get("episode_number", 0)) for entry in episodes), default=0)
    seen_in_feed: set[str] = set()
    ordered = sorted(
        feed_items,
        key=lambda entry: (entry.get("published_at") or "9999-12-31T23:59:59Z", str(entry.get("guid", "")).casefold()),
    )
    for item in ordered:
        if _is_unwanted_episode(item):
            continue
        guid = item["guid"]
        if guid in seen_in_feed:
            continue
        seen_in_feed.add(guid)
        match = _find_match(episodes, item)
        if match:
            if guid != match.get("guid") and guid not in match.setdefault("alternate_guids", []):
                match["alternate_guids"].append(guid)
                updated += 1
            for field in ("published_at", "description", "audio_url", "audio_type", "duration", "link", "artwork_url"):
                if not match.get(field) and item.get(field):
                    match[field] = item[field]
                    updated += 1
            continue

        # Existing episodes are reconciled by stable GUID above. New records continue
        # the permanent archive's numbering rather than inheriting feed position or
        # a stale RSS episode number after a correction.
        max_number += 1
        assigned_number = max_number
        new_episode = {
            "guid": guid,
            "alternate_guids": [],
            "episode_number": assigned_number,
            "title": item["title"],
            "description": item.get("description", ""),
            "summary": _clean_summary(item.get("description", "")),
            "published_at": item.get("published_at"),
            "audio_url": item.get("audio_url", ""),
            "audio_type": item.get("audio_type", ""),
            "duration": item.get("duration"),
            "link": item.get("link", ""),
            "artwork_url": item.get("artwork_url", ""),
            "source": "buzzsprout",
        }
        episodes.append(new_episode)
        additions.append(new_episode)
        by_guid[guid] = new_episode

    archive["episodes"] = sorted(
        episodes,
        key=lambda entry: int(entry.get("episode_number", 0)),
        reverse=True,
    )
    return archive, additions, updated


def _write_atomic(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary_name: str | None = None
    try:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", newline="\n", dir=path.parent, delete=False) as temporary:
            temporary.write(content)
            temporary_name = temporary.name
        os.replace(temporary_name, path)
    except OSError:
        if temporary_name:
            try:
                os.unlink(temporary_name)
            except OSError:
                pass
        raise


def save_archive(archive: dict[str, Any], path: Path = ARCHIVE_PATH) -> None:
    text = json.dumps(archive, ensure_ascii=False, indent=2) + "\n"
    _write_atomic(path, text)


def render_archive_cards(episodes: list[dict[str, Any]]) -> str:
    imported = [episode for episode in episodes if episode.get("source") == "buzzsprout"]
    imported.sort(key=lambda episode: int(episode.get("episode_number", 0)), reverse=True)
    cards = []
    for episode in imported:
        number = int(episode["episode_number"])
        raw_title = episode.get("title") or f"Episode {number}"
        raw_description = strip_show_footer(episode.get("description", ""))
        title = html.escape(raw_title)
        summary = html.escape(episode.get("summary") or _clean_summary(raw_description))
        topics = _episode_topics(raw_title, raw_description, episode.get("summary", ""))
        topic_attr = html.escape(" ".join(topics), quote=True)
        search_attr = html.escape(" ".join((raw_title, raw_description, episode.get("summary", ""))), quote=True)
        cards.append(
            f'<article class="episode-card" data-topics="{topic_attr}" data-search="{search_attr}"><span class="card-kicker">EPISODE {number}</span>'
            f'<h2>{title}</h2><p class="episode-description">{summary}</p>'
            f'<a class="transcript-link" href="episodes/episode-{number}">Open episode <span aria-hidden="true">↗</span></a></article>'
        )
    return "\n          ".join(cards)


def _episode_topics(*values: str) -> list[str]:
    """Assign searchable archive topics from Buzzsprout title and description text."""
    text = " ".join(str(value or "") for value in values).casefold()
    # Buzzsprout descriptions often append the same community call-to-action to every show.
    text = re.split(r"\bwant your roster reviewed\b", text, maxsplit=1)[0]
    rules = (
        ("getting-started", ("early game", "new player", "beginner", "starting", "getting started", "first galactic legend", "first gl")),
        ("roster-farming", ("roster", "farm", "crystal", "gear", "relic", "zeta", "mod", "ship", "fleet", "resources", "farming")),
        ("teams-characters", ("team", "character", "kit", "rework", "galactic legend", "embo", "keibu", "mara jade", "baylan skoll", "hero")),
        ("game-modes", ("grand arena", "gac", "conquest", "raid", "territory battle", "territory war", "fleet arena", "assault battle", "game mode")),
        ("updates", ("update", "announcement", "era", "state of the game", "new character", "in-game event")),
        ("community", ("guest", "interview", "guild", "community", "question of the week", "this or that", "roster review")),
    )
    return [slug for slug, keywords in rules if any(keyword in text for keyword in keywords)]


def update_index(episodes: list[dict[str, Any]], path: Path = PODCAST_INDEX) -> None:
    current = path.read_text(encoding="utf-8")
    if current.count(MANAGED_START) != 1 or current.count(MANAGED_END) != 1:
        raise FeedError("The podcast archive is missing its RSS-managed episode markers.")
    start = current.index(MANAGED_START) + len(MANAGED_START)
    end = current.index(MANAGED_END)
    if end < start:
        raise FeedError("The podcast archive markers are out of order.")
    generated = render_archive_cards(episodes)
    replacement = "\n          " + generated + "\n          " if generated else "\n          "
    updated = current[:start] + replacement + current[end:]
    _write_atomic(path, updated)


def validate_index(path: Path = PODCAST_INDEX) -> None:
    current = path.read_text(encoding="utf-8")
    if current.count(MANAGED_START) != 1 or current.count(MANAGED_END) != 1:
        raise FeedError("The podcast archive is missing its RSS-managed episode markers.")
    if current.index(MANAGED_END) < current.index(MANAGED_START):
        raise FeedError("The podcast archive markers are out of order.")


def latest_episode(episodes: list[dict[str, Any]]) -> dict[str, Any] | None:
    """The newest episode: the highest episode number, whatever order the archive is in."""
    candidates = [episode for episode in episodes if str(episode.get("episode_number") or "").strip().isdigit()]
    if not candidates:
        return None
    return max(candidates, key=lambda episode: (int(episode["episode_number"]), str(episode.get("published_at") or "")))


def recent_episodes(episodes: list[dict[str, Any]], count: int = 3) -> list[dict[str, Any]]:
    """The episodes just before the newest one, newest first (same order as latest_episode)."""
    candidates = [episode for episode in episodes if str(episode.get("episode_number") or "").strip().isdigit()]
    ordered = sorted(candidates, key=lambda episode: (int(episode["episode_number"]), str(episode.get("published_at") or "")), reverse=True)
    seen: set[int] = set()
    unique = []
    for episode in ordered:
        number = int(episode["episode_number"])
        if number not in seen:
            seen.add(number)
            unique.append(episode)
    return unique[1:1 + count]


def render_home_recent(episodes: list[dict[str, Any]]) -> str:
    """The "Recent episodes" tile beside the latest card: number and title only, one link each.
    Empty when there is no earlier episode. Each link's name is "Episode 24: Full title" (aria-label), so screen
    readers get the number and the whole title even where phones hide the number and long titles are cut short."""
    items = []
    for episode in recent_episodes(episodes):
        number = int(episode["episode_number"])
        real_title = str(episode.get("title") or "").strip()
        title = real_title or f"Episode {number}"
        name = f"Episode {number}: {real_title}" if real_title else f"Episode {number}"
        items.append(
            f'<li><a href="podcast/episodes/episode-{number}" aria-label="{html.escape(name)}">'
            f'<span class="recent-number" aria-hidden="true">{number}</span> <span class="recent-title">{html.escape(title)}</span></a></li>'
        )
    if not items:
        return ""
    return ('<div class="recent-episodes"><h3 class="card-kicker">RECENT EPISODES</h3>'
            f'<ol class="recent-list">{"".join(items)}</ol></div>')


def render_home_latest(episodes: list[dict[str, Any]]) -> str:
    """The home page "Latest episode" card for the newest episode (footer-free, never "None"), followed by the
    "Recent episodes" tile. The "/ N" after LATEST EPISODE is its own span so phones can hide it visually."""
    episode = latest_episode(episodes)
    if episode is None:
        return ('<article class="latest-card"><span class="card-kicker">LATEST EPISODE</span><h3>Holotable Chaos</h3>'
                f'<p>{html.escape(HOME_FALLBACK_SUMMARY)}</p><a class="card-link" href="podcast/">Browse all episodes <span>↗</span></a></article>')
    number = int(episode["episode_number"])
    title = str(episode.get("title") or "").strip() or f"Episode {number}"
    description = _episode_display_description(episode.get("description") or "")
    if description:
        summary = _clean_summary(description)
    else:
        summary = strip_show_footer(str(episode.get("summary") or "")) or HOME_FALLBACK_SUMMARY
    card = (
        f'<article class="latest-card"><span class="card-kicker">LATEST EPISODE<span class="episode-number-tag"> / {number}</span></span>'
        f'<h3>{html.escape(title)}</h3><p>{html.escape(summary)}</p>'
        f'<a class="card-link" href="podcast/episodes/episode-{number}">Open episode {number} <span>↗</span></a></article>'
    )
    recent = render_home_recent(episodes)
    return f"{card}\n          {recent}" if recent else card


def validate_home(path: Path = HOME_INDEX) -> None:
    current = path.read_text(encoding="utf-8")
    if current.count(HOME_LATEST_START) != 1 or current.count(HOME_LATEST_END) != 1:
        raise FeedError("The home page is missing its latest-episode markers.")
    if current.index(HOME_LATEST_END) < current.index(HOME_LATEST_START):
        raise FeedError("The home page latest-episode markers are out of order.")


def update_home(episodes: list[dict[str, Any]], path: Path = HOME_INDEX) -> bool:
    """Regenerate the home page latest-episode card between its markers; write only on change."""
    validate_home(path)
    current = path.read_text(encoding="utf-8")
    start = current.index(HOME_LATEST_START) + len(HOME_LATEST_START)
    end = current.index(HOME_LATEST_END)
    updated = current[:start] + "\n          " + render_home_latest(episodes) + "\n          " + current[end:]
    if updated == current:
        return False
    _write_atomic(path, updated)
    return True


def _episode_page(episode: dict[str, Any]) -> str:
    number = int(episode["episode_number"])
    title = episode.get("title") or f"Episode {number}"
    description = _episode_display_description(episode.get("description")) or "Listen to the latest Holotable Chaos episode."
    safe_title = html.escape(title)
    safe_description = html.escape(description, quote=True)
    audio_url = html.escape(episode.get("audio_url", ""), quote=True)
    audio_type = html.escape(episode.get("audio_type", ""), quote=True)
    description_block = (
        f'<section class="episode-notes" aria-labelledby="episode-notes-title">'
        f'<h2 id="episode-notes-title">Episode description</h2><p>{html.escape(description)}</p></section>'
        if description else ""
    )
    audio_block = (
        f'<audio class="episode-audio" controls preload="metadata" aria-label="Play episode {number}">'
        f'<source src="{audio_url}"{f" type=\"{audio_type}\"" if audio_type else ""} />'
        "Your browser does not support audio playback.</audio>"
        if audio_url
        else '<p class="episode-description">The audio link is not available in the feed metadata.</p>'
    )
    published = episode.get("published_at")
    date_block = f'<p class="episode-date">Published <time datetime="{html.escape(published, quote=True)}">{html.escape(published[:10])}</time></p>' if published else ""
    external_link = episode.get("link", "")
    episode_link_block = (
        f'<p><a class="card-link" href="{html.escape(external_link, quote=True)}" target="_blank" rel="noopener noreferrer">View episode on Buzzsprout <span aria-hidden="true">↗</span></a></p>'
        if external_link.startswith(("https://", "http://"))
        else ""
    )
    navigation_block = _episode_navigation(episode, [episode])
    return f'''<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <meta name="theme-color" content="#07111f" />
    <meta name="description" content="{safe_description}" />
    <title>Episode {number} — {safe_title} — Holotable Chaos</title>
    <link rel="stylesheet" href="../../styles.css" />
    <script src="../../assets/js/clean-url.js"></script>
  </head>
  <body>
    <header class="site-header">
      <a class="brand" href="../../" aria-label="Holotable Chaos home"><span class="brand-mark" aria-hidden="true">HC</span><span class="brand-name">HOLOTABLE <b>CHAOS</b></span></a>
      <nav aria-label="Main navigation"><a href="../">Podcast</a><a href="../../resources/">SWGoH Resources</a><a href="../../community/">Community</a><a href="../../about/">About</a></nav>
      <a class="discord-link" href="https://discord.gg/4HNxXZBkbf" target="_blank" rel="noopener noreferrer">Discord <span aria-hidden="true">↗</span><span class="sr-only"> (opens in a new tab)</span></a><div class="account-slot" data-admin-href="../../admin/"><a class="account-link" href="../../account/">Sign in</a></div>
    </header>
    <main>
      <section class="page-intro"><p class="eyebrow"><span></span> THE SHOW / EPISODE {number}</p><h1>{safe_title}</h1>{date_block}{episode_link_block}<p><a class="card-link" href="../">← Back to all episodes</a></p></section>
      <section class="page-content" aria-label="Episode {number} player"><article class="episode-card"><span class="card-kicker">LISTEN TO THE EPISODE</span>{audio_block}</article>{description_block}{navigation_block}</section>
      <section class="page-content episode-comments" id="comments" aria-labelledby="comments-title" data-episode="{number}"><div class="comments-head"><h2 id="comments-title">Comments</h2><a class="card-link comments-jump" href="#comments-newest">Jump to newest <span aria-hidden="true">↓</span></a></div><div class="comments-body" id="comments-body"><!-- HC_COMMENTS_SNAPSHOT_START --><p class="empty-note">Turn on JavaScript to read the comments and join the conversation.</p><!-- HC_COMMENTS_SNAPSHOT_END --><span id="comments-newest"></span></div></section>
    </main>
    <footer><a class="brand" href="../../"><span class="brand-mark" aria-hidden="true">HC</span><span class="brand-name">HOLOTABLE <b>CHAOS</b></span></a><span>Because Nothing Ever Goes to Plan</span><span class="footer-links"><a href="../../privacy/">Privacy</a> · <a href="../../terms/">Terms</a></span><span>© 2026 Holotable Chaos</span></footer>
    <script src="../playback-progress.js"></script>
    <script src="../../assets/js/supabase-config.js" defer></script><script src="../../assets/js/account-core.js" defer></script><script src="../../assets/js/site-header.js" defer></script><script src="../../assets/js/beta-notice.js" defer></script><script src="../listening.js" defer></script><script src="../../assets/js/edit-mode.js" defer></script><script src="../comments.js" defer></script>
  </body>
</html>
'''


def _episode_navigation(episode: dict[str, Any], episodes: list[dict[str, Any]]) -> str:
    """Render adjacent episode links using newest-first permanent archive order."""
    index = next((i for i, entry in enumerate(episodes) if entry is episode), None)
    if index is None:
        # Callers may pass an equivalent copy rather than the same object.
        index = next((i for i, entry in enumerate(episodes)
                      if int(entry.get("episode_number", -1)) == int(episode.get("episode_number", -2))), None)
    if index is None:
        return ""
    newer = episodes[index - 1] if index > 0 else None
    older = episodes[index + 1] if index + 1 < len(episodes) else None
    links = []
    if newer:
        n = int(newer["episode_number"])
        links.append(f'<a class="transcript-link" href="episode-{n}">← Newer episode</a>')
    if older:
        n = int(older["episode_number"])
        links.append(f'<a class="transcript-link" href="episode-{n}">Older episode →</a>')
    if not links:
        return ""
    return f'{EPISODE_NAV_START}<nav class="episode-navigation" aria-label="Episode navigation">{"".join(links)}</nav>{EPISODE_NAV_END}'


def update_episode_navigation(episodes: list[dict[str, Any]], episodes_dir: Path = EPISODES_DIR) -> int:
    """Update adjacent navigation and remove the standard promo footer, preserving other copy."""
    changed = 0
    by_number = {int(episode["episode_number"]): episode for episode in episodes}
    page_numbers = set(by_number)
    for number in sorted(page_numbers):
        path = episodes_dir / f"episode-{number}.html"
        if not path.is_file():
            continue
        current = path.read_text(encoding="utf-8")
        episode = by_number.get(number)
        current, promo_changed = EPISODE_PROMO_COPY.subn("", current)
        promo_changed = promo_changed > 0
        layout_changed = False
        if episode.get("source") == "buzzsprout":
            current, layout_changed = _move_description_below_player(current, number)
        nav = _episode_navigation(episode, episodes) if episode else ""
        start_count, end_count = current.count(EPISODE_NAV_START), current.count(EPISODE_NAV_END)
        if start_count != end_count or start_count > 1:
            raise FeedError(f"Episode {number} has invalid managed navigation markers.")
        if start_count == 1:
            start = current.index(EPISODE_NAV_START)
            end = current.index(EPISODE_NAV_END) + len(EPISODE_NAV_END)
            replacement = nav
            updated = current[:start] + replacement + current[end:]
        else:
            existing = re.search(r'<nav class="episode-navigation"\s+aria-label="Episode navigation">.*?</nav>', current, re.DOTALL)
            if existing:
                existing_links = [
                    (href, " ".join(re.sub(r"<[^>]+>", " ", label).split()))
                    for href, label in re.findall(r'<a\b[^>]*href="([^"]+)"[^>]*>(.*?)</a>', existing.group(0), re.DOTALL)
                ]
                desired_nav = re.search(r'<nav\b.*?</nav>', nav, re.DOTALL)
                desired_links = [
                    (href, " ".join(re.sub(r"<[^>]+>", " ", label).split()))
                    for href, label in re.findall(r'<a\b[^>]*href="([^"]+)"[^>]*>(.*?)</a>', desired_nav.group(0), re.DOTALL)
                ] if desired_nav else []
                updated = current if existing_links == desired_links else current[:existing.start()] + nav + current[existing.end():]
            elif nav:
                # Find the matching page-content close, allowing nested sections.
                content_start = current.find('<section class="page-content"')
                content_end = -1
                if content_start >= 0:
                    depth = 0
                    for section_tag in re.finditer(r"</?section\b[^>]*>", current[content_start:], re.IGNORECASE):
                        if section_tag.group(0).lower().startswith("</"):
                            depth -= 1
                            if depth == 0:
                                content_end = content_start + section_tag.start()
                                break
                        else:
                            depth += 1
                if content_start < 0 or content_end < 0:
                    raise FeedError(f"Episode {number} page has no insertion point for navigation.")
                updated = current[:content_end] + nav + current[content_end:]
            else:
                updated = current
        if updated != current or layout_changed or promo_changed:
            _write_atomic(path, updated)
            changed += 1
    return changed


def _move_description_below_player(document: str, number: int) -> tuple[str, bool]:
    """Move the generated intro summary into notes after the player, preserving its text."""
    if 'class="episode-notes"' in document:
        return document, False
    intro = re.search(
        r'(<section class="page-intro"[^>]*>.*?<h1>.*?</h1>)(\s*<p>(?:(?!</section>).)*?</p>)(.*?</section>)',
        document,
        re.DOTALL,
    )
    content_start = document.find('<section class="page-content"')
    article_end_match = re.search(r'</article>', document[content_start:]) if content_start >= 0 else None
    if not intro or content_start < 0 or not article_end_match:
        return document, False
    description = intro.group(2).strip()
    # Intro summaries are plain escaped text; avoid moving dates, links, or navigation.
    if not re.fullmatch(r'<p>(?:(?!<a\b).)*</p>', description, re.DOTALL):
        return document, False
    notes = (
        f'<section class="episode-notes" aria-labelledby="episode-notes-title">'
        f'<h2 id="episode-notes-title">Episode description</h2>{description}</section>'
    )
    without_description = document[:intro.start()] + intro.group(1) + intro.group(3) + document[intro.end():]
    content_start = without_description.find('<section class="page-content"')
    article_end = without_description.find('</article>', content_start) + len('</article>')
    if content_start < 0 or article_end < len('</article>'):
        raise FeedError(f"Episode {number} page could not be updated to place its player before the description.")
    return without_description[:article_end] + notes + without_description[article_end:], True


def add_pages(additions: list[dict[str, Any]], episodes_dir: Path = EPISODES_DIR) -> int:
    created = 0
    for episode in additions:
        number = int(episode["episode_number"])
        path = episodes_dir / f"episode-{number}.html"
        if path.exists():
            # Never replace or regenerate a page that may have been hand edited.
            continue
        _write_atomic(path, _episode_page(episode))
        created += 1
    return created


def sync(url: str = FEED_URL, feed_file: Path | None = None, archive_path: Path = ARCHIVE_PATH,
         index_path: Path = PODCAST_INDEX, episodes_dir: Path = EPISODES_DIR, dry_run: bool = False,
         home_path: Path | None = None) -> dict[str, int]:
    feed_items = parse_feed(read_feed(url, feed_file))  # Validate the complete feed before loading/writing outputs.
    archive = read_archive(archive_path)
    merged, additions, updated = merge_items(archive, feed_items)
    validate_index(index_path)
    if home_path is not None:
        validate_home(home_path)
    existing_numbers = {
        int(item["episode_number"]) for item in merged["episodes"] if item.get("source") == "manual"
    }
    conflicts = [item["episode_number"] for item in additions if item["episode_number"] in existing_numbers]
    if conflicts:
        raise FeedError(f"New RSS episode number conflicts with a manually maintained episode: {conflicts}")
    page_conflicts = [
        int(item["episode_number"])
        for item in additions
        if (episodes_dir / f"episode-{int(item['episode_number'])}.html").exists()
    ]
    if page_conflicts:
        raise FeedError(f"An episode page already exists outside the permanent archive: {page_conflicts}")
    if not dry_run:
        # Create pages only when absent; refresh navigation only, preserving all other hand-edited content.
        for episode in merged["episodes"]:
            number = int(episode["episode_number"])
            path = episodes_dir / f"episode-{number}.html"
            if not path.exists() and episode.get("source") == "buzzsprout":
                add_pages([episode], episodes_dir)
        update_episode_navigation(merged["episodes"], episodes_dir)
        update_index(merged["episodes"], index_path)
        if home_path is not None:
            update_home(merged["episodes"], home_path)
        save_archive(merged, archive_path)
    return {"feed_items": len(feed_items), "added": len(additions), "metadata_filled": updated, "archived": len(merged["episodes"])}


def main() -> int:
    parser = argparse.ArgumentParser(description="Import new Buzzsprout episodes into the permanent Holotable Chaos archive.")
    parser.add_argument("--url", default=FEED_URL, help="RSS feed URL (defaults to the Holotable Chaos Buzzsprout feed).")
    parser.add_argument("--feed-file", type=Path, help="Read RSS from a local fixture instead of the network.")
    parser.add_argument("--dry-run", action="store_true", help="Parse and merge in memory without changing files.")
    args = parser.parse_args()
    try:
        result = sync(args.url, args.feed_file, dry_run=args.dry_run, home_path=HOME_INDEX)
    except FeedError as exc:
        print(f"RSS sync stopped safely: {exc}", file=sys.stderr)
        return 1
    action = "would add" if args.dry_run else "added"
    print(f"Feed items: {result['feed_items']}; {action}: {result['added']}; metadata fields filled: {result['metadata_filled']}; permanent archive entries: {result['archived']}.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
