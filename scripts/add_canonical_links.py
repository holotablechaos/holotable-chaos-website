#!/usr/bin/env python3
"""Add a canonical link (the clean address on SITE_URL) to every public, indexable page of the staged site.

Runs in the Pages deploy after scripts/stage_pages.py and only writes into the staged folder (_site/), never
the repository, so a future domain change is one edit: SITE_URL below. Pages marked noindex (account, admin,
members) and the search page get no canonical link. Clean addresses: index.html is the folder
(/podcast/), any other page drops .html (/podcast/episodes/episode-23). Safe to rerun: an existing canonical
link is replaced, so a second run changes nothing.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

SITE_URL = "https://holotablechaos.com"
SKIP = ("search/index.html",)  # not noindex, but a results page is no page to index
ROBOTS_NOINDEX = re.compile(r'<meta\s+name="robots"\s+content="[^"]*\bnoindex\b', re.IGNORECASE)
CANONICAL = re.compile(r'\n?[ \t]*<link rel="canonical" href="[^"]*" />')


def clean_path(relative: str) -> str:
    """'index.html' -> '/', 'podcast/index.html' -> '/podcast/', 'members/profile.html' -> '/members/profile'."""
    if relative == "index.html":
        return "/"
    if relative.endswith("/index.html"):
        return "/" + relative[: -len("index.html")]
    return "/" + relative[: -len(".html")]


def canonical_url(relative: str) -> str:
    return SITE_URL + clean_path(relative)


def indexable(relative: str, text: str) -> bool:
    return relative not in SKIP and not ROBOTS_NOINDEX.search(text)


def add_to_page(relative: str, text: str) -> str:
    text = CANONICAL.sub("", text)
    if not indexable(relative, text):
        return text
    match = re.search(r'\n([ \t]*)<link rel="stylesheet"', text)
    if not match:
        raise ValueError(f"{relative}: no stylesheet link to place the canonical link before")
    tag = f'\n{match.group(1)}<link rel="canonical" href="{canonical_url(relative)}" />'
    return text[: match.start()] + tag + text[match.start():]


def run(site: Path) -> int:
    added = 0
    for page in sorted(site.rglob("*.html")):
        relative = page.relative_to(site).as_posix()
        text = page.read_text(encoding="utf-8")
        new = add_to_page(relative, text)
        if new != text:
            page.write_text(new, encoding="utf-8")
        added += 'rel="canonical"' in new
    return added


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("site", type=Path, help="the staged site folder (normally _site)")
    args = parser.parse_args(argv)
    if not args.site.is_dir():
        print(f"No staged site in {args.site}; nothing to do.")
        return 0
    print(f"Canonical links on {run(args.site)} indexable pages ({SITE_URL}).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
