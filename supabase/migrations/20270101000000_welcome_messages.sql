-- Welcome messages for new Discord members (replaces the Ori bot's welcomes). Switched OFF until the owner turns it on.
--
-- * No live connection: a scheduled job (every 5 minutes) calls Discord's REST API from the database, so the bot
--   always looks offline and a new member waits up to about 5 minutes for their welcome.
-- * Each run lists the server's members (GET /guilds/{id}/members, 1000 per page, paging with "after"). Discord returns
--   them in user-ID order, not join order, so every run reads ALL pages (at most 10,000 members; more pauses the job).
--   New joins are the non-bot members whose joined_at is strictly after the checkpoint; a person who leaves and
--   rejoins has a later joined_at and is welcomed again.
-- * NO RETENTION OF INDIVIDUALS. The job reads each member's user ID, join time and whether they are a bot (and, only
--   when the "no ping" setting is on, the display name to put in bold). None of it is stored or logged. The only state
--   is in the one private settings row: the checkpoint timestamp, a small failure counter tied to a join timestamp, and
--   aggregate counts per day. There is no table of people.
-- * EXPORTS, ACCOUNT DELETION: nothing is added to "Download my data", account deletion or "Export everything",
--   because nothing about any person is stored (the server's members need not have an account on the site).
-- * One welcome is posted, then the checkpoint is moved in its own statement, and the scheduled command COMMITs after
--   every step. So a crash between a post and its checkpoint update can repeat at most ONE welcome.
-- * The bot token stays in Vault; the server ID is the existing one; the welcome channel ID lives in the private
--   settings row and is never in the repository. Until all three are set every run skips quietly.
-- * Tests replace private.discord_call() and private.notify_admins() with fakes; nothing here calls Discord in tests.

alter table private.site_settings
  add column discord_welcome_channel_id text check (discord_welcome_channel_id is null or discord_welcome_channel_id ~ '^[0-9]{17,20}$'),
  add column discord_welcome_test_role_id text check (discord_welcome_test_role_id is null or discord_welcome_test_role_id ~ '^[0-9]{17,20}$'),  -- the admin role the test welcome pings
  add column welcome_enabled boolean not null default false,
  add column welcome_checkpoint timestamptz,                       -- members who joined after this are welcomed
  add column welcome_second_line boolean not null default true,    -- the "Want a ping for each new episode?" line
  add column welcome_no_ping boolean not null default false,       -- bold display name instead of a mention
  add column welcome_paused boolean not null default false,
  add column welcome_pause_reason text check (welcome_pause_reason is null or welcome_pause_reason in
    ('no_intent', 'no_access', 'wrong_server', 'bad_token', 'channel', 'too_many')),
  add column welcome_fail_joined_at timestamptz,                   -- join time (a timestamp only) of the member whose post keeps failing
  add column welcome_fail_count integer not null default 0 check (welcome_fail_count >= 0),
  add column welcome_cap_alert_day date,                           -- the day the "daily cap reached" alert was last sent
  add column welcome_daily jsonb not null default '{}'::jsonb;     -- {"YYYY-MM-DD": {"sent": n, "failed": n, "skipped": n, "capped": n}}, 14 days, counts only

-- The list endpoint returns a JSON array; the shared caller only parsed objects. Everything else is unchanged.
create or replace function private.discord_call(p_method text, p_path text, p_body jsonb default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_token text;
  v_res extensions.http_response;
  v_body jsonb;
begin
  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'discord_bot_token';
  if coalesce(v_token, '') = '' then
    return jsonb_build_object('status', 0);
  end if;
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '8000');
  select * into v_res from extensions.http((p_method, 'https://discord.com/api/v10' || p_path,
    array[extensions.http_header('Authorization', 'Bot ' || v_token), extensions.http_header('X-Audit-Log-Reason', 'Holotable Chaos notifications')],
    'application/json', coalesce(p_body::text, ''))::extensions.http_request);
  begin
    v_body := case when v_res.content like '{%' or v_res.content like '[%' then v_res.content::jsonb end;
  exception when others then
    v_body := null;
  end;
  return jsonb_build_object('status', coalesce(v_res.status, 0), 'body', v_body);
exception when others then
  return jsonb_build_object('status', 0);  -- never let Discord being down break anything else
end;
$$;

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
create function private.welcome_configured() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.site_settings where id and discord_guild_id is not null and discord_welcome_channel_id is not null)
     and exists (select 1 from vault.decrypted_secrets where name = 'discord_bot_token' and coalesce(decrypted_secret, '') <> '');
$$;

-- Adds to one of today's counters (UTC day) and drops days older than 14. Counts only.
create function private.welcome_count(p_key text, p_n integer default 1) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_day text := to_char(now() at time zone 'utc', 'YYYY-MM-DD');
  v_oldest text := to_char((now() at time zone 'utc') - interval '13 days', 'YYYY-MM-DD');
begin
  update private.site_settings s
     set welcome_daily = (
       select coalesce(jsonb_object_agg(x.k, x.v), '{}'::jsonb) from (
         select t.key as k, t.value as v from jsonb_each(s.welcome_daily) t where t.key >= v_oldest and t.key <> v_day
         union all
         select v_day, jsonb_set(coalesce(s.welcome_daily -> v_day, '{}'::jsonb), array[p_key],
                                 to_jsonb(coalesce((s.welcome_daily -> v_day ->> p_key)::integer, 0) + p_n))) x)
   where s.id;
end;
$$;

-- The welcome. The mention is either <@id> or the bold display name. Escaped text can be longer than it looks, so the
-- name is cut first; the whole message stays far under Discord's 2000 characters.
create function private.welcome_text(p_mention text, p_second_line boolean) returns text
language sql immutable set search_path = '' as $$
  select 'Welcome to the Holotable Chaos Discord, ' || p_mention || '! Glad you''re here.'
      || case when p_second_line
              then E'\nWant a ping for each new episode? Switch on Discord notifications here: <https://holotablechaos.com/account/#alerts>'
              else '' end;
$$;

-- Why Discord refused the member list, in one word (null = a temporary problem, try again later).
-- 403 with the server readable means the Server Members intent is off; 403 otherwise means no access.
create function private.welcome_problem(p_guild text, p_status integer) returns text
language plpgsql security definer set search_path = '' as $$
begin
  if p_status = 401 then
    return 'bad_token';
  elsif p_status = 404 then
    return 'wrong_server';
  elsif p_status = 403 then
    return case when coalesce((private.discord_call('GET', format('/guilds/%s', p_guild)) ->> 'status')::integer, 0) = 200
                then 'no_intent' else 'no_access' end;
  end if;
  return null;
end;
$$;

-- Reads every page of the member list. Returns {"status": ...} where status is ok, limited, error, too_many or a
-- problem word; when ok also the number of new joins and the OLDEST one (its ID, join time and display name), which
-- exists only in this return value. Nothing is stored.
create function private.welcome_scan(p_guild text, p_after timestamptz) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_after_id text := '0';
  v_res jsonb;
  v_status integer;
  v_body jsonb;
  v_n integer;
  v_m jsonb;
  v_id text;
  v_joined timestamptz;
  v_count integer := 0;
  v_oldest_id text;
  v_oldest_joined timestamptz;
  v_oldest_name text;
  v_problem text;
begin
  for v_page in 1..11 loop
    v_res := private.discord_call('GET', format('/guilds/%s/members?limit=1000&after=%s', p_guild, v_after_id));
    v_status := coalesce((v_res ->> 'status')::integer, 0);
    v_body := v_res -> 'body';
    if v_status = 429 then
      return jsonb_build_object('status', 'limited');
    elsif v_status <> 200 or jsonb_typeof(v_body) is distinct from 'array' then
      v_problem := private.welcome_problem(p_guild, v_status);
      return jsonb_build_object('status', coalesce(v_problem, 'error'));
    end if;
    v_n := jsonb_array_length(v_body);
    if v_page = 11 and v_n > 0 then
      return jsonb_build_object('status', 'too_many');   -- more than 10,000 members
    end if;
    for v_m in select e from jsonb_array_elements(v_body) e loop
      v_id := v_m #>> '{user,id}';
      if v_id is null or v_id !~ '^[0-9]{17,20}$' then
        continue;
      end if;
      v_after_id := v_id;   -- pages come in ID order
      if coalesce((v_m #>> '{user,bot}')::boolean, false) or coalesce(v_m ->> 'joined_at', '') !~ '^\d{4}-\d\d-\d\dT' then
        continue;
      end if;
      v_joined := (v_m ->> 'joined_at')::timestamptz;
      if v_joined > p_after then
        v_count := v_count + 1;
        if v_oldest_joined is null or v_joined < v_oldest_joined then
          v_oldest_id := v_id;
          v_oldest_joined := v_joined;
          v_oldest_name := coalesce(nullif(v_m ->> 'nick', ''), nullif(v_m #>> '{user,global_name}', ''), nullif(v_m #>> '{user,username}', ''));
        end if;
      end if;
    end loop;
    exit when v_n < 1000;
  end loop;
  return jsonb_build_object('status', 'ok', 'count', v_count, 'id', v_oldest_id, 'joined', v_oldest_joined, 'name', v_oldest_name);
end;
$$;

-- ---------------------------------------------------------------------------
-- The job: one step = at most one welcome. The scheduled command runs ten steps with a COMMIT after each, so every
-- welcome and its checkpoint commit together, and the flag hc.welcome_run (session only, never stored) stops the rest of the
-- run as soon as there is nothing more to do or something went wrong.
-- Returns idle, none, sent, retry, skipped, capped, paused, limited, error, run_cap, busy or stopped.
-- ---------------------------------------------------------------------------
create function private.welcome_step() returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_flag text := coalesce(current_setting('hc.welcome_run', true), '0');
  v_done integer;
  v_s private.site_settings%rowtype;
  v_started timestamptz;
  v_scan jsonb;
  v_status text;
  v_today text := to_char(now() at time zone 'utc', 'YYYY-MM-DD');
  v_mention text;
  v_payload jsonb;
  v_res jsonb;
  v_code integer := 0;
  v_reason text;
  v_fails integer;
  v_joined timestamptz;
  v_count integer;
begin
  if v_flag = 'stop' then
    return 'stopped';
  end if;
  v_done := case when v_flag ~ '^[0-9]+$' then v_flag::integer else 0 end;
  if v_done >= 10 then                                   -- at most 10 welcomes per run
    perform set_config('hc.welcome_run', 'stop', false);
    return 'run_cap';
  end if;

  select * into v_s from private.site_settings where id for update skip locked;
  if not found then
    perform set_config('hc.welcome_run', 'stop', false);
    return 'busy';
  end if;
  if not v_s.welcome_enabled or v_s.welcome_paused or v_s.welcome_checkpoint is null or not private.welcome_configured() then
    perform set_config('hc.welcome_run', 'stop', false);  -- off, paused or not set up: skip quietly
    return 'idle';
  end if;

  v_started := clock_timestamp();
  v_scan := private.welcome_scan(v_s.discord_guild_id, v_s.welcome_checkpoint);
  v_status := v_scan ->> 'status';
  if v_status <> 'ok' then
    perform set_config('hc.welcome_run', 'stop', false);
    if v_status in ('no_intent', 'no_access', 'wrong_server', 'bad_token', 'too_many') then
      update private.site_settings set welcome_paused = true, welcome_pause_reason = v_status where id;
      perform private.welcome_count('failed');
      perform private.notify_admins(case v_status
        when 'no_intent' then 'Discord welcome messages are paused: Discord says the bot is missing the Server Members intent. Switch it on in the Developer Portal, then press Check connection: https://holotablechaos.com/admin/index.html#alerts'
        when 'too_many' then 'Discord welcome messages are paused: the server has more than 10,000 members, which is over the safety limit. Details: https://holotablechaos.com/admin/index.html#alerts'
        when 'bad_token' then 'Discord welcome messages are paused: Discord did not accept the bot token. Fix it, then press Check connection: https://holotablechaos.com/admin/index.html#alerts'
        when 'wrong_server' then 'Discord welcome messages are paused: Discord says the server ID is wrong or unknown to the bot. Fix it, then press Check connection: https://holotablechaos.com/admin/index.html#alerts'
        else 'Discord welcome messages are paused: the bot has no access to the server. Fix it, then press Check connection: https://holotablechaos.com/admin/index.html#alerts' end);
      return 'paused';
    elsif v_status = 'error' then
      perform private.welcome_count('failed');     -- a temporary problem: try again next run
      return 'error';
    end if;
    return 'limited';
  end if;

  v_count := coalesce((v_scan ->> 'count')::integer, 0);
  if v_count = 0 then
    perform set_config('hc.welcome_run', 'stop', false);
    return 'none';
  end if;
  v_joined := (v_scan ->> 'joined')::timestamptz;

  -- Daily cap: a raid or rejoin spam. Stop welcoming, move the checkpoint up to when this scan began, count the rest, alert once a day.
  if coalesce((v_s.welcome_daily -> v_today ->> 'sent')::integer, 0) >= 100 then
    update private.site_settings set welcome_checkpoint = v_started, welcome_fail_joined_at = null, welcome_fail_count = 0 where id;
    perform private.welcome_count('skipped', v_count);
    perform private.welcome_count('capped', v_count);
    if v_s.welcome_cap_alert_day is distinct from v_today::date then
      update private.site_settings set welcome_cap_alert_day = v_today::date where id;
      perform private.notify_admins('Discord welcome messages hit the limit of 100 a day, so new members are not being welcomed until tomorrow. This can mean a raid or people rejoining over and over. Details: https://holotablechaos.com/admin/index.html#alerts');
    end if;
    perform set_config('hc.welcome_run', 'stop', false);
    return 'capped';
  end if;

  v_mention := case when v_s.welcome_no_ping
                    then '**' || private.discord_plain(left(coalesce(v_scan ->> 'name', 'new member'), 80)) || '**'
                    else '<@' || (v_scan ->> 'id') || '>' end;
  v_payload := jsonb_build_object(
    'content', left(private.welcome_text(v_mention, v_s.welcome_second_line), 1990),
    'nonce', 'hc-w-' || left(md5((v_scan ->> 'id') || (v_scan ->> 'joined')), 19), 'enforce_nonce', true,
    'allowed_mentions', case when v_s.welcome_no_ping
                             then jsonb_build_object('parse', '[]'::jsonb)
                             else jsonb_build_object('parse', '[]'::jsonb, 'users', jsonb_build_array(v_scan ->> 'id')) end);

  for v_try in 1..3 loop                                   -- follow Discord's rate limit: wait as told (at most 5 s), then retry
    v_res := private.discord_call('POST', format('/channels/%s/messages', v_s.discord_welcome_channel_id), v_payload);
    v_code := coalesce((v_res ->> 'status')::integer, 0);
    exit when v_code <> 429;
    perform pg_sleep(least(greatest(coalesce((v_res #>> '{body,retry_after}')::numeric, 1), 0), 5));
  end loop;

  if v_code in (200, 201) then
    -- Its own statement, straight after the post. Everything committed so far stays.
    update private.site_settings
       set welcome_checkpoint = v_joined, welcome_fail_joined_at = null, welcome_fail_count = 0
     where id;
    perform private.welcome_count('sent');
    perform set_config('hc.welcome_run', (v_done + 1)::text, false);
    return 'sent';
  end if;

  perform set_config('hc.welcome_run', 'stop', false);
  if v_code = 429 then
    return 'limited';                                     -- still limited: not the member's fault, try next run
  end if;
  perform private.welcome_count('failed');
  if v_code in (401, 403, 404) then                        -- the bot can't post there: pause until "Check connection"
    v_reason := case when v_code = 401 then 'bad_token' else 'channel' end;
    update private.site_settings set welcome_paused = true, welcome_pause_reason = v_reason where id;
    perform private.notify_admins(case when v_reason = 'bad_token'
      then 'Discord welcome messages are paused: Discord did not accept the bot token. Fix it, then press Check connection: https://holotablechaos.com/admin/index.html#alerts'
      else 'Discord welcome messages are paused: the bot cannot post in the welcome channel (no access or wrong channel). Fix it, then press Check connection: https://holotablechaos.com/admin/index.html#alerts' end);
    return 'paused';
  end if;

  -- A failed post never moves the checkpoint. One attempt per run (5 minutes apart); the third failure skips this member.
  v_fails := case when v_s.welcome_fail_joined_at = v_joined then v_s.welcome_fail_count + 1 else 1 end;
  if v_fails >= 3 then
    update private.site_settings set welcome_checkpoint = v_joined, welcome_fail_joined_at = null, welcome_fail_count = 0 where id;
    perform private.welcome_count('skipped');
    perform private.notify_admins('Discord welcome messages: one new member could not be welcomed after 3 tries and was skipped. Details: https://holotablechaos.com/admin/index.html#alerts');
    perform set_config('hc.welcome_run', v_done::text, false);   -- the next new member can be tried in this same run
    return 'skipped';
  end if;
  update private.site_settings set welcome_fail_joined_at = v_joined, welcome_fail_count = v_fails where id;
  return 'retry';
end;
$$;

-- Every 5 minutes. Ten steps, each its own transaction (the COMMITs), so a crash repeats at most one welcome.
select cron.schedule('discord-welcome', '*/5 * * * *',
  'select set_config(''hc.welcome_run'', ''0'', false); ' || repeat('select private.welcome_step(); commit; ', 10));

-- ---------------------------------------------------------------------------
-- The owner's tools (Alerts tab). Owner only, audited, 5 an hour each. Nothing here returns an ID or a name.
-- ---------------------------------------------------------------------------
create function public.owner_welcome_overview() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_s private.site_settings%rowtype;
  v_from text := to_char((now() at time zone 'utc') - interval '6 days', 'YYYY-MM-DD');
begin
  perform private.require_owner();
  select * into v_s from private.site_settings where id;
  return jsonb_build_object(
    'configured', jsonb_build_object(
      'bot_token', exists (select 1 from vault.decrypted_secrets where name = 'discord_bot_token' and coalesce(decrypted_secret, '') <> ''),
      'server', v_s.discord_guild_id is not null,
      'channel', v_s.discord_welcome_channel_id is not null,
      'admin_role', v_s.discord_welcome_test_role_id is not null),
    'enabled', v_s.welcome_enabled,
    'paused', v_s.welcome_paused,
    'pause_reason', v_s.welcome_pause_reason,
    'second_line', v_s.welcome_second_line,
    'no_ping', v_s.welcome_no_ping,
    'since', v_s.welcome_checkpoint,
    'days7', jsonb_build_object(
      'sent', coalesce((select sum((t.value ->> 'sent')::integer) from jsonb_each(v_s.welcome_daily) t where t.key >= v_from), 0),
      'failed', coalesce((select sum((t.value ->> 'failed')::integer) from jsonb_each(v_s.welcome_daily) t where t.key >= v_from), 0),
      'skipped', coalesce((select sum((t.value ->> 'skipped')::integer) from jsonb_each(v_s.welcome_daily) t where t.key >= v_from), 0),
      'skipped_cap', coalesce((select sum((t.value ->> 'capped')::integer) from jsonb_each(v_s.welcome_daily) t where t.key >= v_from), 0)));
end;
$$;

-- Switch welcomes on or off. Turning on sets the checkpoint to now, so nobody already in the server is welcomed.
create function public.owner_set_welcome(p_on boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_enabled boolean;
begin
  perform private.require_owner();
  perform private.enforce_rate_limit('welcome_switch', 5, interval '1 hour');
  select welcome_enabled into v_enabled from private.site_settings where id for update;
  if p_on then
    if not private.welcome_configured() then
      return jsonb_build_object('result', 'not_set_up');
    end if;
    if v_enabled then
      return jsonb_build_object('result', 'already');    -- switching on again must not move the checkpoint
    end if;
    update private.site_settings
       set welcome_enabled = true, welcome_checkpoint = now(), welcome_paused = false, welcome_pause_reason = null,
           welcome_fail_joined_at = null, welcome_fail_count = 0
     where id;
    perform private.audit('welcome_switched_on', null);
    return jsonb_build_object('result', 'on');
  end if;
  update private.site_settings set welcome_enabled = false where id;
  perform private.audit('welcome_switched_off', null);
  return jsonb_build_object('result', 'off');
end;
$$;

-- A real, read-only look at Discord: lists one member, then reads the server's size and the welcome channel.
-- Result: ok, not_set_up, no_channel, no_intent, no_access, wrong_server, bad_token, too_many, channel or error.
-- Only "ok" clears a pause.
create function public.owner_check_welcome_connection() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_s private.site_settings%rowtype;
  v_res jsonb;
  v_code integer;
  v_result text;
begin
  perform private.require_owner();
  perform private.enforce_rate_limit('welcome_check', 5, interval '1 hour');
  select * into v_s from private.site_settings where id;
  if v_s.discord_guild_id is null or not exists (select 1 from vault.decrypted_secrets where name = 'discord_bot_token' and coalesce(decrypted_secret, '') <> '') then
    v_result := 'not_set_up';
  else
    v_res := private.discord_call('GET', format('/guilds/%s/members?limit=1', v_s.discord_guild_id));
    v_code := coalesce((v_res ->> 'status')::integer, 0);
    if v_code = 200 then
      v_res := private.discord_call('GET', format('/guilds/%s?with_counts=true', v_s.discord_guild_id));
      if coalesce((v_res #>> '{body,approximate_member_count}')::integer, 0) > 10000 then
        v_result := 'too_many';
      elsif v_s.discord_welcome_channel_id is null then
        v_result := 'no_channel';
      elsif coalesce((private.discord_call('GET', format('/channels/%s', v_s.discord_welcome_channel_id)) ->> 'status')::integer, 0) <> 200 then
        v_result := 'channel';
      else
        v_result := 'ok';
      end if;
    else
      v_result := coalesce(private.welcome_problem(v_s.discord_guild_id, v_code), 'error');
    end if;
  end if;
  if v_result = 'ok' then
    update private.site_settings set welcome_paused = false, welcome_pause_reason = null, welcome_fail_joined_at = null, welcome_fail_count = 0 where id;
  end if;
  perform private.audit('welcome_connection_checked', null, jsonb_build_object('result', v_result));
  return jsonb_build_object('result', v_result);
end;
$$;

-- A clearly labelled test welcome in the welcome channel. It pings ONLY the admin role (its ID is in the private
-- settings row); allowed_mentions lists exactly that role. If the role ID is not set it posts the same test with no ping
-- and says so. Does not touch the checkpoint, the counts or the daily cap. The page asks for a confirmation first.
create function public.owner_send_welcome_test() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_s private.site_settings%rowtype;
  v_role text;
  v_res jsonb;
  v_code integer;
begin
  perform private.require_owner();
  perform private.enforce_rate_limit('welcome_test', 3, interval '1 hour');
  select * into v_s from private.site_settings where id;
  if v_s.discord_welcome_channel_id is null or not exists (select 1 from vault.decrypted_secrets where name = 'discord_bot_token' and coalesce(decrypted_secret, '') <> '') then
    return jsonb_build_object('result', 'not_set_up');
  end if;
  v_role := v_s.discord_welcome_test_role_id;
  perform private.audit('welcome_test_sent', null, jsonb_build_object('pings_admin_role', v_role is not null));
  v_res := private.discord_call('POST', format('/channels/%s/messages', v_s.discord_welcome_channel_id), jsonb_build_object(
    'content', left('TEST (not a real member): ' || private.welcome_text(case when v_role is null then 'new member' else '<@&' || v_role || '>' end, v_s.welcome_second_line), 1990),
    'allowed_mentions', case when v_role is null then jsonb_build_object('parse', '[]'::jsonb)
                             else jsonb_build_object('parse', '[]'::jsonb, 'roles', jsonb_build_array(v_role)) end));
  v_code := coalesce((v_res ->> 'status')::integer, 0);
  return jsonb_build_object('result', case when v_code not in (200, 201) then 'error' when v_role is null then 'sent_no_ping' else 'sent' end);
end;
$$;

revoke execute on function public.owner_welcome_overview(), public.owner_set_welcome(boolean),
  public.owner_check_welcome_connection(), public.owner_send_welcome_test() from public, anon, authenticated;
grant execute on function public.owner_welcome_overview(), public.owner_set_welcome(boolean),
  public.owner_check_welcome_connection(), public.owner_send_welcome_test() to authenticated;
