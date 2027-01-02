-- Phase 5, Part A: Discord notifications for listeners.
--
-- ONE switch ("Discord notifications", public.notification_prefs.discord_notifications) covers the Episode Alerts
-- role (pinged for each new episode) and, from Part B, a DM when the person's roster review airs.
-- * The four old switches (episode_alerts, qotw_alerts, roster_aired_dm, weekly_digest) are dropped: nobody was
--   ever sent anything and the meaning changes, so everyone starts off. The switch is written only through
--   public.set_discord_notifications(), which also gives or removes the role.
-- * The bot token stays in Vault. The role and channel IDs live in the private settings row and are never in the
--   repository. Until the token and IDs are set every feature skips quietly and no request is made.
-- * The scheduled job only ADDS the role for people whose switch is on. The role is removed only when the person
--   turns the switch off, disconnects Discord, is banned, or the account is deleted.
-- * New episodes: the hourly sync (now every ten minutes) records each NEW episode as "pending" (only when it was
--   published in the last 7 days; every episode that already exists is marked done), and a per-minute job posts
--   one announcement per episode, once, with retries and backoff. A failure never blocks the episode sync.
-- * Logs keep only outcomes and HTTP status codes: never the token, a message or a response body.
-- * Tests replace private.discord_call() and private.http_head_status() with fakes: nothing here calls Discord
--   or the website during tests.

-- ---------------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------------
alter table private.site_settings
  add column discord_alert_role_id text check (discord_alert_role_id is null or discord_alert_role_id ~ '^[0-9]{17,20}$'),
  add column discord_announce_channel_id text check (discord_announce_channel_id is null or discord_announce_channel_id ~ '^[0-9]{17,20}$'),
  add column discord_completionist_channel_id text check (discord_completionist_channel_id is null or discord_completionist_channel_id ~ '^[0-9]{17,20}$');

-- The switch: one column; the four old ones go (this resets every old value to off).
alter table public.notification_prefs
  add column discord_notifications boolean not null default false,
  drop column episode_alerts,
  drop column qotw_alerts,
  drop column roster_aired_dm,
  drop column weekly_digest;
-- The switch changes only through set_discord_notifications(), so the role always follows it.
revoke insert, update, delete on public.notification_prefs from authenticated;

-- Per-person state: where the role stands, and whether the one-time announcement notice was seen.
create table private.discord_notify_state (
  user_id uuid primary key references auth.users (id) on delete cascade,
  role_status text check (role_status in ('queued', 'done', 'not_in_server', 'error', 'remove_pending')),
  role_updated_at timestamptz,
  notice_seen_at timestamptz
);
alter table private.discord_notify_state enable row level security;
revoke all on private.discord_notify_state from public, anon, authenticated;

-- What happened, for counts and the person's own export. Outcomes only: never text, tokens or bodies.
create table private.discord_notify_log (
  id bigserial primary key,
  kind text not null check (kind in ('role_add', 'role_remove', 'episode', 'completionist', 'roster_dm', 'test')),
  outcome text not null check (outcome in ('done', 'not_in_server', 'error', 'skipped')),
  user_id uuid references auth.users (id) on delete cascade,
  http_status integer,
  created_at timestamptz not null default now()
);
create index discord_notify_log_user on private.discord_notify_log (user_id, created_at desc);
create index discord_notify_log_recent on private.discord_notify_log (created_at desc);
alter table private.discord_notify_log enable row level security;
revoke all on private.discord_notify_log from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- The two places that reach outside. Tests replace both.
-- ---------------------------------------------------------------------------
-- Calls the Discord API with the bot token from Vault. Returns {"status": <http status, 0 if it failed>, "body": <json or null>}.
create function private.discord_call(p_method text, p_path text, p_body jsonb default null) returns jsonb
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
    v_body := case when v_res.content like '{%' then v_res.content::jsonb end;
  exception when others then
    v_body := null;
  end;
  return jsonb_build_object('status', coalesce(v_res.status, 0), 'body', v_body);
exception when others then
  return jsonb_build_object('status', 0);  -- never let Discord being down break anything else
end;
$$;

-- HEAD request to a public page of the site. Returns the HTTP status (0 if it failed).
create function private.http_head_status(p_url text) returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_status integer;
begin
  if p_url !~ '^https://holotablechaos\.com/' then
    return 0;
  end if;
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '8000');
  select status into v_status from extensions.http(('HEAD', p_url, array[]::extensions.http_header[], null, null)::extensions.http_request);
  return coalesce(v_status, 0);
exception when others then
  return 0;
end;
$$;

-- Notifications are switched on when the bot token, the server, the Episode Alerts role and the announcements channel are set.
create function private.notifications_configured() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.site_settings
                  where id and discord_guild_id is not null and discord_alert_role_id is not null and discord_announce_channel_id is not null)
     and exists (select 1 from vault.decrypted_secrets where name = 'discord_bot_token' and coalesce(decrypted_secret, '') <> '');
$$;

-- ---------------------------------------------------------------------------
-- The Episode Alerts role
-- ---------------------------------------------------------------------------
-- Add or remove the role for one person. Returns 'not_set_up', 'no_discord', 'done', 'not_in_server' or 'error'.
-- Removing treats "not in the server" as done (there is nothing to remove); a failed removal is retried by the job.
create function private.discord_set_alert_role(p_user uuid, p_add boolean, p_discord_id text default null) returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_settings record;
  v_discord text := p_discord_id;
  v_status integer;
  v_outcome text;
begin
  if not private.notifications_configured() then
    return 'not_set_up';
  end if;
  if v_discord is null then
    select provider_id into v_discord from auth.identities where user_id = p_user and provider = 'discord' limit 1;
  end if;
  if v_discord is null or v_discord !~ '^[0-9]{17,20}$' then
    return 'no_discord';
  end if;
  select discord_guild_id, discord_alert_role_id into v_settings from private.site_settings where id;
  v_status := coalesce((private.discord_call(case when p_add then 'PUT' else 'DELETE' end,
    format('/guilds/%s/members/%s/roles/%s', v_settings.discord_guild_id, v_discord, v_settings.discord_alert_role_id)) ->> 'status')::integer, 0);
  v_outcome := case when v_status in (200, 204) then 'done' when v_status = 404 then 'not_in_server' else 'error' end;
  insert into private.discord_notify_log (kind, outcome, user_id, http_status)
  values (case when p_add then 'role_add' else 'role_remove' end, v_outcome, p_user, nullif(v_status, 0));
  if p_add then
    insert into private.discord_notify_state (user_id, role_status, role_updated_at) values (p_user, v_outcome, now())
    on conflict (user_id) do update set role_status = excluded.role_status, role_updated_at = now();
  else
    if v_outcome = 'not_in_server' then
      v_outcome := 'done';
    end if;
    insert into private.discord_notify_state (user_id, role_status, role_updated_at)
    values (p_user, case when v_outcome = 'done' then null else 'remove_pending' end, now())
    on conflict (user_id) do update set role_status = excluded.role_status, role_updated_at = now();
  end if;
  return v_outcome;
end;
$$;

-- Every minute: gives the role to people whose switch is ON and who don't have it yet (switch saved before Discord
-- was connected, a failed attempt, a daily refresh), and finishes removals that failed. It never removes a role just
-- because a switch is off or has no record: the role may have been given by hand in Discord.
create function private.discord_alert_role_tick() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
  v_count integer := 0;
begin
  if not private.notifications_configured() then
    return 0;
  end if;
  for v_row in
    select p.user_id, i.provider_id
      from public.notification_prefs p
      join auth.users u on u.id = p.user_id and u.deleted_at is null
      join lateral (select provider_id from auth.identities where user_id = p.user_id and provider = 'discord' limit 1) i on true
      left join private.discord_notify_state s on s.user_id = p.user_id
     where p.discord_notifications and not private.is_banned_user(p.user_id)
       and (s.role_status is null or s.role_status = 'queued'
            or (s.role_status = 'done' and s.role_updated_at < now() - interval '1 day')
            or (s.role_status in ('not_in_server', 'error') and s.role_updated_at < now() - interval '1 hour'))
     order by s.role_updated_at nulls first
     limit 20
  loop
    begin
      perform private.discord_set_alert_role(v_row.user_id, true, v_row.provider_id);
    exception when others then
      null;
    end;
    v_count := v_count + 1;
  end loop;
  for v_row in
    select s.user_id from private.discord_notify_state s
     where s.role_status = 'remove_pending' and s.role_updated_at < now() - interval '5 minutes'
     order by s.role_updated_at limit 10
  loop
    begin
      perform private.discord_set_alert_role(v_row.user_id, false);
    exception when others then
      null;
    end;
  end loop;
  delete from private.discord_notify_log where created_at < now() - interval '90 days';
  return v_count;
end;
$$;
select cron.schedule('discord-alert-role', '* * * * *', 'select private.discord_alert_role_tick()');

-- Disconnecting Discord removes both roles (quietly; does nothing until set up).
create or replace function private.after_discord_identity_removed() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if old.provider = 'discord' then
    begin
      perform private.discord_set_role(old.user_id, false, old.provider_id);
    exception when others then
      null;
    end;
    begin
      perform private.discord_set_alert_role(old.user_id, false, old.provider_id);
    exception when others then
      null;
    end;
    -- Discord is gone, so nothing is left to retry.
    update private.discord_notify_state set role_status = null where user_id = old.user_id and role_status = 'remove_pending';
  end if;
  return null;
end;
$$;

-- A ban removes the Episode Alerts role (it comes back by itself if the ban ends and the switch is still on).
create function private.after_ban_remove_alert_role() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  begin
    perform private.discord_set_alert_role(new.user_id, false);
  exception when others then
    null;
  end;
  return null;
end;
$$;
create trigger discord_alert_role_on_ban after insert on public.bans
  for each row execute function private.after_ban_remove_alert_role();

-- Account deletion removes the role first (the identity is gone afterwards).
create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  if exists (select 1 from public.user_roles where user_id = v_uid and role = 'owner') then
    raise exception 'The owner account cannot be deleted from the site. Transfer ownership first.'
      using errcode = 'P0001', hint = 'owner_cannot_delete';
  end if;
  insert into public.audit_log (actor_id, action, target_id) values (null, 'account_deleted', v_uid);
  begin
    perform private.discord_set_role(v_uid, false);
  exception when others then
    null;  -- Discord being unavailable never blocks deleting an account
  end;
  begin
    perform private.discord_set_alert_role(v_uid, false);
  exception when others then
    null;
  end;
  perform private.remove_comments_of(v_uid);
  delete from private.rate_limit_hits where user_id = v_uid;
  delete from auth.users where id = v_uid;  -- cascades to profile, switches, role state, notice flag, ban, likes, reports
end;
$$;

-- ---------------------------------------------------------------------------
-- What the account page calls
-- ---------------------------------------------------------------------------
create function public.discord_notify_status() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
  v_configured boolean := private.notifications_configured();
begin
  return jsonb_build_object(
    'configured', v_configured,
    'enabled', coalesce((select p.discord_notifications from public.notification_prefs p where p.user_id = v_uid), false),
    'has_discord', exists (select 1 from auth.identities where user_id = v_uid and provider = 'discord'),
    'role_status', (select s.role_status from private.discord_notify_state s where s.user_id = v_uid),
    -- The one-time announcement notice: only once the feature is set up, never for banned accounts, until seen.
    'notice_due', v_configured and not private.is_banned_user(v_uid)
                  and not exists (select 1 from private.discord_notify_state s where s.user_id = v_uid and s.notice_seen_at is not null));
end;
$$;

create function public.mark_discord_notice_seen() returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  insert into private.discord_notify_state (user_id, notice_seen_at) values (v_uid, now())
  on conflict (user_id) do update set notice_seen_at = coalesce(private.discord_notify_state.notice_seen_at, now());
end;
$$;

-- Turn the switch on or off and sync the role. Always saves the switch. Returns {"result": ..., "enabled": ...} where
-- result is done, not_in_server, no_discord, not_set_up or error. Changing the switch also counts as seeing the notice.
create function public.set_discord_notifications(p_on boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
  v_result text;
begin
  if p_on is null then
    raise exception 'Choose on or off.';
  end if;
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  perform private.enforce_rate_limit('discord_notify', 10, interval '1 hour');
  insert into public.notification_prefs (user_id, discord_notifications) values (v_uid, p_on)
  on conflict (user_id) do update set discord_notifications = excluded.discord_notifications;
  insert into private.discord_notify_state (user_id, notice_seen_at) values (v_uid, now())
  on conflict (user_id) do update set notice_seen_at = coalesce(private.discord_notify_state.notice_seen_at, now());
  if not private.notifications_configured() then
    v_result := case when p_on then 'not_set_up' else 'done' end;
  else
    v_result := private.discord_set_alert_role(v_uid, p_on);
    if v_result = 'no_discord' and not p_on then
      v_result := 'done';  -- nothing to remove
    end if;
  end if;
  return jsonb_build_object('result', v_result, 'enabled', p_on);
end;
$$;

-- ---------------------------------------------------------------------------
-- New episode announcements
-- ---------------------------------------------------------------------------
create table private.episode_announcements (
  number integer primary key check (number between 1 and 9999),
  summary text not null default '' check (char_length(summary) <= 300),
  has_question boolean not null default false,
  status text not null default 'pending' check (status in ('pending', 'sent', 'skipped', 'failed')),
  attempts integer not null default 0,
  first_seen_at timestamptz not null default now(),
  next_attempt_at timestamptz not null default now(),
  sent_at timestamptz
);
alter table private.episode_announcements enable row level security;
revoke all on private.episode_announcements from public, anon, authenticated;

-- First run: every episode that already exists counts as announced.
insert into private.episode_announcements (number, status) select number, 'skipped' from public.episodes;

-- The episode list now also carries each episode's plain-text summary and whether it has a Question of the Week.
-- A NEW episode published in the last 7 days is queued for announcement; any other new episode is marked done.
create or replace function private.episodes_apply(p_feed jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item jsonb;
  v_count integer := 0;
  v_number integer;
  v_published timestamptz;
begin
  if jsonb_typeof(p_feed -> 'episodes') <> 'array' or jsonb_array_length(p_feed -> 'episodes') > 5000 then
    raise exception 'The episode list is not in the expected format.';
  end if;
  for v_item in select * from jsonb_array_elements(p_feed -> 'episodes') loop
    continue when (v_item ->> 'number') !~ '^[0-9]{1,4}$' or (v_item ->> 'number')::integer < 1;
    continue when exists (
      select 1 from private.retired_episodes r
       where r.number = (v_item ->> 'number')::integer and r.title = left(v_item ->> 'title', 300));
    v_number := (v_item ->> 'number')::integer;
    v_published := case when (v_item ->> 'published_at') ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}' then (v_item ->> 'published_at')::timestamptz end;
    insert into public.episodes as e (number, title, published_at, duration_seconds, updated_at)
    values (v_number, left(v_item ->> 'title', 300), v_published,
            case when (v_item ->> 'duration_seconds') ~ '^[0-9]{1,5}$' and (v_item ->> 'duration_seconds')::integer between 1 and 86400
                 then (v_item ->> 'duration_seconds')::integer end,
            now())
    on conflict (number) do update
      set title = excluded.title, published_at = excluded.published_at,
          duration_seconds = coalesce(excluded.duration_seconds, e.duration_seconds), updated_at = now()
      where (e.title, e.published_at, e.duration_seconds)
            is distinct from (excluded.title, excluded.published_at, coalesce(excluded.duration_seconds, e.duration_seconds));
    -- Announcements never stop the sync: a problem here is swallowed.
    begin
      insert into private.episode_announcements as a (number, summary, has_question, status)
      values (v_number, left(regexp_replace(coalesce(v_item ->> 'summary', ''), '[@<>]', '', 'g'), 300),
              coalesce(v_item ->> 'has_question', '') = 'true',
              case when v_published is not null and v_published > now() - interval '7 days' then 'pending' else 'skipped' end)
      on conflict (number) do update
        set summary = excluded.summary, has_question = excluded.has_question
      where a.status = 'pending' and (a.summary, a.has_question) is distinct from (excluded.summary, excluded.has_question);
    exception when others then
      raise warning 'Episode announcement not queued: %', sqlerrm;
    end;
    v_count := v_count + 1;
  end loop;
  return jsonb_build_object('episodes', v_count);
end;
$$;

-- The announcement text. Level 0 is everything; level 1 drops the summary; level 2 also shortens the title and question.
-- Only the Episode Alerts role can be pinged (see allowed_mentions where it is posted); every piece of text is escaped.
create function private.episode_announcement_text(p_role text, p_number integer, p_title text, p_summary text,
                                                  p_question text, p_topics integer, p_level integer default 0) returns text
language plpgsql immutable set search_path = '' as $$
declare
  v_title text := private.discord_plain(case when p_level >= 2 then left(p_title, 100) else p_title end);
  v_question text := private.discord_plain(case when p_level >= 2 then left(p_question, 150) else p_question end);
  v_week text := '';
begin
  if p_question is not null then
    v_week := v_week || E'\nQuestion of the Week: ' || v_question || ' https://holotablechaos.com/community/question-of-the-week';
  end if;
  if p_topics > 0 then
    v_week := v_week || E'\n' || case when p_topics = 1 then '1 topic is open' else p_topics || ' topics are open' end
              || ' for voting: https://holotablechaos.com/community/#topic-voting';
  end if;
  return '<@&' || p_role || E'>\nNew episode: Episode ' || p_number || ', "' || v_title || '"'
         || case when p_level = 0 and coalesce(p_summary, '') <> '' then E'\n\n' || private.discord_plain(p_summary) else '' end
         || E'\n\nListen: https://holotablechaos.com/podcast/episodes/episode-' || p_number
         || case when v_week <> '' then E'\n\nThis week:' || v_week else '' end;
end;
$$;

-- Builds and posts one episode's announcement. Returns sent, retry, wait, failed, skipped, already or not_set_up.
-- p_force (the owner's "Announce now") ignores the schedule, the question wait and the 7-day rule.
create function private.announce_episode(p_number integer, p_force boolean default false) returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_a private.episode_announcements%rowtype;
  v_e public.episodes%rowtype;
  v_set record;
  v_link text := 'https://holotablechaos.com/podcast/episodes/episode-' || p_number;
  v_question text;
  v_topics integer;
  v_msg text;
  v_level integer;
  v_status integer;
begin
  if not private.notifications_configured() then
    return 'not_set_up';
  end if;
  select * into v_a from private.episode_announcements where number = p_number for update skip locked;
  if not found then
    return 'skipped';
  end if;
  if v_a.status = 'sent' then
    return 'already';
  end if;
  if v_a.status not in ('pending', 'failed') or (v_a.status = 'failed' and not p_force) then
    return 'skipped';
  end if;
  if not p_force and v_a.next_attempt_at > now() then
    return 'wait';
  end if;
  select * into v_e from public.episodes where number = p_number;
  if not found or (not p_force and (v_e.published_at is null or v_e.published_at < now() - interval '7 days')) then
    update private.episode_announcements set status = 'skipped' where number = p_number;
    return 'skipped';
  end if;
  select discord_alert_role_id as role_id, discord_announce_channel_id as channel_id into v_set from private.site_settings where id;

  -- The link must answer 200 before anything is posted.
  if private.http_head_status(v_link) <> 200 then
    update private.episode_announcements
       set attempts = attempts + 1, next_attempt_at = now() + make_interval(mins => least((attempts + 1) * 10, 60)),
           status = case when attempts + 1 >= 24 then 'failed' else 'pending' end
     where number = p_number;
    return case when v_a.attempts + 1 >= 24 then 'failed' else 'retry' end;
  end if;

  -- This episode's own question, from what the site publishes. Never another week's.
  if v_a.has_question then
    select q.question into v_question from public.qotw_questions q where q.episode = p_number;
    if v_question is null and not p_force and v_a.first_seen_at > now() - interval '2 hours' then
      update private.episode_announcements set next_attempt_at = now() + interval '10 minutes' where number = p_number;
      return 'wait';
    end if;
  end if;
  select count(*) into v_topics from public.topics where status = 'open';

  -- Escaped text can be longer than it looks, so shrink the optional parts until it is safely under Discord's 2000 limit.
  for v_level in 0..2 loop
    v_msg := private.episode_announcement_text(v_set.role_id, p_number, v_e.title, v_a.summary, v_question, v_topics, v_level);
    exit when char_length(v_msg) <= 1900;
  end loop;

  v_status := coalesce((private.discord_call('POST', format('/channels/%s/messages', v_set.channel_id), jsonb_build_object(
    'content', left(v_msg, 1990), 'nonce', 'hc-episode-' || p_number, 'enforce_nonce', true,
    'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb, 'roles', jsonb_build_array(v_set.role_id)))) ->> 'status')::integer, 0);
  if v_status in (200, 201) then
    update private.episode_announcements set status = 'sent', sent_at = now(), attempts = attempts + 1 where number = p_number;
    insert into private.discord_notify_log (kind, outcome, http_status) values ('episode', 'done', v_status);
    return 'sent';
  end if;
  update private.episode_announcements
     set attempts = attempts + 1, next_attempt_at = now() + make_interval(mins => least((attempts + 1) * 5, 60)),
         status = case when attempts + 1 >= 12 then 'failed' else 'pending' end
   where number = p_number;
  insert into private.discord_notify_log (kind, outcome, http_status) values ('episode', 'error', nullif(v_status, 0));
  return case when v_a.attempts + 1 >= 12 then 'failed' else 'retry' end;
end;
$$;

-- Every minute: post the announcements that are due. A problem with one never stops the others or the episode sync.
create function private.episode_announce_tick() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
  v_count integer := 0;
begin
  if not private.notifications_configured() then
    return 0;
  end if;
  for v_row in select number from private.episode_announcements where status = 'pending' and next_attempt_at <= now() order by number limit 3 loop
    begin
      if private.announce_episode(v_row.number) = 'sent' then
        v_count := v_count + 1;
      end if;
    exception when others then
      null;
    end;
  end loop;
  return v_count;
end;
$$;
select cron.schedule('episode-announce', '* * * * *', 'select private.episode_announce_tick()');

-- A new episode reaches the database sooner: the episode and question lists are read every ten minutes (they were hourly).
select cron.schedule('qotw-sync', '*/10 * * * *', 'select private.qotw_sync_tick()');
select cron.schedule('episodes-sync', '5-55/10 * * * *', 'select private.episodes_sync_tick()');

revoke execute on all functions in schema private from public, anon, authenticated;
revoke all on function public.discord_notify_status(), public.mark_discord_notice_seen(), public.set_discord_notifications(boolean)
  from public, anon, authenticated;
grant execute on function public.discord_notify_status(), public.mark_discord_notice_seen(), public.set_discord_notifications(boolean) to authenticated;

-- ---------------------------------------------------------------------------
-- Exports (latest versions, with the new data added)
-- ---------------------------------------------------------------------------
create or replace function public.export_my_data()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  return jsonb_build_object(
    'exported_at', now(),
    'account', (select jsonb_build_object('id', u.id, 'email', u.email, 'created_at', u.created_at, 'last_sign_in_at', u.last_sign_in_at)
                  from auth.users u where u.id = v_uid),
    'sign_in_methods', coalesce((select jsonb_agg(jsonb_build_object('provider', i.provider, 'email', i.identity_data ->> 'email',
                                       'linked_at', i.created_at) order by i.created_at) from auth.identities i where i.user_id = v_uid), '[]'::jsonb),
    'profile', (select to_jsonb(p) - 'display_name_key' from public.profiles p where p.id = v_uid),
    'notification_switches', (select to_jsonb(n) from public.notification_prefs n where n.user_id = v_uid),
    'role', (select r.role from public.user_roles r where r.user_id = v_uid),
    'reserved_name_exception', exists (select 1 from private.name_exceptions e where e.user_id = v_uid),
    'ban', (select to_jsonb(b) - 'banned_by' from public.bans b where b.user_id = v_uid),
    'qotw_answers', coalesce((select jsonb_agg(jsonb_build_object('episode', a.episode, 'answer', a.body, 'created_at', a.created_at,
                                     'updated_at', a.updated_at, 'featured', a.featured_at is not null) order by a.episode)
                                from public.qotw_answers a where a.user_id = v_uid), '[]'::jsonb),
    'qotw_votes', coalesce((select jsonb_agg(jsonb_build_object('answer_id', v.answer_id, 'created_at', v.created_at))
                              from public.qotw_answer_votes v where v.user_id = v_uid), '[]'::jsonb),
    'roster_requests', coalesce((select jsonb_agg(to_jsonb(r) - 'user_id' order by r.created_at)
                                   from public.roster_requests r where r.user_id = v_uid), '[]'::jsonb),
    'feedback', coalesce((select jsonb_agg(to_jsonb(f) - 'user_id' order by f.created_at)
                            from public.feedback f where f.user_id = v_uid), '[]'::jsonb),
    'playback_progress', coalesce((select jsonb_agg(to_jsonb(p) - 'user_id' order by p.episode)
                                     from public.episode_progress p where p.user_id = v_uid), '[]'::jsonb),
    'favorites', coalesce((select jsonb_agg(jsonb_build_object('episode', l.episode, 'added_at', l.created_at) order by l.created_at)
                             from public.episode_lists l where l.user_id = v_uid and l.list = 'favorite'), '[]'::jsonb),
    'listened', coalesce((select jsonb_agg(jsonb_build_object('episode', l.episode, 'marked_at', l.created_at, 'automatic', l.auto) order by l.created_at)
                            from public.episode_lists l where l.user_id = v_uid and l.list = 'listened'), '[]'::jsonb),
    'listen_later', coalesce((select jsonb_agg(jsonb_build_object('episode', l.episode, 'added_at', l.created_at) order by l.created_at)
                                from public.episode_lists l where l.user_id = v_uid and l.list = 'later'), '[]'::jsonb),
    'listening_activity', jsonb_build_object(
      'episodes', coalesce((select jsonb_agg(to_jsonb(l) - 'user_id' order by l.episode) from private.listening_episodes l where l.user_id = v_uid), '[]'::jsonb),
      'devices', coalesce((select jsonb_agg(to_jsonb(d) - 'user_id' order by d.episode, d.first_played_at) from private.listening_devices d where d.user_id = v_uid), '[]'::jsonb)),
    'comments', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'episode', c.episode, 'reply_to_comment', c.parent_id,
                                   'comment', c.body, 'created_at', c.created_at, 'edited_at', c.edited_at,
                                   'hidden_by_moderator', c.hidden_at is not null) order by c.created_at)
                            from public.comments c where c.user_id = v_uid), '[]'::jsonb),
    'comment_likes', coalesce((select jsonb_agg(jsonb_build_object('comment_id', l.comment_id, 'created_at', l.created_at) order by l.created_at)
                                 from public.comment_likes l where l.user_id = v_uid), '[]'::jsonb),
    'comment_reports', coalesce((select jsonb_agg(jsonb_build_object('comment_id', r.comment_id, 'reason', r.reason, 'status', r.status,
                                     'created_at', r.created_at) order by r.created_at)
                                   from public.comment_reports r where r.reporter_id = v_uid), '[]'::jsonb),
    'badges', coalesce((select jsonb_agg(jsonb_build_object('badge', c.name, 'earned_at', e.earned_at) order by c.sort)
                          from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                         where e.user_id = v_uid and c.kind = 'badge'), '[]'::jsonb),
    'milestones', coalesce((select jsonb_agg(jsonb_build_object('milestone', c.name, 'earned_at', e.earned_at) order by c.sort)
                              from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                             where e.user_id = v_uid and c.kind = 'milestone'), '[]'::jsonb),
    'display_settings', (select to_jsonb(s) - 'user_id' from public.member_settings s where s.user_id = v_uid),
    'featured_badge', (select jsonb_build_object('choice', coalesce(c.name, 'No featured badge'), 'updated_at', f.updated_at)
                         from private.featured_badges f left join private.badge_catalog c on c.key = f.badge_key where f.user_id = v_uid),
    'topic_votes', coalesce((select jsonb_agg(jsonb_build_object('topic', t.title, 'topic_status', t.status, 'voted_at', v.created_at) order by v.created_at)
                               from public.topic_votes v join public.topics t on t.id = v.topic_id where v.user_id = v_uid), '[]'::jsonb),
    'discord_role_syncs', coalesce((select jsonb_agg(jsonb_build_object('action', s.action, 'outcome', s.outcome, 'at', s.created_at) order by s.created_at)
                                      from private.discord_role_syncs s where s.user_id = v_uid), '[]'::jsonb),
    'discord_role_state', (select jsonb_build_object('status', s.status, 'queued_at', s.queued_at, 'updated_at', s.updated_at)
                             from private.discord_role_state s where s.user_id = v_uid),
    'discord_notification_state', (select jsonb_build_object('role_status', s.role_status, 'role_updated_at', s.role_updated_at,
                                           'announcement_notice_seen', s.notice_seen_at is not null, 'announcement_notice_seen_at', s.notice_seen_at)
                                     from private.discord_notify_state s where s.user_id = v_uid),
    'discord_notification_log', coalesce((select jsonb_agg(jsonb_build_object('kind', l.kind, 'outcome', l.outcome, 'at', l.created_at) order by l.created_at)
                                            from private.discord_notify_log l where l.user_id = v_uid), '[]'::jsonb),
    'audit_entries_about_you', coalesce((select jsonb_agg(jsonb_build_object('at', a.created_at, 'action', a.action) order by a.created_at)
                                           from public.audit_log a where a.target_id = v_uid or a.actor_id = v_uid), '[]'::jsonb)
  );
end;
$$;

create or replace function public.admin_export_everything()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_result jsonb;
begin
  perform private.require_owner();
  v_result := jsonb_build_object(
    'exported_at', now(),
    'note', 'Everything the site stores, except the moderation lists, which are never exported.',
    'accounts', coalesce((select jsonb_agg(jsonb_build_object('id', u.id, 'email', u.email, 'created_at', u.created_at,
        'last_sign_in_at', u.last_sign_in_at,
        'sign_in_methods', (select coalesce(jsonb_agg(i.provider order by i.provider), '[]'::jsonb) from auth.identities i where i.user_id = u.id))
        order by u.created_at) from auth.users u where u.deleted_at is null), '[]'::jsonb),
    'profiles', coalesce((select jsonb_agg(to_jsonb(p) - 'display_name_key') from public.profiles p), '[]'::jsonb),
    'notification_switches', coalesce((select jsonb_agg(to_jsonb(n)) from public.notification_prefs n), '[]'::jsonb),
    'roles', coalesce((select jsonb_agg(to_jsonb(r)) from public.user_roles r), '[]'::jsonb),
    'bans', coalesce((select jsonb_agg(to_jsonb(b)) from public.bans b), '[]'::jsonb),
    'admin_invites', coalesce((select jsonb_agg(to_jsonb(i)) from public.admin_invites i), '[]'::jsonb),
    'reserved_name_exceptions', coalesce((select jsonb_agg(jsonb_build_object('user_id', e.user_id, 'note', e.note, 'created_at', e.created_at))
        from private.name_exceptions e), '[]'::jsonb),
    'qotw_questions', coalesce((select jsonb_agg(to_jsonb(q) order by q.episode) from public.qotw_questions q), '[]'::jsonb),
    'qotw_answers', coalesce((select jsonb_agg(to_jsonb(a) order by a.episode, a.created_at) from public.qotw_answers a), '[]'::jsonb),
    'qotw_votes', coalesce((select jsonb_agg(to_jsonb(v)) from public.qotw_answer_votes v), '[]'::jsonb),
    'roster_requests', coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at) from public.roster_requests r), '[]'::jsonb),
    'feedback', coalesce((select jsonb_agg(to_jsonb(f) order by f.created_at) from public.feedback f), '[]'::jsonb),
    'playback_progress', coalesce((select jsonb_agg(to_jsonb(p) order by p.user_id, p.episode) from public.episode_progress p), '[]'::jsonb),
    'episode_lists', coalesce((select jsonb_agg(to_jsonb(l) order by l.user_id, l.list, l.created_at) from public.episode_lists l), '[]'::jsonb),
    'listening_episodes', coalesce((select jsonb_agg(to_jsonb(l) order by l.user_id, l.episode) from private.listening_episodes l), '[]'::jsonb),
    'listening_devices', coalesce((select jsonb_agg(to_jsonb(d) order by d.user_id, d.episode) from private.listening_devices d), '[]'::jsonb),
    'comments', coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at) from public.comments c), '[]'::jsonb),
    'comment_likes', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.comment_likes l), '[]'::jsonb),
    'comment_reports', coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at) from public.comment_reports r), '[]'::jsonb),
    'earned_badges', coalesce((select jsonb_agg(to_jsonb(e) order by e.user_id, e.earned_at) from private.earned_badges e), '[]'::jsonb),
    'completionist_events', coalesce((select jsonb_agg(to_jsonb(c)) from private.completionist_events c), '[]'::jsonb),
    'member_settings', coalesce((select jsonb_agg(to_jsonb(s)) from public.member_settings s), '[]'::jsonb),
    'featured_badges', coalesce((select jsonb_agg(to_jsonb(f) order by f.updated_at) from private.featured_badges f), '[]'::jsonb),
    'site_settings', (select to_jsonb(s) from private.site_settings s where s.id),
    'topics', coalesce((select jsonb_agg(to_jsonb(t) order by t.created_at) from public.topics t), '[]'::jsonb),
    'topic_votes', coalesce((select jsonb_agg(to_jsonb(v) order by v.created_at) from public.topic_votes v), '[]'::jsonb),
    'discord_role_syncs', coalesce((select jsonb_agg(to_jsonb(s) order by s.created_at) from private.discord_role_syncs s), '[]'::jsonb),
    'discord_role_state', coalesce((select jsonb_agg(to_jsonb(s) order by s.updated_at) from private.discord_role_state s), '[]'::jsonb),
    'discord_notify_state', coalesce((select jsonb_agg(to_jsonb(s) order by s.user_id) from private.discord_notify_state s), '[]'::jsonb),
    'discord_notify_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.id) from private.discord_notify_log l), '[]'::jsonb),
    'episode_announcements', coalesce((select jsonb_agg(to_jsonb(x) order by x.number) from private.episode_announcements x), '[]'::jsonb),
    'audit_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.audit_log l), '[]'::jsonb));
  perform private.audit('everything_exported', null);
  return jsonb_strip_nulls(v_result);
end;
$$;
