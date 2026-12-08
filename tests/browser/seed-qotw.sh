#!/bin/bash
# LOCAL ONLY: load the repo's public question feed into the local database and add one fictional
# answer by the local test owner to the newest closed question. Aborts unless the target is local.
set -euo pipefail
TMP_SQL=$(mktemp)
C="supabase_db_holotable-chaos-website"
docker port "$C" 5432/tcp | grep -qE ':54322$' || { echo "ABORT: not the local container" >&2; exit 1; }
FEED="$(cd "$(dirname "$0")/../.." && pwd)/community/qotw.json"
python3 - "$FEED" > "$TMP_SQL" <<'PY'
import json, sys
feed = json.load(open(sys.argv[1]))
literal = json.dumps(feed).replace("'", "''")
closed = max(q["episode"] for q in feed["questions"] if q["episode"] != feed["current_episode"])
print(f"select private.qotw_apply('{literal}'::jsonb);")
print(f"""insert into public.qotw_answers (episode, user_id, body)
select {closed}, id, 'A fictional answer from the test owner.' from auth.users where email = 'owner@example.test'
on conflict do nothing;""")
print(f"select set_config('app.feature_change', 'on', false); update public.qotw_answers set featured_at = now() where episode = {closed};")
PY
docker exec -i "$C" psql -U postgres -qtA -v ON_ERROR_STOP=1 < "$TMP_SQL" >/dev/null
rm -f "$TMP_SQL"
echo "Local questions loaded from community/qotw.json (container $C)."
