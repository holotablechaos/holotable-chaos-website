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
from datetime import datetime, timezone
from difflib import SequenceMatcher
from html.parser import HTMLParser
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
ARCHIVE_PATH = ROOT / "content" / "episodes.json"
PODCAST_INDEX = ROOT / "podcast" / "index.html"
EPISODES_DIR = ROOT / "podcast" / "episodes"
HOME_INDEX = ROOT / "index.html"
FEED_URL = "https://rss.buzzsprout.com/2606659.rss"
DISPLAY_TIMEZONE = "America/New_York"  # episode dates are shown in Eastern time (EST or EDT, from the tz database)
SIMILAR_TITLE = 0.85  # how alike two titles must be (after normalising) to be the same episode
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


def feed_episode_number(item: ET.Element) -> int | None:
    """The number the feed itself gives (<itunes:episode>), or None. A number in the title text is not one."""
    number = child_text(item, "itunes:episode")
    return int(number) if number.isdigit() and int(number) > 0 else None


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
                "feed_number": feed_episode_number(item),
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
    description = strip_show_footer(description)  # a short description must not carry the footer into its summary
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
# Lines Buzzsprout inserts on its own (fan mail, "Support the show"). They open the footer only when they
# start a sentence, so a mention such as "to support the show" inside real show notes never cuts anything.
BUZZSPROUT_LINES = re.compile(
    r"\b(?:support the show|send us a (?:text message|text|message))\b!?",
    re.IGNORECASE,
)


def _first_footer_start(text: str) -> int | None:
    """Where the footer begins: the earliest footer phrase or sentence-initial Buzzsprout line, if any."""
    starts = []
    match = FOOTER_MARKERS.search(text)
    if match:
        starts.append(match.start())
    for inserted in BUZZSPROUT_LINES.finditer(text):
        before = text[: inserted.start()].rstrip()
        if not before or before[-1] in ".!?\u2026\"')]":
            starts.append(inserted.start())
            break
    return min(starts) if starts else None


def strip_show_footer(description: str) -> str:
    """Remove the call-to-action footer at the end of show notes, whatever its wording.

    The cut starts at the beginning of the sentence holding the first footer phrase, and only
    when what follows is short enough to be a footer, so a mention of Discord or the show's
    email address in the middle of real show notes never removes the rest of them.
    """
    text = str(description or "")
    start = _first_footer_start(text)
    if start is None:
        return text.strip()
    boundary = max((m.end() for m in re.finditer(r"[.!?\u2026](?:[\"')\]]*)\s", text[:start])), default=0)
    if len(text) - boundary > MAX_FOOTER_LENGTH:
        return text.strip()
    return text[:boundary].strip()


def _episode_display_description(description: str) -> str:
    """Remove the show-submission footer from episode page copy."""
    return strip_show_footer(EPISODE_PROMO_COPY.sub("", str(description or "")))


def _is_unwanted_episode(episode: dict[str, Any]) -> bool:
    """Match the unwanted RSS item by its title prefix, not mentions in copy."""
    return bool(UNWANTED_TITLE_PREFIX.match(str(episode.get("title") or "")))


def title_key(value: str) -> str:
    """A title with its "Episode N:" prefix, case, "&"/"and" and punctuation removed, for comparing titles."""
    value = re.sub(r"^(?:episode|ep\.?)\s*\d+\s*[:—–-]?\s*", "", str(value or ""), flags=re.IGNORECASE)
    value = value.replace("&", " and ")
    return re.sub(r"[^a-z0-9]+", "", value.lower())


def title_variant_key(value: str) -> str:
    """A title with only case, "&"/"and", punctuation and spaces taken out. Two titles with the same key differ
    only in those, so the feed's spelling may replace the stored one. (Unlike title_key, an "Episode N:" prefix
    or any other wording counts as a real difference.)"""
    return re.sub(r"[^a-z0-9]+", "", str(value or "").lower().replace("&", " and "))


def _similar_titles(first: str, second: str) -> bool:
    a, b = title_key(first), title_key(second)
    return bool(a and b) and (a == b or SequenceMatcher(None, a, b).ratio() >= SIMILAR_TITLE)


def _match_item(episodes: list[dict[str, Any]], item: dict[str, Any]) -> dict[str, Any] | None:
    """The archived episode a feed item is, or None when it is a new episode.

    1. Its guid (or an alternate guid) is already an episode's.
    2. Same title and the same number (or the feed gave no number): however the guid changed.
    3. The feed gives a number the archive already has, and the titles are alike (a reupload that writes
       "&" for "and", changes a separator or fixes a typo): the same episode. Titles that are not alike are
       NOT matched: the old episode keeps its number and title, and the item is treated as a new one.
    A title alone, with a different number, is never a match.
    """
    guid = item["guid"]
    number = item.get("episode_number")
    for episode in episodes:
        if guid == episode.get("guid") or guid in episode.get("alternate_guids", []):
            return episode
    key = title_key(item["title"])
    for episode in episodes:
        same_title = bool(key) and key == title_key(episode.get("title", ""))
        if same_title and (not number or episode.get("episode_number") == number):
            return episode
    if number:
        same_number = next((e for e in episodes if e.get("episode_number") == number), None)
        if same_number is not None and _similar_titles(item["title"], same_number.get("title", "")):
            return same_number
    return None


def _find_match(episodes: list[dict[str, Any]], item: dict[str, Any]) -> dict[str, Any] | None:
    return _match_item(episodes, item)


def newest_published(episodes: list[dict[str, Any]]) -> str | None:
    dates = [str(e["published_at"]) for e in episodes if e.get("published_at")]
    return max(dates) if dates else None


def _refresh_from_feed(match: dict[str, Any], item: dict[str, Any], warnings: list[str] | None = None,
                       held: list[dict[str, Any]] | None = None) -> int:
    """Bring an archived episode up to date with the feed item it matched; returns how many fields changed.

    Empty fields are filled, never the other way round: a value the feed leaves out never empties one we
    have, and a known publish time or link is never replaced (badges depend on the publish time).
    A REUPLOAD is a feed item that matched this episode by number or title but carries a guid the episode
    has never had. Its guid is stored as an alternate guid, and its enclosure (audio URL and type), length
    and artwork supersede the old ones, because the old file is gone or replaced on Buzzsprout. An item whose
    guid is already known (the episode's own or an alternate) is not a reupload and changes none of these.
    The description and its summary follow the feed for every matched episode,
    so new show notes reach the site (and the page is rebuilt); an empty feed value changes nothing.
    The title follows the feed only when the two differ just in case, "&"/"and", punctuation or spaces.
    Any other title change is held: the stored title stays and the difference goes to `warnings`.
    The episode's number and URL never change here.
    """
    changed = 0
    guid = item["guid"]
    reupload = guid != match.get("guid") and guid not in match.setdefault("alternate_guids", [])
    if reupload:
        match["alternate_guids"].append(guid)
        changed += 1
        for field in ("audio_url", "audio_type", "duration", "artwork_url"):
            if item.get(field) and item[field] != match.get(field):   # a value the feed leaves out never empties one
                match[field] = item[field]
                changed += 1
    for field in ("published_at", "audio_url", "audio_type", "duration", "link", "artwork_url"):
        if not match.get(field) and item.get(field):
            match[field] = item[field]
            changed += 1
    description = item.get("description") or ""
    if description and description != match.get("description"):
        match["description"] = description
        match["summary"] = _clean_summary(description)
        changed += 1
    title = item.get("title") or ""
    if title and title != match.get("title"):
        if title_variant_key(title) == title_variant_key(match.get("title", "")):
            match["title"] = title
            changed += 1
        elif warnings is not None:
            # Kept and reported in the run summary; not a held item, so it never fails the run.
            warnings.append(
                f"Title held for Episode {match.get('episode_number')}: the site keeps \"{match.get('title')}\"; the feed "
                f"now says \"{title}\" ({guid}). Titles only follow the feed when they differ in case, \"&\"/\"and\", "
                "punctuation or spaces. To use the new title, change it in content/episodes.json.")
    return changed


def _hold(held: list[dict[str, Any]] | None, warnings: list[str] | None, item: dict[str, Any], code: str, reason: str,
          message: str) -> None:
    """Record a feed item (or a change from it) that was NOT applied. Held items fail the workflow run at its end,
    after the rest of the feed has been applied and published, so they are seen."""
    record = {"title": item.get("title") or "", "guid": item.get("guid") or "", "number": item.get("feed_number"),
              "published_at": item.get("published_at"), "code": code, "reason": reason}
    if held is not None:
        held.append(record)
    if warnings is not None:
        warnings.append(message)


def describe_held(record: dict[str, Any]) -> str:
    """One line for the run summary: title, guid, feed number, date (UTC and Eastern day) and reason."""
    number = record.get("number")
    published = record.get("published_at")
    when = f"{published} (Eastern: {episode_display_date(published)})" if published else "no date"
    return (f"\"{record.get('title')}\" | guid {record.get('guid')} | feed number {number if number else 'none'} | "
            f"published {when} | {record.get('reason')}")


def merge_items(archive: dict[str, Any], feed_items: list[dict[str, Any]],
                warnings: list[str] | None = None,
                held: list[dict[str, Any]] | None = None) -> tuple[dict[str, Any], list[dict[str, Any]], int]:
    """Merge feed items into the permanent archive. Episodes are never removed because the feed lacks them.

    Anything notable that is NOT applied is appended to `warnings` (the run summary shows it), and each held
    item to `held` (the workflow ends with a failing step that lists them). Everything else still applies.
    """
    warnings = warnings if warnings is not None else []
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
    additions: list[dict[str, Any]] = []
    updated = 0
    max_number = max((int(entry.get("episode_number", 0)) for entry in episodes), default=0)
    newest_known = newest_published(episodes)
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
        match = _match_item(episodes, item)
        if match:
            updated += _refresh_from_feed(match, item, warnings, held)
            continue

        # Not an episode we know. A genuinely new episode is newer than everything archived. One that is
        # not newer (older, or published at the very same time) is almost always an old episode reuploaded under
        # a changed title, and archiving it would make a duplicate that could take the "latest episode" slot.
        published = item.get("published_at")
        if published and newest_known and published <= newest_known:
            _hold(held, warnings, item, "not-newer",
                  f"not newer than the newest archived episode ({newest_known}) and matches no archived episode",
                  f"Held back, not archived: the feed item \"{item['title']}\" ({guid}) matches no archived episode "
                  f"and was published {published}, which is not after the newest archived episode ({newest_known}). If it is an "
                  "old episode reuploaded with a changed title, add its guid to that episode's alternate_guids in "
                  "content/episodes.json; if it really is a new episode, say so and it can be imported by hand.")
            continue
        # A new episode the feed numbers (<itunes:episode>) must be the next number. Any other number (one
        # already taken by a different title, or a gap) is held, never filed under a number of our choosing.
        # A number only mentioned in the title ("What We Learned from Episode 15") is not the feed's number.
        claimed = item.get("feed_number")
        if claimed and claimed != max_number + 1:
            other = next((e for e in episodes if e.get("episode_number") == claimed), None)
            why = (f"feed number {claimed} is already Episode {claimed} \"{other.get('title')}\" and the titles are not alike"
                   if other else f"feed number {claimed} is not the next episode number ({max_number + 1})")
            _hold(held, warnings, item, "number-taken" if other else "number-not-next", why,
                  f"Held back, not archived: the feed item \"{item['title']}\" ({guid}): {why}. Fix the number on "
                  "Buzzsprout, or add the episode to content/episodes.json by hand.")
            continue

        # The next number: the feed's own number (already checked to be max+1), or max+1 when it gives none.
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


def episode_display_date(published_at: str | None) -> str:
    """The publish date as shown on an episode page: the calendar day in Eastern time ("May 16, 2026").

    Uses the tz database ("America/New_York"), never a fixed offset: Eastern is UTC-4 in summer and UTC-5
    in winter. A release at 03:00 UTC on May 17 is 23:00 on May 16 in New York, so it shows May 16. An
    unreadable or missing time gives "" (no date is shown); a missing tz database is an error, not a guess.
    """
    if not published_at:
        return ""
    try:
        moment = datetime.fromisoformat(str(published_at).replace("Z", "+00:00"))
    except ValueError:
        return ""
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    try:
        from zoneinfo import ZoneInfo
        local = moment.astimezone(ZoneInfo(DISPLAY_TIMEZONE))
    except Exception as exc:  # no tz database: do not show a date that could be a day off
        raise FeedError(f"The time zone database is unavailable, so episode dates cannot be shown in {DISPLAY_TIMEZONE}: {exc}") from exc
    return f"{local:%b} {local.day}, {local.year}"


def render_date_block(published_at: str | None) -> str:
    """The "Published <date>" line: Eastern day as text, the full UTC timestamp kept in datetime=."""
    text = episode_display_date(published_at)
    if not text:
        return ""
    return f'<p class="episode-date">Published <time datetime="{html.escape(str(published_at), quote=True)}">{html.escape(text)}</time></p>'


SUPPORT_LINE_HTML = (
    '<p class="support-line">Enjoy the show? <a class="card-link support-link" href="https://www.buzzsprout.com/2606659/support" '
    'target="_blank" rel="noopener noreferrer">Support the show</a></p>'
)


def _episode_page(episode: dict[str, Any], episodes: list[dict[str, Any]] | None = None) -> str:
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
    support_block = SUPPORT_LINE_HTML
    date_block = render_date_block(episode.get("published_at"))
    external_link = episode.get("link", "")
    episode_link_block = (
        f'<p><a class="card-link" href="{html.escape(external_link, quote=True)}" target="_blank" rel="noopener noreferrer">View episode on Buzzsprout <span aria-hidden="true">↗</span></a></p>'
        if external_link.startswith(("https://", "http://"))
        else ""
    )
    navigation_block = _episode_navigation(episode, episodes if episodes is not None else [episode])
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
      <section class="page-content" aria-label="Episode {number} player"><article class="episode-card"><span class="card-kicker">LISTEN TO THE EPISODE</span>{audio_block}{support_block}</article>{description_block}{navigation_block}</section>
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


def update_episode_dates(episodes: list[dict[str, Any]], episodes_dir: Path = EPISODES_DIR) -> int:
    """Make every page's "Published" line match the archive: the Eastern day, the UTC time in datetime=.

    Replaces an existing line (pages built before dates were Eastern showed the UTC day) or adds one under
    the title (the hand-written pages had none). Episodes with no publish time are left as they are.
    """
    changed = 0
    for episode in episodes:
        block = render_date_block(episode.get("published_at"))
        path = episodes_dir / f"episode-{int(episode['episode_number'])}.html"
        if not block or not path.is_file():
            continue
        current = path.read_text(encoding="utf-8")
        pattern = re.compile(r'<p class="episode-date">.*?</p>', re.DOTALL)
        if pattern.search(current):
            updated = pattern.sub(lambda _m: block, current, count=1)
        else:
            marker = re.search(r'(<section class="page-intro"[^>]*>.*?</h1>)', current, re.DOTALL)
            if not marker:
                continue
            updated = current[:marker.end()] + block + current[marker.end():]
        if updated != current:
            _write_atomic(path, updated)
            changed += 1
    return changed


def refresh_episode_pages(episodes: list[dict[str, Any]], episodes_dir: Path = EPISODES_DIR) -> int:
    """Bring existing pages up to date with the archive after a feed refresh.

    Pages of imported (buzzsprout) episodes are generator output, so they are rebuilt whole when the archive
    changed (comments, navigation and dates keep their markers). Hand-written pages are never rebuilt: only
    the title, the meta description and an existing "Episode description" section follow the archive.
    """
    changed = 0
    for episode in episodes:
        number = int(episode["episode_number"])
        path = episodes_dir / f"episode-{number}.html"
        if not path.is_file():
            continue
        current = path.read_text(encoding="utf-8")
        if episode.get("source") == "buzzsprout":
            updated = _episode_page(episode, episodes)
        else:
            updated = current
            title = html.escape(episode.get("title") or f"Episode {number}")
            description = _episode_display_description(episode.get("description"))
            updated = re.sub(r"(<section class=\"page-intro\"[^>]*>.*?<h1>).*?(</h1>)", lambda m: m.group(1) + title + m.group(2), updated, count=1, flags=re.DOTALL)
            updated = re.sub(r"<title>.*?</title>", lambda m: f"<title>Episode {number} — {title} — Holotable Chaos</title>", updated, count=1, flags=re.DOTALL)
            if description:
                updated = re.sub(r'(<meta name="description" content=").*?(" />)', lambda m: m.group(1) + html.escape(description, quote=True) + m.group(2), updated, count=1, flags=re.DOTALL)
                updated = re.sub(r'(<section class="episode-notes"[^>]*><h2[^>]*>.*?</h2>).*?(</section>)',
                                 lambda m: f"{m.group(1)}<p>{html.escape(description)}</p>{m.group(2)}", updated, count=1, flags=re.DOTALL)
        if updated != current:
            _write_atomic(path, updated)
            changed += 1
    return changed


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


def remembered_held(archive: dict[str, Any]) -> set[tuple[str, str]]:
    """The (guid, reason) of each item held on an earlier run, from the archive's "held_items"."""
    entries = archive.get("held_items")
    if not isinstance(entries, list):
        return set()
    return {(str(e.get("guid")), str(e.get("reason"))) for e in entries if isinstance(e, dict) and e.get("guid")}


def check_feed_is_safe(archive: dict[str, Any], feed_items: list[dict[str, Any]]) -> dict[str, Any]:
    """Refuse a partial or reordered feed before anything is merged; returns the state to remember.

    The feed must not list fewer episodes than the last feed this sync applied (a feed that lost episodes,
    for example mid-reupload or a bad response), and its newest episode must not be older than the newest
    archived one. A feed that only grows, in any order, passes. Pass accept_smaller_feed to override.
    """
    usable = [item for item in feed_items if not _is_unwanted_episode(item)]
    count = len({item["guid"] for item in usable})
    dates = [item["published_at"] for item in usable if item.get("published_at")]
    newest_feed = max(dates) if dates else None
    state = archive.get("feed_state") if isinstance(archive.get("feed_state"), dict) else {}
    known = state.get("items")
    if isinstance(known, int) and count < known:
        raise FeedError(
            f"The feed lists {count} episodes but the last feed applied listed {known}. Refusing to apply a feed that "
            "lost episodes (a partial or failed response, or episodes deleted on Buzzsprout); nothing was changed. "
            "Run the sync by hand with --accept-smaller-feed once the smaller feed is intended."
        )
    newest_archived = newest_published(archive["episodes"])
    if newest_feed and newest_archived and newest_feed < newest_archived:
        raise FeedError(
            f"The newest episode in the feed was published {newest_feed}, which is older than the newest archived "
            f"episode ({newest_archived}). Refusing to apply it (the newest episode may be missing from the feed); "
            "nothing was changed. Run the sync by hand with --accept-smaller-feed once that is intended."
        )
    return {"items": count, "newest_published_at": newest_feed}


def sync(url: str = FEED_URL, feed_file: Path | None = None, archive_path: Path = ARCHIVE_PATH,
         index_path: Path = PODCAST_INDEX, episodes_dir: Path = EPISODES_DIR, dry_run: bool = False,
         home_path: Path | None = None, accept_smaller_feed: bool = False) -> dict[str, Any]:
    feed_items = parse_feed(read_feed(url, feed_file))  # Validate the complete feed before loading/writing outputs.
    archive = read_archive(archive_path)
    try:
        feed_state = check_feed_is_safe(archive, feed_items)
    except FeedError:
        if not accept_smaller_feed:
            raise
        usable = [item for item in feed_items if not _is_unwanted_episode(item)]
        dates = [item["published_at"] for item in usable if item.get("published_at")]
        feed_state = {"items": len({item["guid"] for item in usable}), "newest_published_at": max(dates) if dates else None}
    warnings: list[str] = []
    held: list[dict[str, Any]] = []
    remembered = remembered_held(archive)
    merged, additions, updated = merge_items(archive, feed_items, warnings, held)
    # Each held item is remembered (guid and reason) so it fails the run only once: the run it is first held.
    # Later runs list it as "still held" and stay green. One that is fixed or leaves the feed is forgotten.
    new_held = [record for record in held if (record["guid"], record["code"]) not in remembered]
    still_held = [record for record in held if (record["guid"], record["code"]) in remembered]
    if held:
        merged["held_items"] = [{"guid": record["guid"], "reason": record["code"]} for record in held]
    else:
        merged.pop("held_items", None)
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
    # The remembered feed size counts applied items only, so a held item that later leaves the feed (for
    # example a stray reupload deleted on Buzzsprout) does not look like a feed that lost an episode.
    held_guids = {record["guid"] for record in held}
    feed_state = {**feed_state, "items": max(0, feed_state["items"] - len(held_guids))}
    merged["feed_state"] = feed_state
    if not dry_run:
        # Pages are created only when absent. Imported pages are rebuilt when their episode changed; hand-written
        # pages only follow the archive's title, description and date and the navigation. Nothing is ever deleted.
        for episode in merged["episodes"]:
            number = int(episode["episode_number"])
            path = episodes_dir / f"episode-{number}.html"
            if not path.exists() and episode.get("source") == "buzzsprout":
                add_pages([episode], episodes_dir)
        update_episode_navigation(merged["episodes"], episodes_dir)
        refresh_episode_pages(merged["episodes"], episodes_dir)
        update_episode_dates(merged["episodes"], episodes_dir)
        update_index(merged["episodes"], index_path)
        if home_path is not None:
            update_home(merged["episodes"], home_path)
        save_archive(merged, archive_path)
    return {"feed_items": len(feed_items), "added": len(additions), "metadata_filled": updated,
            "archived": len(merged["episodes"]), "warnings": warnings, "held": held,
            "new_held": new_held, "still_held": still_held}


def write_run_summary(*lines: str) -> None:
    """Add lines to the GitHub Actions run summary when running there."""
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not path:
        return
    try:
        with open(path, "a", encoding="utf-8") as summary:
            summary.write("\n".join(lines) + "\n")
    except OSError:
        pass


def report_held(held: list[dict[str, Any]], report_path: Path | None) -> None:
    """Tell the workflow about NEWLY held items: `held=<count>` in GITHUB_OUTPUT, and one line per item in the
    report file, which the workflow's last step prints before it fails. The file is always written (empty when none)."""
    lines = [f"- {describe_held(record)}" for record in held]
    if report_path is not None:
        report_path.write_text("".join(f"{line}\n" for line in lines), encoding="utf-8")
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        try:
            with open(output, "a", encoding="utf-8") as handle:
                handle.write(f"held={len(held)}\n")
        except OSError:
            pass


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Import new Buzzsprout episodes into the permanent Holotable Chaos archive.")
    parser.add_argument("--url", default=FEED_URL, help="RSS feed URL (defaults to the Holotable Chaos Buzzsprout feed).")
    parser.add_argument("--feed-file", type=Path, help="Read RSS from a local fixture instead of the network.")
    parser.add_argument("--dry-run", action="store_true", help="Parse and merge in memory without changing files.")
    parser.add_argument("--accept-smaller-feed", action="store_true",
                        help="Apply a feed with fewer episodes, or an older newest episode, than the last one applied.")
    parser.add_argument("--held-report", type=Path,
                        help="Write one line per held feed item here (the workflow fails its last step when any are held).")
    args = parser.parse_args(argv)
    try:
        result = sync(args.url, args.feed_file, dry_run=args.dry_run, home_path=HOME_INDEX,
                      accept_smaller_feed=args.accept_smaller_feed)
    except FeedError as exc:
        print(f"RSS sync stopped safely: {exc}", file=sys.stderr)
        write_run_summary("### Episode sync stopped safely", f"{exc}", "Nothing was changed or published.")
        return 1
    action = "would add" if args.dry_run else "added"
    print(f"Feed items: {result['feed_items']}; {action}: {result['added']}; metadata fields filled: {result['metadata_filled']}; permanent archive entries: {result['archived']}.")
    for warning in result["warnings"]:
        print(f"WARNING: {warning}", file=sys.stderr)
    if result["warnings"]:
        write_run_summary("### Episode sync: items not applied", *[f"- {warning}" for warning in result["warnings"]])
    # Held items do not stop the run: everything else is applied and published, and the workflow's last step
    # fails afterwards so the failure email names them.
    report_held(result["new_held"], args.held_report)
    if result["new_held"]:
        print(f"HELD: {len(result['new_held'])} feed item(s) newly held back (see the run summary).", file=sys.stderr)
    if result["still_held"]:
        lines = [f"- {describe_held(record)}" for record in result["still_held"]]
        print("Still held (already reported on an earlier run):\n" + "\n".join(lines), file=sys.stderr)
        write_run_summary("### Episode sync: still held", "Already reported on an earlier run; not failing again.", "", *lines)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
