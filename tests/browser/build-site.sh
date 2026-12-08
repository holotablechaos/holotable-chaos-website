#!/bin/bash
# LOCAL ONLY. Builds a copy of the site in tests/browser/localsite/ that talks to the LOCAL Supabase stack, and
# serves it the way GitHub Pages does (clean addresses) on http://127.0.0.1:8002.
# Aborts, and serves nothing, unless the copy's config points only at the local stack.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SITE="$HERE/localsite"
PORT="${PORT:-8002}"
LOCAL_API="http://127.0.0.1:54321"
PROD_REF="$(grep -oE 'https://[a-z0-9]+\.supabase\.co' "$REPO/assets/js/supabase-config.js" | sed -E 's#https://([a-z0-9]+)\..*#\1#' || true)"

pkill -f "ghpages_server.py $PORT" 2>/dev/null || true
rm -rf "$SITE" && mkdir -p "$SITE"
python3 "$HERE/copy_site.py" "$SITE" >/dev/null

API_URL=""; PUBLISHABLE_KEY=""
eval "$(cd "$REPO" && supabase status -o env 2>/dev/null | grep -E '^(API_URL|PUBLISHABLE_KEY)=')" || true
if [ "$API_URL" != "$LOCAL_API" ] || [ -z "$PUBLISHABLE_KEY" ]; then
  rm -rf "$SITE"; echo "ABORT: the local Supabase stack isn't running (API_URL='$API_URL'). Start it with 'supabase start'." >&2; exit 1
fi
CONFIG="$SITE/assets/js/supabase-config.js"
printf 'window.HC_SUPABASE_CONFIG = { url: "%s", publishableKey: "%s" };\n' "$LOCAL_API" "$PUBLISHABLE_KEY" > "$CONFIG"

# The copy may only talk to the local stack.
if grep -q "supabase\.co" "$CONFIG" || ! grep -q "\"$LOCAL_API\"" "$CONFIG"; then
  rm -rf "$SITE"; echo "ABORT: the test config doesn't point only at $LOCAL_API." >&2; exit 1
fi
if [ -n "$PROD_REF" ] && grep -rl "$PROD_REF" "$SITE" >/dev/null 2>&1; then
  rm -rf "$SITE"; echo "ABORT: a file in the test site still references the hosted project." >&2; exit 1
fi

# Built at deploy time on the real site; built here the same way.
python3 "$REPO/scripts/build_search_index.py" "$SITE" >/dev/null
python3 "$REPO/scripts/add_canonical_links.py" "$SITE" >/dev/null

(nohup python3 "$HERE/ghpages_server.py" "$PORT" "$SITE" </dev/null >/dev/null 2>&1 &) </dev/null >/dev/null 2>&1
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 0.1; done
echo "Serving the local test site on http://127.0.0.1:$PORT (Supabase: $LOCAL_API)."
