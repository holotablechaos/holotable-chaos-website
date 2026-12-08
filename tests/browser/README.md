# Browser suites (local only)

End-to-end checks of the site in Chrome and WebKit (Playwright), at phone widths (320, 375 and 430px) and
signed out and signed in (`e2e-header-menu` also covers every header width from 1920 down to 320px). They run against a **local** copy of the site wired to the **local** Supabase stack
in Docker, with fictional test accounts. They never touch the live site or the hosted database.

## Safety guards (keep them)

- `build-site.sh` writes the local stack's URL and key into the test copy's `supabase-config.js`, and refuses
  to serve anything if the config, or any file in the copy, still points at a hosted Supabase project.
- `reset-users.sh` and `seed-qotw.sh` refuse to run unless `supabase status` reports the local API
  (`http://127.0.0.1:54321`) and the database container publishes Postgres on local port 54322.
- Every suite checks the served config before starting and aborts if it isn't the local stack. It also blocks
  every request to `*.supabase.co`/`*.supabase.in` inside the browsers.
- Test accounts are `owner@example.test` and `listener@example.test` (password `test-password-123`, local only).
  All names, answers, comments and moderation words in the suites are made up.

## One-time setup

1. Docker and the Supabase CLI. From the repository root: `supabase start`, then `supabase db reset --local`
   to apply every migration to the local database.
2. Node 20 or later, Google Chrome, Python 3 and `ffmpeg`. `ffmpeg` makes `fixtures/silence-200s.mp3`, a
   200-second silent track the listening tests play, on the first run.
3. In this folder: `npm ci`, then `npx playwright install webkit`. Chrome is used from your installed copy.

## Running

```sh
bash tests/browser/run-all.sh                 # every suite (about 35 minutes)
bash tests/browser/run-all.sh tabs members    # only some (the name without e2e- or .js)
```

`run-all.sh` builds the local copy (`build-site.sh`), serves it on http://127.0.0.1:8002 the way GitHub Pages
does (`/podcast/` and `/members/profile` work), and resets the test users before each suite. It prints one line
per suite, plus the first failures. Full output is in `results/<suite>.txt`, screenshots in
`results/screenshots/`. Both are git-ignored.

### Comparing against another branch (optional)

`e2e-cards` and `e2e-urls` can also check that the header and page layout match another copy of the site.
Serve that copy on another port with local config, then set `COMPARE_BASE`:

```sh
git worktree add /tmp/hc-main main
cp tests/browser/localsite/assets/js/supabase-config.js /tmp/hc-main/assets/js/
python3 tests/browser/ghpages_server.py 8003 /tmp/hc-main &
COMPARE_BASE=http://127.0.0.1:8003 bash tests/browser/run-all.sh cards urls
```

## What's here

| File | What it does |
|---|---|
| `run-all.sh` | Builds and serves the local copy, resets users, runs the suites and prints a summary |
| `build-site.sh` | Copies the published files (`copy_site.py`, the same list as `scripts/stage_pages.py`), adds local config, the search index and canonical links, and serves them |
| `ghpages_server.py` | A small local server that answers like GitHub Pages (`/x` → `x.html`, folders → `index.html`) |
| `reset-users.sh` | Recreates the two fictional users and clears what earlier runs left behind (local database only) |
| `seed-qotw.sh` | Loads `community/qotw.json` into the local database and adds one fictional answer |
| `suites/e2e-*.js` | One suite per area: account tabs, admin, badges, featured badge, comments, header and small-screen menu, listening, members, search, clean URLs, clickable cards, and so on |

A suite is a plain Node script: it prints `PASS`/`FAIL` lines and a summary, and exits non-zero if anything failed.

### Known local-only flake

The site (port 8002) and the local API (port 54321) are different origins. WebKit sometimes drops a request with
"… due to access control checks" when a page changes mid-request. The suites ignore that message in page-error
checks. Very occasionally it also makes one WebKit step fail (for example `e2e-admin` "Delete removes the
answer"). Rerun that suite on its own (`bash tests/browser/run-all.sh admin`). The live site uses a single
hosted API and isn't affected.

## Not in CI

These suites need Docker, the full local Supabase stack, two browsers and about 35 minutes, so they aren't run
on pull requests. CI keeps running the database tests (`supabase test db`) and the mobile layout check. Run the
browser suites locally before merging changes to pages, scripts or migrations.

## Not published

This folder isn't in the `scripts/stage_pages.py` allowlist, so none of it is deployed.
