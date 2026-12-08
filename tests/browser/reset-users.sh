#!/bin/bash
# LOCAL TEST STACK ONLY. Wipes users/roles/bans/invites and admin-added moderation entries in the local Docker database
# and recreates two fictional test users. Aborts unless every target is the local stack.
set -euo pipefail
cd "$(dirname "$0")/../.."

LOCAL_API="http://127.0.0.1:54321"
LOCAL_CONTAINER="supabase_db_holotable-chaos-website"

API_URL=""; SECRET_KEY=""
eval "$(supabase status -o env 2>/dev/null | grep -E '^(API_URL|SECRET_KEY)=')" || true

# Guard 1: the auth API must be the local stack, nothing else.
if [ "$API_URL" != "$LOCAL_API" ]; then
  echo "ABORT: API_URL is '$API_URL', not $LOCAL_API. Refusing to touch anything." >&2; exit 1
fi
# Guard 2: the database container must exist locally and publish Postgres on 127.0.0.1:54322 only.
PORTS=$(docker port "$LOCAL_CONTAINER" 5432/tcp 2>/dev/null || true)
if ! echo "$PORTS" | grep -qE '^(127\.0\.0\.1|0\.0\.0\.0|\[::\]):54322$'; then
  echo "ABORT: local database container '$LOCAL_CONTAINER' is not running on port 54322 (got: '$PORTS')." >&2; exit 1
fi
# Guard 3: the key must come from the local stack (supabase status), never typed in or copied from elsewhere.
if [ -z "$SECRET_KEY" ]; then
  echo "ABORT: no local secret key from 'supabase status'." >&2; exit 1
fi

psql_local() { docker exec "$LOCAL_CONTAINER" psql -U postgres -qtA -v ON_ERROR_STOP=1 -c "$1" >/dev/null; }

psql_local "begin; select set_config('app.owner_change_allowed','on',true); delete from public.user_roles; delete from public.bans; delete from public.admin_invites; delete from private.blocked_terms where source = 'admin'; delete from private.allowed_terms where source = 'admin'; delete from private.reserved_names where source = 'admin'; delete from private.name_exceptions; delete from auth.users; commit;"
# Answers and comments left by deleted test users (kept as "Deleted listener" by design) would pile up run after run.
psql_local "delete from public.qotw_answers where user_id is null; delete from public.comments where user_id is null;"
for e in owner@example.test listener@example.test; do
  curl -sf -o /dev/null -X POST "$LOCAL_API/auth/v1/admin/users" -H "apikey: $SECRET_KEY" -H "Authorization: Bearer $SECRET_KEY" \
    -H 'Content-Type: application/json' -d "{\"email\":\"$e\",\"password\":\"test-password-123\",\"email_confirm\":true}"
done
psql_local "begin; select set_config('app.owner_change_allowed','on',true); insert into public.user_roles(user_id, role) select id,'owner' from auth.users where email='owner@example.test'; commit;"
psql_local "insert into public.profiles(id, display_name, bio, ally_code) select id, 'Holo Tester', 'GAC grinder, mod hoarder.', '123456789' from auth.users where email='listener@example.test';"
psql_local "update public.profiles set display_name_changed_at = null;"  # seeded names aren't under the 30-day wait
echo "Local test users reset on $LOCAL_API (container $LOCAL_CONTAINER)."
