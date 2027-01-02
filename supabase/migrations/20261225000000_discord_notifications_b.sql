-- Discord notifications, Part B: roster review "aired" notices (a direct message and a one-time banner), the
-- Completionist announcement, and the owner's Alerts tools. Builds on 20261224000000 (Part A).
--
-- Everything that reaches Discord goes through private.discord_call() (tests replace it with a fake). No role or channel
-- IDs are in this file: they live in private.site_settings. Nothing here stores request text or message bodies.

-- ---------------------------------------------------------------------------
-- 1. Roster review notices: one row per request that airs
-- ---------------------------------------------------------------------------
create table private.roster_aired_notices (
  request_id uuid primary key references public.roster_requests (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  dismissed_at timestamptz,                       -- the banner, dismissed for this request
  dm_status text not null default 'pending'
    check (dm_status in ('pending', 'sent', 'off', 'no_discord', 'not_in_server', 'dms_closed', 'not_set_up', 'banned', 'error', 'earlier')),
  dm_attempts integer not null default 0,
  dm_next_at timestamptz not null default now(),
  dm_updated_at timestamptz
);
create index roster_aired_notices_user on private.roster_aired_notices (user_id, created_at desc);
alter table private.roster_aired_notices enable row level security;
revoke all on private.roster_aired_notices from public, anon, authenticated;

-- Requests that already aired before this existed never send a message or show a banner.
insert into private.roster_aired_notices (request_id, user_id, dismissed_at, dm_status, dm_updated_at)
select r.id, r.user_id, now(), 'earlier', now() from public.roster_requests r where r.status = 'aired'
on conflict (request_id) do nothing;

-- Called when an admin sets a request to "aired". The first time only: re-marking it never sends again.
create function private.roster_aired_record(p_request uuid, p_user uuid) returns void
language sql security definer set search_path = '' as $$
  insert into private.roster_aired_notices (request_id, user_id) values (p_request, p_user)
  on conflict (request_id) do nothing;
$$;

-- Same function as before with one addition: a notice is recorded when the status becomes "aired". A problem in
-- the notice never blocks the admin's change. The message itself is sent by a job within a minute.
create or replace function public.admin_set_roster_status(p_request uuid, p_status text, p_aired_episode integer default null)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_old text;
  v_user uuid;
begin
  perform private.require_admin();
  if p_status not in ('received', 'queued', 'reviewed', 'aired', 'declined', 'closed') then
    raise exception 'Unknown status.';
  end if;
  if p_status = 'aired' and (p_aired_episode is null or p_aired_episode < 1) then
    raise exception 'Enter the episode number the review aired in.';
  end if;
  select status, user_id into v_old, v_user from public.roster_requests where id = p_request;
  if v_old is null then
    raise exception 'No request with that id.';
  end if;
  perform set_config('app.roster_admin_change', 'on', true);
  update public.roster_requests
     set status = p_status, aired_episode = case when p_status = 'aired' then p_aired_episode end
   where id = p_request;
  perform set_config('app.roster_admin_change', 'off', true);
  perform private.audit('roster_status_changed', v_user,
    jsonb_build_object('request_id', p_request, 'from', v_old, 'to', p_status, 'aired_episode', p_aired_episode));
  if p_status = 'aired' then
    begin
      perform private.roster_aired_record(p_request, v_user);
    exception when others then
      raise warning 'roster notice not recorded';
    end;
  end if;
end;
$$;
revoke execute on function public.admin_set_roster_status(uuid, text, integer) from public, anon, authenticated;
grant execute on function public.admin_set_roster_status(uuid, text, integer) to authenticated;

-- Sends (or decides not to send) one direct message. Returns the new dm_status, or 'retry' / 'skipped'.
create function private.roster_dm_send(p_request uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_n private.roster_aired_notices%rowtype;
  v_episode integer;
  v_title text;
  v_discord text;
  v_guild text;
  v_dm jsonb;
  v_channel text;
  v_res jsonb;
  v_status integer;
  v_text text;
  v_final text;
begin
  select * into v_n from private.roster_aired_notices where request_id = p_request and dm_status = 'pending' for update skip locked;
  if not found then
    return 'skipped';
  end if;
  if private.is_banned_user(v_n.user_id) or not exists (select 1 from auth.users u where u.id = v_n.user_id and u.deleted_at is null) then
    v_final := 'banned';
  elsif not private.notifications_configured() then
    v_final := 'not_set_up';
  elsif not coalesce((select p.discord_notifications from public.notification_prefs p where p.user_id = v_n.user_id), false) then
    v_final := 'off';
  else
    select provider_id into v_discord from auth.identities where user_id = v_n.user_id and provider = 'discord' limit 1;
    if v_discord is null or v_discord !~ '^[0-9]{17,20}$' then
      v_final := 'no_discord';
    end if;
  end if;

  if v_final is null then
    select r.aired_episode, e.title into v_episode, v_title
      from public.roster_requests r left join public.episodes e on e.number = r.aired_episode
     where r.id = p_request and r.status = 'aired';
    if v_episode is null then
      v_final := 'earlier';   -- it is no longer marked as aired: nothing to say
    else
      v_text := 'Your roster review has aired. The Holotable Chaos crew covered your roster in Episode ' || v_episode
        || case when v_title is not null then ', "' || private.discord_plain(v_title) || '"' else '' end || '.'
        || E'\n\nListen here: https://holotablechaos.com/podcast/episodes/episode-' || v_episode
        || E'\n\nYou''re getting this because you turned on Discord notifications. You can turn them off any time on the Alerts tab of your account: https://holotablechaos.com/account/#alerts';
      v_dm := private.discord_call('POST', '/users/@me/channels', jsonb_build_object('recipient_id', v_discord));
      v_status := coalesce((v_dm ->> 'status')::integer, 0);
      v_channel := v_dm -> 'body' ->> 'id';
      if v_status in (200, 201) and v_channel ~ '^[0-9]{17,20}$' then
        v_res := private.discord_call('POST', format('/channels/%s/messages', v_channel), jsonb_build_object(
          'content', left(v_text, 1990), 'nonce', 'hc-roster-' || left(replace(p_request::text, '-', ''), 12), 'enforce_nonce', true,
          'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb)));
        v_status := coalesce((v_res ->> 'status')::integer, 0);
        if v_status in (200, 201) then
          v_final := 'sent';
        end if;
      end if;
      if v_final is null and v_status in (400, 403) then
        -- Closed direct messages, or the person is not in the server (the bot can only message people it shares a server with).
        select discord_guild_id into v_guild from private.site_settings where id;
        v_final := case when coalesce((private.discord_call('GET', format('/guilds/%s/members/%s', v_guild, v_discord)) ->> 'status')::integer, 0) = 404
                        then 'not_in_server' else 'dms_closed' end;
      end if;
    end if;
  end if;

  if v_final is null then
    -- Discord did not answer properly: try again later, then give up.
    update private.roster_aired_notices
       set dm_attempts = dm_attempts + 1, dm_next_at = now() + make_interval(mins => least((dm_attempts + 1) * 5, 60)),
           dm_status = case when dm_attempts + 1 >= 6 then 'error' else 'pending' end, dm_updated_at = now()
     where request_id = p_request;
    insert into private.discord_notify_log (kind, outcome, user_id, http_status) values ('roster_dm', 'error', v_n.user_id, nullif(v_status, 0));
    return case when v_n.dm_attempts + 1 >= 6 then 'error' else 'retry' end;
  end if;

  update private.roster_aired_notices set dm_status = v_final, dm_updated_at = now() where request_id = p_request;
  insert into private.discord_notify_log (kind, outcome, user_id, http_status)
  values ('roster_dm', case v_final when 'sent' then 'done' when 'not_in_server' then 'not_in_server' else 'skipped' end,
          v_n.user_id, case when v_final in ('sent', 'not_in_server', 'dms_closed') then nullif(v_status, 0) end);
  return v_final;
end;
$$;

create function private.roster_dm_tick() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
  v_count integer := 0;
begin
  for v_row in select request_id from private.roster_aired_notices where dm_status = 'pending' and dm_next_at <= now() order by created_at limit 5 loop
    begin
      if private.roster_dm_send(v_row.request_id) = 'sent' then
        v_count := v_count + 1;
      end if;
    exception when others then
      update private.roster_aired_notices set dm_attempts = dm_attempts + 1, dm_next_at = now() + interval '10 minutes',
             dm_status = case when dm_attempts + 1 >= 6 then 'error' else dm_status end where request_id = v_row.request_id;
    end;
  end loop;
  return v_count;
end;
$$;
select cron.schedule('roster-dm', '* * * * *', 'select private.roster_dm_tick()');

-- The banner: shown to the person whose request aired, whatever their switch says. One at a time, newest first.
create function public.my_roster_notice() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  if private.is_banned_user(v_uid) then
    return null;
  end if;
  return (select jsonb_strip_nulls(jsonb_build_object('request_id', n.request_id, 'number', r.aired_episode, 'title', e.title))
            from private.roster_aired_notices n
            join public.roster_requests r on r.id = n.request_id and r.status = 'aired' and r.aired_episode is not null
            left join public.episodes e on e.number = r.aired_episode
           where n.user_id = v_uid and n.dismissed_at is null
           order by n.created_at desc limit 1);
end;
$$;

create function public.dismiss_roster_notice(p_request uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  if private.is_banned_user(v_uid) then
    raise exception 'Not available for this account.' using errcode = '42501';
  end if;
  update private.roster_aired_notices set dismissed_at = now() where request_id = p_request and user_id = v_uid and dismissed_at is null;
end;
$$;
revoke execute on function public.my_roster_notice() from public, anon, authenticated;
revoke execute on function public.dismiss_roster_notice(uuid) from public, anon, authenticated;
grant execute on function public.my_roster_notice() to authenticated;
grant execute on function public.dismiss_roster_notice(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 2. Completionist: one public post, no pings, no mention of how it is earned
-- ---------------------------------------------------------------------------
alter table private.completionist_events
  add column announce_status text not null default 'pending' check (announce_status in ('pending', 'sent', 'skipped', 'failed')),
  add column announce_attempts integer not null default 0,
  add column announce_next_at timestamptz not null default now(),
  add column announced_at timestamptz;
update private.completionist_events set announce_status = 'skipped' where announced;

-- The Completionist channel is its own setting, defaulting to the announcements channel. Needs the bot token too.
create function private.completionist_channel() returns text
language sql stable security definer set search_path = '' as $$
  select case when exists (select 1 from vault.decrypted_secrets where name = 'discord_bot_token' and coalesce(decrypted_secret, '') <> '')
              then (select coalesce(discord_completionist_channel_id, discord_announce_channel_id) from private.site_settings where id) end;
$$;

-- Posts one announcement. Returns sent, retry, skipped, failed, not_set_up or already.
create function private.announce_completionist(p_user uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_e private.completionist_events%rowtype;
  v_channel text := private.completionist_channel();
  v_name text;
  v_status integer;
begin
  if v_channel is null then
    return 'not_set_up';
  end if;
  select * into v_e from private.completionist_events where user_id = p_user for update skip locked;
  if not found then
    return 'skipped';
  end if;
  if v_e.announce_status = 'sent' then
    return 'already';
  end if;
  if v_e.announce_status <> 'pending' or v_e.announce_next_at > now() then
    return 'skipped';
  end if;
  -- Banned and deleted accounts are skipped, and so is anyone who chose to hide their badges.
  if private.is_banned_user(p_user)
     or not exists (select 1 from auth.users u where u.id = p_user and u.deleted_at is null)
     or exists (select 1 from public.member_settings s where s.user_id = p_user and not s.show_badges) then
    update private.completionist_events set announce_status = 'skipped', announced = true where user_id = p_user;
    return 'skipped';
  end if;
  v_name := private.discord_plain(left(private.display_name_for(p_user), 60));
  v_status := coalesce((private.discord_call('POST', format('/channels/%s/messages', v_channel), jsonb_build_object(
    'embeds', jsonb_build_array(jsonb_build_object(
      'title', 'Rare achievement',
      'description', 'A listener just earned a very rare achievement. Congratulations, ' || v_name || '!',
      'color', 16096064)),
    'nonce', 'hc-comp-' || left(replace(p_user::text, '-', ''), 14), 'enforce_nonce', true,
    'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb))) ->> 'status')::integer, 0);
  if v_status in (200, 201) then
    update private.completionist_events set announce_status = 'sent', announced = true, announced_at = now(), announce_attempts = announce_attempts + 1
     where user_id = p_user;
    insert into private.discord_notify_log (kind, outcome, http_status) values ('completionist', 'done', v_status);
    return 'sent';
  end if;
  update private.completionist_events
     set announce_attempts = announce_attempts + 1, announce_next_at = now() + make_interval(mins => least((announce_attempts + 1) * 5, 60)),
         announce_status = case when announce_attempts + 1 >= 12 then 'failed' else 'pending' end
   where user_id = p_user;
  insert into private.discord_notify_log (kind, outcome, http_status) values ('completionist', 'error', nullif(v_status, 0));
  return case when v_e.announce_attempts + 1 >= 12 then 'failed' else 'retry' end;
end;
$$;

create function private.completionist_tick() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
  v_count integer := 0;
begin
  if private.completionist_channel() is null then
    return 0;   -- quietly nothing until the setting exists
  end if;
  for v_row in select user_id from private.completionist_events
                where announce_status = 'pending' and announce_next_at <= now() order by earned_at limit 3 loop
    begin
      if private.announce_completionist(v_row.user_id) = 'sent' then
        v_count := v_count + 1;
      end if;
    exception when others then
      null;
    end;
  end loop;
  return v_count;
end;
$$;
select cron.schedule('completionist-announce', '* * * * *', 'select private.completionist_tick()');

-- ---------------------------------------------------------------------------
-- 3. Owner tools (the Alerts tab in the admin dashboard). Owner only, audited, rate limited.
-- ---------------------------------------------------------------------------
create function public.owner_alerts_overview() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_set record;
  v_token boolean;
  v_ready boolean;
  v_newest record;
begin
  perform private.require_owner();
  select * into v_set from private.site_settings where id;
  v_token := exists (select 1 from vault.decrypted_secrets where name = 'discord_bot_token' and coalesce(decrypted_secret, '') <> '');
  v_ready := private.notifications_configured();
  select e.number, e.title, coalesce(a.status, 'none') as status into v_newest
    from public.episodes e left join private.episode_announcements a on a.number = e.number
   order by e.published_at desc nulls last, e.number desc limit 1;
  return jsonb_build_object(
    'configured', jsonb_build_object(
      'bot_token', v_token,
      'server', v_set.discord_guild_id is not null,
      'alert_role', v_set.discord_alert_role_id is not null,
      'announce_channel', v_set.discord_announce_channel_id is not null,
      'completionist_channel', v_set.discord_completionist_channel_id is not null,
      'episode_alerts', v_ready,
      'roster_dms', v_ready,
      'completionist', private.completionist_channel() is not null),
    'counts', jsonb_build_object(
      'episode', jsonb_build_object(
        'queued', (select count(*) from private.episode_announcements where status = 'pending'),
        'sent', (select count(*) from private.discord_notify_log where kind = 'episode' and outcome = 'done' and created_at > now() - interval '7 days'),
        'failed', (select count(*) from private.discord_notify_log where kind = 'episode' and outcome = 'error' and created_at > now() - interval '7 days')),
      'role', jsonb_build_object(
        'queued', (select count(*) from private.discord_notify_state where role_status in ('queued', 'remove_pending')),
        'sent', (select count(*) from private.discord_notify_log where kind in ('role_add', 'role_remove') and outcome = 'done' and created_at > now() - interval '7 days'),
        'failed', (select count(*) from private.discord_notify_log where kind in ('role_add', 'role_remove') and outcome = 'error' and created_at > now() - interval '7 days')),
      'roster_dm', jsonb_build_object(
        'queued', (select count(*) from private.roster_aired_notices where dm_status = 'pending'),
        'sent', (select count(*) from private.discord_notify_log where kind = 'roster_dm' and outcome = 'done' and created_at > now() - interval '7 days'),
        'failed', (select count(*) from private.discord_notify_log where kind = 'roster_dm' and outcome = 'error' and created_at > now() - interval '7 days')),
      'completionist', jsonb_build_object(
        'queued', (select count(*) from private.completionist_events where announce_status = 'pending'),
        'sent', (select count(*) from private.discord_notify_log where kind = 'completionist' and outcome = 'done' and created_at > now() - interval '7 days'),
        'failed', (select count(*) from private.discord_notify_log where kind = 'completionist' and outcome = 'error' and created_at > now() - interval '7 days'))),
    'newest_episode', case when v_newest.number is null then null
                           else jsonb_build_object('number', v_newest.number, 'title', v_newest.title, 'announced', v_newest.status = 'sent') end);
end;
$$;

-- A clearly labelled message to the announcements channel. Pings no one.
create function public.owner_send_test_message() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_channel text;
  v_status integer;
begin
  perform private.require_owner();
  perform private.enforce_rate_limit('discord_test', 5, interval '1 hour');
  select case when exists (select 1 from vault.decrypted_secrets where name = 'discord_bot_token' and coalesce(decrypted_secret, '') <> '')
              then discord_announce_channel_id end into v_channel from private.site_settings where id;
  if v_channel is null then
    return jsonb_build_object('result', 'not_set_up');
  end if;
  perform private.audit('discord_test_sent', null);
  v_status := coalesce((private.discord_call('POST', format('/channels/%s/messages', v_channel), jsonb_build_object(
    'content', 'Test message from the Holotable Chaos owner tools. This pings no one and needs no reply.',
    'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb))) ->> 'status')::integer, 0);
  insert into private.discord_notify_log (kind, outcome, http_status)
  values ('test', case when v_status in (200, 201) then 'done' else 'error' end, nullif(v_status, 0));
  return jsonb_build_object('result', case when v_status in (200, 201) then 'sent' else 'error' end);
end;
$$;

-- Announces the newest episode now, once. The owner's page asks for a confirmation first, because this pings the Episode Alerts role.
create function public.owner_announce_now(p_number integer) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_newest integer;
  v_status text;
  v_result text;
begin
  perform private.require_owner();
  perform private.enforce_rate_limit('discord_announce_now', 5, interval '1 hour');
  if not private.notifications_configured() then
    return jsonb_build_object('result', 'not_set_up');
  end if;
  select e.number into v_newest from public.episodes e order by e.published_at desc nulls last, e.number desc limit 1;
  if v_newest is null or v_newest <> p_number then
    return jsonb_build_object('result', 'changed');   -- a newer episode arrived since the page loaded
  end if;
  select status into v_status from private.episode_announcements where number = p_number for update;
  if v_status = 'sent' then
    return jsonb_build_object('result', 'already');
  end if;
  if v_status is null then
    insert into private.episode_announcements (number, status) values (p_number, 'pending');
  else
    update private.episode_announcements set status = 'pending', attempts = 0, next_attempt_at = now() where number = p_number;
  end if;
  perform private.audit('discord_announce_now', null, jsonb_build_object('episode', p_number));
  v_result := private.announce_episode(p_number, true);
  return jsonb_build_object('result', v_result);
end;
$$;
revoke execute on function public.owner_alerts_overview() from public, anon, authenticated;
revoke execute on function public.owner_send_test_message() from public, anon, authenticated;
revoke execute on function public.owner_announce_now(integer) from public, anon, authenticated;
grant execute on function public.owner_alerts_overview() to authenticated;
grant execute on function public.owner_send_test_message() to authenticated;
grant execute on function public.owner_announce_now(integer) to authenticated;

-- ---------------------------------------------------------------------------
-- 4. Exports (latest versions, with the new data added)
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
    'roster_review_notices', coalesce((select jsonb_agg(jsonb_build_object('request_id', n.request_id, 'created_at', n.created_at,
                                       'banner_dismissed', n.dismissed_at is not null, 'banner_dismissed_at', n.dismissed_at,
                                       'direct_message', n.dm_status, 'direct_message_updated_at', n.dm_updated_at) order by n.created_at)
                                        from private.roster_aired_notices n where n.user_id = v_uid), '[]'::jsonb),
    'rare_achievement_announcement', (select jsonb_build_object('status', c.announce_status, 'announced_at', c.announced_at)
                                        from private.completionist_events c where c.user_id = v_uid),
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
    'roster_aired_notices', coalesce((select jsonb_agg(to_jsonb(n) order by n.created_at) from private.roster_aired_notices n), '[]'::jsonb),
    'audit_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.audit_log l), '[]'::jsonb));
  perform private.audit('everything_exported', null);
  return jsonb_strip_nulls(v_result);
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. Remove milestones everywhere (they repeat what the badges already show)
-- ---------------------------------------------------------------------------
-- The evaluator and my_badges() no longer mention milestones. Badge rules are unchanged (Archive still comes from
-- having listened to every episode, and Completionist still needs Archive, never a milestone key).
create or replace function private.evaluate_badges(p_user uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_created timestamptz;
  v_listens integer;
  v_episodes integer;
  v_unheard integer;
  v_unheard_twice integer;
  v_early integer;
  v_answers integer;
  v_best integer;
  v_comments integer;
  v_replies integer;
  v_threads integer;
  v_like_total integer;
  v_like_best integer;
  v_keys text[] := '{}';
  v_archive boolean;
begin
  select created_at into v_created from auth.users where id = p_user;
  if v_created is null then
    return;
  end if;

  -- Listening ---------------------------------------------------------------
  select count(*) into v_listens from private.listening_episodes where user_id = p_user and completions >= 1;
  select count(*) into v_episodes from public.episodes;
  select count(*) into v_unheard from public.episodes e
   where not exists (select 1 from private.listening_episodes l where l.user_id = p_user and l.episode = e.number and l.completions >= 1);
  select count(*) into v_unheard_twice from public.episodes e
   where not exists (select 1 from private.listening_episodes l where l.user_id = p_user and l.episode = e.number and l.completions >= 2);
  select count(*) into v_early from private.listening_episodes where user_id = p_user and early_seconds >= 300;
  v_archive := (v_episodes > 0 and v_unheard = 0)
               or exists (select 1 from private.earned_badges where user_id = p_user and badge_key = 'archive');
  if v_listens >= 1 then v_keys := v_keys || 'first_listen'::text; end if;
  if v_listens >= 10 then v_keys := v_keys || 'tuned_in'::text; end if;
  if v_listens >= 25 then v_keys := v_keys || 'binge_listener'::text; end if;
  if v_episodes > 0 and v_unheard = 0 then v_keys := v_keys || 'archive'::text; end if;
  if v_archive and v_episodes > 0 and v_unheard_twice = 0 then v_keys := v_keys || 'completionist'::text; end if;
  if v_early >= 1 then v_keys := v_keys || 'early_listener'::text; end if;
  if v_early >= 5 then v_keys := v_keys || 'day_one'::text; end if;
  if exists (
       select 1 from private.listening_devices d1
         join private.listening_devices d2 on d2.user_id = d1.user_id and d2.episode = d1.episode and d2.device_id <> d1.device_id
        where d1.user_id = p_user and d1.played_seconds >= 120 and d2.played_seconds >= 120
          and d2.finished_at is not null and d1.last_played_at <= d2.first_played_at - interval '2 minutes') then
    v_keys := v_keys || 'crossfader'::text;
  end if;
  if (select count(*) from public.episode_lists where user_id = p_user and list = 'favorite') >= 10 then
    v_keys := v_keys || 'curator'::text;
  end if;

  -- Question of the Week ------------------------------------------------------
  select count(*) into v_answers from public.qotw_answers where user_id = p_user;
  v_best := coalesce((private.qotw_stats_for(p_user) ->> 'best_streak')::integer, 0);
  if v_answers >= 1 then v_keys := v_keys || 'rookie'::text; end if;
  if v_answers >= 5 then v_keys := v_keys || 'regular'::text; end if;
  if v_answers >= 10 then v_keys := v_keys || 'veteran'::text; end if;
  if v_answers >= 25 then v_keys := v_keys || 'legend'::text; end if;
  if v_best >= 3 then v_keys := v_keys || 'on_a_roll'::text; end if;
  if v_best >= 10 then v_keys := v_keys || 'streak_keeper'::text; end if;
  if exists (select 1 from public.qotw_answers where user_id = p_user and featured_at is not null) then
    v_keys := v_keys || 'featured_voice'::text;
  end if;
  if exists (select 1 from public.qotw_answers a where a.user_id = p_user and
               (select count(*) from public.qotw_answer_votes v
                 where v.answer_id = a.id and v.user_id <> p_user and not private.is_banned_user(v.user_id)) >= 10) then
    v_keys := v_keys || 'crowd_favorite'::text;
  end if;

  -- Comments (visible comments only; likes from other, non-banned people) -----------------------
  select count(*), count(*) filter (where parent_id is not null) into v_comments, v_replies
    from public.comments where user_id = p_user and hidden_at is null and deleted_at is null;
  select count(*) into v_threads from public.comments c
   where c.user_id = p_user and c.parent_id is null and c.hidden_at is null and c.deleted_at is null
     and exists (select 1 from public.comments r where r.parent_id = c.id and r.user_id is not null and r.user_id <> p_user);
  select coalesce(sum(n), 0), coalesce(max(n), 0) into v_like_total, v_like_best
    from (select count(distinct l.user_id) as n
            from public.comments c join public.comment_likes l on l.comment_id = c.id
           where c.user_id = p_user and c.hidden_at is null and c.deleted_at is null
             and l.user_id <> p_user and not private.is_banned_user(l.user_id)
           group by c.id) per_comment;
  if v_comments >= 1 then v_keys := v_keys || 'first_word'::text; end if;
  if v_comments >= 10 then v_keys := v_keys || 'in_the_conversation'::text; end if;
  if v_comments >= 50 then v_keys := v_keys || 'regular_voice'::text; end if;
  if v_threads >= 5 then v_keys := v_keys || 'thread_starter'::text; end if;
  if v_replies >= 10 then v_keys := v_keys || 'good_replier'::text; end if;
  if v_like_total >= 25 then v_keys := v_keys || 'well_liked'::text; end if;
  if v_like_best >= 10 then v_keys := v_keys || 'fan_favorite'::text; end if;

  -- Account -----------------------------------------------------------------
  if v_created < (select founding_member_cutoff from private.site_settings where id) then
    v_keys := v_keys || 'founding_member'::text;
  end if;
  if v_created <= now() - interval '1 year' then v_keys := v_keys || 'one_year_in'::text; end if;
  if exists (select 1 from auth.identities where user_id = p_user and provider = 'discord')
     and exists (select 1 from auth.identities where user_id = p_user and provider = 'google') then
    v_keys := v_keys || 'connected'::text;
  end if;
  if exists (select 1 from public.profiles where id = p_user and display_name is not null
               and in_game_name is not null and avatar_source is not null) then
    v_keys := v_keys || 'profile_complete'::text;
  end if;
  if exists (select 1 from public.roster_requests where user_id = p_user and status = 'aired') then
    v_keys := v_keys || 'roster_reviewed'::text;
  end if;

  -- Only this function earns badges for people; the marker lets the badge message tell it apart from a hand-made row.
  perform set_config('app.badge_evaluator', 'on', true);
  insert into private.earned_badges (user_id, badge_key, earned_at)
    select p_user, k, case when k = 'founding_member' then least(v_created, now()) else now() end
      from unnest(v_keys) k
  on conflict (user_id, badge_key) do nothing;
  perform set_config('app.badge_evaluator', 'off', true);

  if 'completionist' = any (v_keys) then
    insert into private.completionist_events (user_id, earned_at)
      select p_user, earned_at from private.earned_badges where user_id = p_user and badge_key = 'completionist'
    on conflict (user_id) do nothing;
  end if;
end;
$$;

create or replace function public.my_badges() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  perform private.evaluate_badges_quietly(v_uid);
  -- A saved featured badge that is no longer valid quietly falls back to the default.
  delete from private.featured_badges f
   where f.user_id = v_uid and f.badge_key is not null and not private.can_feature(v_uid, f.badge_key);
  return jsonb_build_object(
    -- 'default' (never chosen), 'none', or the chosen badge key; and the badge actually shown beside my name.
    'featured_choice', coalesce((select coalesce(f.badge_key, 'none') from private.featured_badges f where f.user_id = v_uid), 'default'),
    'featured_key', private.featured_badge_key(v_uid),
    'show_badges', coalesce((select show_badges from public.member_settings where user_id = v_uid), true),
    'badges_notice', coalesce((select badges_notice_pending from public.member_settings where user_id = v_uid), false),
    'earned', coalesce((select jsonb_agg(jsonb_build_object('key', c.key, 'name', c.name, 'description', c.description, 'group', c.badge_group,
                                 'earned_at', e.earned_at, 'always_public', c.always_public) order by c.sort)
                          from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                         where e.user_id = v_uid and c.kind = 'badge'), '[]'::jsonb),
    -- Visible badges not yet earned, with their rules.
    'locked', coalesce((select jsonb_agg(jsonb_build_object('name', c.name, 'description', c.description, 'group', c.badge_group) order by c.sort)
                          from private.badge_catalog c
                         where c.kind = 'badge' and not c.hidden
                           and not exists (select 1 from private.earned_badges e where e.user_id = v_uid and e.badge_key = c.key)), '[]'::jsonb),
    -- Hidden badges not yet earned: a count only (shown as "???" slots). No name, key, group or rule.
    'hidden_locked', (select count(*) from private.badge_catalog c
                       where c.kind = 'badge' and c.hidden
                         and not exists (select 1 from private.earned_badges e where e.user_id = v_uid and e.badge_key = c.key)),
    'celebrate', exists (select 1 from private.earned_badges e
                          where e.user_id = v_uid and e.badge_key = 'completionist' and e.seen_at is null));
end;
$$;

-- The rows go, scoped to milestone keys only. The migration checks itself: the earned badges must be exactly the
-- same afterwards (same people, same keys, same dates), or it stops and nothing is changed.
create temp table pre_badges on commit drop as
  select user_id, badge_key, earned_at, seen_at from private.earned_badges e
   where badge_key in (select key from private.badge_catalog where kind = 'badge');
create temp table pre_other on commit drop as
  select (select count(*) from private.featured_badges) as featured,
         (select count(*) from private.completionist_events) as completionist;

delete from private.featured_badges where badge_key in (select key from private.badge_catalog where kind = 'milestone');
delete from private.earned_badges where badge_key in (select key from private.badge_catalog where kind = 'milestone');
delete from private.badge_catalog where kind = 'milestone';

do $check$
begin
  if exists (select 1 from private.badge_catalog where kind = 'milestone') or exists (select 1 from private.earned_badges where badge_key like 'm\_%') then
    raise exception 'milestones were not fully removed';
  end if;
  if (select count(*) from pre_badges) <> (select count(*) from private.earned_badges)
     or exists (select 1 from pre_badges p where not exists (
          select 1 from private.earned_badges e where e.user_id = p.user_id and e.badge_key = p.badge_key
             and e.earned_at = p.earned_at and e.seen_at is not distinct from p.seen_at)) then
    raise exception 'earned badges changed: stopping';
  end if;
  if (select featured from pre_other) <> (select count(*) from private.featured_badges)
     or (select completionist from pre_other) <> (select count(*) from private.completionist_events) then
    raise exception 'featured badges or the Completionist records changed: stopping';
  end if;
end
$check$;


revoke execute on all functions in schema private from public, anon, authenticated;
