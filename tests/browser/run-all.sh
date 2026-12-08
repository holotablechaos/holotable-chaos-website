#!/bin/bash
# LOCAL ONLY. Runs the browser suites against the local test site and the local Supabase stack.
#   bash tests/browser/run-all.sh                 # every suite
#   bash tests/browser/run-all.sh tabs members    # only these (names without the e2e- prefix or .js)
# Each suite starts from a fresh reset of the local test users. Output goes to tests/browser/results/<suite>.txt.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"
mkdir -p results/screenshots

[ -d node_modules/playwright ] || { echo "Run 'npm ci' in tests/browser first (see README.md)." >&2; exit 1; }
if [ ! -f fixtures/silence-200s.mp3 ]; then
  command -v ffmpeg >/dev/null || { echo "ffmpeg is needed once, to make fixtures/silence-200s.mp3." >&2; exit 1; }
  ffmpeg -loglevel error -y -f lavfi -i anullsrc=r=22050:cl=mono -t 200 -c:a libmp3lame -b:a 8k fixtures/silence-200s.mp3
fi

# Guarded: aborts unless the copy talks only to the local stack.
bash build-site.sh || exit 1

if [ $# -gt 0 ]; then
  SUITES=(); for s in "$@"; do s="${s%.js}"; SUITES+=("e2e-${s#e2e-}"); done
else
  SUITES=(); for f in suites/e2e-*.js; do SUITES+=("$(basename "$f" .js)"); done
fi

failed=0
for t in "${SUITES[@]}"; do
  [ -f "suites/$t.js" ] || { echo "$t: no such suite"; failed=1; continue; }
  bash reset-users.sh >/dev/null || { echo "$t: reset failed (is the local stack running?)"; failed=1; continue; }
  start=$(date +%s)
  node "suites/$t.js" > "results/$t.txt" 2>&1; rc=$?
  summary=$(grep -E '^[0-9]+(/[0-9]+)? passed|passed, [0-9]+ failed' "results/$t.txt" | tail -1)
  fails=$(grep -c '^FAIL' "results/$t.txt")
  [ $rc -ne 0 ] && failed=1
  printf '%-24s %s  %s  (%ss)\n' "$t" "$([ $rc -eq 0 ] && echo ok || echo FAILED)" "${summary:-no summary, see results/$t.txt}" "$(( $(date +%s) - start ))"
  [ "$fails" -gt 0 ] && grep '^FAIL' "results/$t.txt" | head -5 | sed 's/^/    /'
done
exit $failed
