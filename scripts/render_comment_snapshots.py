#!/usr/bin/env python3
"""Build a static copy of each episode's latest comments into the staged site (_site/).

Visitors without JavaScript see this copy; with JavaScript, podcast/comments.js replaces it with the
live comments. It runs in the Pages deploy after scripts/stage_pages.py, makes ONE signed-out read
(public.episode_comments_snapshot) with the site's public key, and only edits files in _site, never
the repository. If the read fails, the pages keep their default "turn on JavaScript" note and the
deploy carries on.
"""

from __future__ import annotations

import argparse
import html
import json
import re
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONFIG_PATH = ROOT / "assets" / "js" / "supabase-config.js"
START = "<!-- HC_COMMENTS_SNAPSHOT_START -->"
END = "<!-- HC_COMMENTS_SNAPSHOT_END -->"
DISPLAY_TIMEZONE = "America/New_York"  # same as the episode pages and the Question of the Week
USER_AGENT = "HolotableChaosDeploy/1.0 (+https://holotablechaos.com)"


def read_config(path: Path = CONFIG_PATH) -> tuple[str, str]:
    text = path.read_text(encoding="utf-8")
    url = re.search(r'url:\s*"([^"]+)"', text)
    key = re.search(r'publishableKey:\s*"([^"]+)"', text)
    if not url or not key:
        raise ValueError("Supabase URL or public key not found in supabase-config.js")
    return url.group(1).rstrip("/"), key.group(1)


def fetch_snapshot(url: str, key: str, timeout: float = 20.0) -> dict:
    request = urllib.request.Request(
        f"{url}/rest/v1/rpc/episode_comments_snapshot", data=b"{}", method="POST",
        headers={"apikey": key, "Content-Type": "application/json", "Accept": "application/json", "User-Agent": USER_AGENT})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        data = json.loads(response.read().decode("utf-8"))
    if not isinstance(data, dict):
        raise ValueError("unexpected snapshot shape")
    return data


def _when(value: str | None) -> str:
    """A comment's date as shown: the calendar day in Eastern time, like the episode pages ("Nov 23, 2026").

    Uses the tz database ("America/New_York"), never a fixed offset, so EST and EDT are both right. A missing,
    unreadable or offset-free time, or a missing tz database, gives "" (no date rather than one a day off);
    the <time datetime=""> attribute keeps the stored UTC time either way.
    """
    if not value:
        return ""
    try:
        moment = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return ""
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    try:
        from zoneinfo import ZoneInfo
        moment = moment.astimezone(ZoneInfo(DISPLAY_TIMEZONE))
    except Exception:  # no tz database: show no date rather than break the deploy or guess
        return ""
    return f"{moment:%b} {moment.day}, {moment.year}"


def _text(value: object) -> str:
    return value if isinstance(value, str) else ""


def render_comment(item: dict, *, reply: bool) -> str:
    state = _text(item.get("state")) or "visible"
    author = item.get("author") if isinstance(item.get("author"), dict) else None
    body = _text(item.get("body"))
    name = _text(author.get("name")) if author else ""
    if state == "visible" and body and name:
        who = f'<span class="comment-snapshot-name">{html.escape(name)}</span>'
        reply_to = _text(item.get("reply_to"))
        content = (f'<p class="comment-reply-to">Replying to {html.escape(reply_to)}</p>' if reply_to else "") + \
                  f'<p class="comment-text">{html.escape(body)}</p>'
    else:
        label = "[deleted]" if state == "deleted" else "Removed"
        who = f'<span class="comment-placeholder-name">{label}</span>'
        message = "[deleted]" if state == "deleted" else "This comment was removed by a moderator."
        content = f'<p class="comment-text comment-removed">{message}</p>'
    created = _text(item.get("created_at"))
    edited = ' · edited' if item.get("edited") and state == "visible" else ""
    meta = (f'<div class="comment-meta">{who}<span class="comment-when"><time datetime="{html.escape(created, quote=True)}">'
            f'{html.escape(_when(created))}</time>{edited}</span></div>')
    css = "comment comment-reply" if reply else "comment"
    if state != "visible":
        css += f" comment-{state}"
    replies_html = ""
    if not reply:
        replies = [r for r in item.get("replies") or [] if isinstance(r, dict)]
        count = item.get("reply_count") if isinstance(item.get("reply_count"), int) else len(replies)
        if replies:
            replies_html = '<ol class="comment-replies">' + "".join(render_comment(r, reply=True) for r in replies) + "</ol>"
        hidden = max(count - len(replies), 0)
        if hidden:
            replies_html += f'<p class="field-help">{hidden} more repl{"y" if hidden == 1 else "ies"}. Turn on JavaScript to see them.</p>'
    return f'<li class="{css}">{meta}<div class="comment-body">{content}</div>{replies_html}</li>'


def render_episode(data: dict | None, generated_at: str) -> str:
    note = (f'<p class="field-help comments-snapshot-note">A saved copy of the latest comments, updated '
            f'{html.escape(_when(generated_at))}. Turn on JavaScript to see everything, like, reply or join in.</p>')
    comments = [c for c in (data or {}).get("comments") or [] if isinstance(c, dict)]
    if not comments:
        return note + '<p class="empty-note comments-empty">No comments yet.</p>'
    older = '<p class="field-help">Older comments are available with JavaScript turned on.</p>' if (data or {}).get("has_older") else ""
    return note + older + '<ol class="comment-list">' + "".join(render_comment(c, reply=False) for c in comments) + "</ol>"


def apply(site: Path, snapshot: dict, generated_at: str) -> int:
    changed = 0
    for page in sorted((site / "podcast" / "episodes").glob("episode-*.html")):
        match = re.fullmatch(r"episode-(\d+)\.html", page.name)
        if not match:
            continue
        text = page.read_text(encoding="utf-8")
        if text.count(START) != 1 or text.count(END) != 1:
            continue
        before, rest = text.split(START, 1)
        _, after = rest.split(END, 1)
        rendered = render_episode(snapshot.get(match.group(1)), generated_at)
        updated = f"{before}{START}{rendered}{END}{after}"
        if updated != text:
            page.write_text(updated, encoding="utf-8")
            changed += 1
    return changed


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("site", type=Path, help="the staged site folder (normally _site)")
    parser.add_argument("--snapshot-file", type=Path, help="read the snapshot JSON from a file instead of the network (tests)")
    args = parser.parse_args(argv)
    if not (args.site / "podcast" / "episodes").is_dir():
        print(f"No staged episode pages in {args.site}; nothing to do.")
        return 0
    generated_at = datetime.now(timezone.utc).isoformat()
    try:
        if args.snapshot_file:
            snapshot = json.loads(args.snapshot_file.read_text(encoding="utf-8"))
        else:
            snapshot = fetch_snapshot(*read_config())
    except Exception as error:  # the deploy must not fail because comments couldn't be read
        print(f"::warning::Comment snapshot skipped: {type(error).__name__}. Pages keep the 'turn on JavaScript' note.")
        return 0
    changed = apply(args.site, snapshot, generated_at)
    print(f"Comment snapshot written into {changed} episode page(s).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
