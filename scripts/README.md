# Buzzsprout episode sync

The sync uses only the Python standard library. From the project root, preview the feed without changing files:

```powershell
python scripts/sync_buzzsprout.py --dry-run
```

Run the actual import after reviewing the preview:

```powershell
python scripts/sync_buzzsprout.py
```

The script reads the Buzzsprout RSS feed, merges items into `content/episodes.json`, adds new cards inside the marked RSS-managed area in `podcast/index.html`, and creates a page only for a new episode whose page does not already exist. It also regenerates the homepage "Start here" latest-episode card between the `LATEST_EPISODE_HOME_START`/`LATEST_EPISODE_HOME_END` markers in `index.html`: the episode with the highest number, its title, a short footer-free description and a link to its episode page. The file is only rewritten when the card changes, so a run with no new episode leaves it untouched. `--dry-run` never touches it. Offline fixture mode is available with:

```powershell
python scripts/sync_buzzsprout.py --dry-run --feed-file scripts/fixtures/buzzsprout-sample.xml
```

Run the safety tests with:

```powershell
python -m unittest discover -s scripts/tests -v
```

## Archive protections

- The JSON catalog is the permanent inventory. Items missing from a later RSS response are retained: a page or catalog entry is never deleted or rewritten because the feed lacks that episode.
- **Matching.** A feed item is an existing episode when its GUID (or an `alternate_guids` entry) is known; or its title (without "Episode N:", case, "&"/"and" and punctuation) and number agree; or the feed gives a number the archive has and the titles are alike (a reupload that changes a separator or fixes a typo). The new GUID is then stored as an alternate GUID, so it matches by GUID from then on. The episode keeps its number and URL.
- **Numbers.** A new episode must be newer than the newest archived one. If the feed numbers it (`<itunes:episode>`), that number must be the next one (newest + 1); any other number is held, never filed under a number of the sync's choosing. A new item with no feed number gets the next number. A number only mentioned in the title is not the feed's number.
- **Held back.** An item that matches nothing and is not newer than the newest archived episode (almost always an old episode reuploaded under a changed title), and a new item whose feed number is not the next one (a gap, or a number another title has), are held. The rest of the feed still applies and is published; then the workflow's last step fails and lists each newly held item (title, guid, feed number, date, reason), so GitHub's failure email names it. The archive remembers each held item (`held_items`: guid and reason), so later runs list it under "still held" in the run summary and stay green. An item that is fixed (on Buzzsprout, or by adding its GUID to the right episode's `alternate_guids` in `content/episodes.json`) or leaves the feed is forgotten. The remembered feed size (`feed_state`) counts applied items only, so a held item leaving the feed is not a smaller feed.
- **Titles.** A matched episode's title that changes beyond case, "&"/"and", punctuation or spaces keeps the stored title and is listed as a warning in the run summary. It never fails the run.
- **Partial or reordered feeds.** The archive remembers the last feed it applied (`feed_state`). A feed with fewer episodes than that, or whose newest episode is older than the newest archived one, is refused with the reason in the run summary and nothing is changed. A feed that only grows, in any order, is fine. After a deliberate deletion on Buzzsprout run `python scripts/sync_buzzsprout.py --accept-smaller-feed`.
- **Updates.** Empty fields are filled; a known publish time or link is never replaced, and an empty feed value never empties one. **A reupload** (a feed item that matches an episode by number or title but has a guid the episode never had) stores its guid as an alternate guid, and its enclosure (audio URL and type), length and artwork replace the old ones. An item with a known guid, a held item, or one that matches nothing never changes an episode. Every matched episode follows the feed's description and summary, and its page is rebuilt when they change (every episode page is generated from the archive, so it is simply rebuilt). A title follows the feed only when the two differ just in case, "&"/"and", punctuation or spaces; any other title change is held (the stored title stays) and listed in the run summary. An episode's number and URL never change.
- **Question of the Week wording.** Once the site has published a question taken from show notes, new show notes never change it: `build_qotw.py` keeps the published text and lists the episode with the old and new wording. To change it on purpose, add a `content/qotw.json` entry.
- **Dates** on episode pages are the calendar day in `America/New_York` from the tz database ("May 16, 2026" for a release at 03:00 UTC on May 17), never a fixed offset. The page's `datetime` attribute and the episode list the badges read keep the full UTC time.
- Network, XML, archive, and marker validation happens before output changes; files are replaced atomically one at a time.
- `scripts/build_qotw.py` also only moves forward: it refuses to open the question of an older episode than the one showing now (see "retired_episodes" in `content/qotw.json`, or `--allow-retreat`).

The command is hosting independent. After the repository and hosting provider are chosen, a scheduled job can run this command and pass the resulting static-file changes through the selected site's normal review and publishing process. No schedule or deployment workflow is enabled in this project.

## Question of the Week

The Question of the Week rotates automatically with each new episode. Every 15 minutes, `.github/workflows/update-episodes.yml` imports any new Buzzsprout episode, then runs `scripts/build_qotw.py`. That script reads the `Question of the Week:` line from each episode's show notes in `content/episodes.json`. The newest episode with a question becomes the open question on the Question of the Week page and in the homepage and Community previews. Every earlier question moves to the archive, newest first. If anything changed, the workflow commits it and starts the Pages deploy.

Nothing records which question is "current"; it is worked out from the episodes on every run. So reruns are safe: when no new episode has arrived, the build reports `No changes` and nothing is committed.

To make a question appear automatically, put a line like this in the episode's Buzzsprout description, before the usual "Want your roster reviewed…" text:

```
Question of the Week: What are your thoughts on Droid Destruction so far?
```

The question runs from the label to the standard footer ("Support the show" or "Want your roster reviewed"), so it may have several sentences. If the footer is missing or reworded, only the first sentence is read, and a hand entry in `content/qotw.json` fixes that.

`content/qotw.json` is only for exceptions:

- **The show notes don't include the question, or the wording needs fixing.** Add `{"episode": 24, "text": "Your question?"}` to `questions`. An entry here always wins over the show notes. `episode_title` is optional and defaults to the episode's title.
- **An episode had no question.** Add its number to `no_question_episodes`.

Then rebuild and check the result:

```powershell
python scripts/build_qotw.py
```

Imported episodes follow the feed's show notes, so editing a description in Buzzsprout reaches the site at the next sync. Use a `content/qotw.json` entry to fix a question's wording by hand.

If the newest episode has no question, the site keeps showing the previous question, the build prints a warning, and the workflow adds that warning to its run summary. The deploy still runs. Episodes with no question on record are listed at the bottom of the archive.

The answer email subject stays `Holotable Chaos QotW #<episode> Submission`, where the number is the episode number.

Run the QotW checks with:

```powershell
python -m unittest discover -s scripts/tests -p test_build_qotw.py -v
```

## SWGoH events calendar

The calendar importer reads the publicly documented SWGoH Events iCalendar feed (`https://swgohevents.com/ical`) using Python's standard library. SWGoH Events documents this URL for subscribing to upcoming events in calendar applications. The importer updates `content/events.json` and only the marked calendar section of `resources/index.html`. The page displays the last successful feed refresh time. The existing saved snapshot remains unchanged if the feed is unavailable, malformed, incomplete, or has no usable upcoming events.

Preview a live refresh without changing files, then run the actual refresh when desired:

```powershell
python scripts/sync_events_calendar.py --dry-run
python scripts/sync_events_calendar.py
```

Offline fixture checks and saved-page rendering are available with:

```powershell
python scripts/sync_events_calendar.py --dry-run --feed-file scripts/fixtures/swgohevents-sample.ics
python scripts/sync_events_calendar.py --render-saved
python -m unittest discover -s scripts/tests -v
```

Events are identified by their iCalendar UID (and recurrence ID when present), sorted by start date, and updated in place when titles or dates change. Empty, malformed, incomplete, or unreachable feeds leave both saved files unchanged and report a clear error. The importer remains hosting-independent.

The GitHub Pages workflow runs a refresh daily at 10:23 UTC and also refreshes before a manually started workflow run. It runs the offline calendar tests before making a live request. On success it commits only `content/events.json` and `resources/index.html`, then the same workflow deploys the refreshed site. A failed test, fetch, parse, or commit prevents the deploy step, leaving the currently published site untouched. No additional secret is needed by the calendar importer; the refresh job uses GitHub's repository token with `contents: write`, while Pages deployment keeps its existing permissions and configuration.
