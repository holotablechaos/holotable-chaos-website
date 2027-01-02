-- Discord messages: two small fixes.
-- 1. The link to the Alerts tab in the roster review and badge messages is wrapped in angle brackets, so Discord shows
--    no preview card for it (the episode link keeps its preview). The wording is unchanged.
-- 2. A roster review message or banner for an episode that is not in the database yet is held, looked at again every
--    minute, and sent with the episode's title once it exists. After 14 days it is dropped quietly and the reason recorded.

alter table private.roster_aired_notices drop constraint roster_aired_notices_dm_status_check;
alter table private.roster_aired_notices add constraint roster_aired_notices_dm_status_check
  check (dm_status in ('pending', 'sent', 'off', 'no_discord', 'not_in_server', 'dms_closed', 'not_set_up', 'banned', 'error', 'earlier', 'no_episode'));
alter table private.roster_aired_notices add column dropped_reason text check (dropped_reason is null or dropped_reason = 'episode_missing');

create or replace function private.roster_dm_send(p_request uuid) returns text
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
    elsif v_title is null then
      -- The episode is not in the database yet: hold the message (and the banner) and look again in a minute.
      update private.roster_aired_notices set dm_next_at = now() + interval '1 minute' where request_id = p_request;
      return 'held';
    else
      v_text := 'Your roster review has aired. The Holotable Chaos crew covered your roster in Episode ' || v_episode
        || case when v_title is not null then ', "' || private.discord_plain(v_title) || '"' else '' end || '.'
        || E'\n\nListen here: https://holotablechaos.com/podcast/episodes/episode-' || v_episode
        || E'\n\nYou''re getting this because you turned on Discord notifications. You can turn them off any time on the Alerts tab of your account: <https://holotablechaos.com/account/#alerts>';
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

create or replace function private.badge_dm_send(p_user uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_s private.badge_dm_state%rowtype;
  v_discord text;
  v_guild text;
  v_total integer;
  v_lines text := '';
  v_row record;
  v_shown integer := 0;
  v_text text;
  v_dm jsonb;
  v_channel text;
  v_res jsonb;
  v_status integer := 0;
  v_final text;
  v_nonce text;
begin
  insert into private.badge_dm_state (user_id) values (p_user) on conflict (user_id) do nothing;
  select * into v_s from private.badge_dm_state where user_id = p_user for update skip locked;
  if not found then
    return 'wait';
  end if;
  select count(*) into v_total from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key and c.kind = 'badge'
   where e.user_id = p_user and e.dm_notified_at is null;
  if v_total = 0 then
    return 'skipped';
  end if;
  if private.is_banned_user(p_user) or not exists (select 1 from auth.users u where u.id = p_user and u.deleted_at is null) then
    update private.earned_badges set dm_notified_at = now() where user_id = p_user and dm_notified_at is null;
    return 'skipped';
  end if;
  if not coalesce((select p.discord_notifications from public.notification_prefs p where p.user_id = p_user), false) then
    return 'off';
  end if;
  if not private.notifications_configured() then
    return 'not_set_up';
  end if;
  if v_s.failures >= 3 then
    return 'stopped';
  end if;
  if (v_s.last_sent_at is not null and v_s.last_sent_at > now() - interval '24 hours') or v_s.next_attempt_at > now() then
    return 'wait';
  end if;
  select provider_id into v_discord from auth.identities where user_id = p_user and provider = 'discord' limit 1;
  if v_discord is null or v_discord !~ '^[0-9]{17,20}$' then
    -- Not linked: nothing is sent, and what was earned so far is not sent later either.
    update private.earned_badges set dm_notified_at = now() where user_id = p_user and dm_notified_at is null;
    update private.badge_dm_state set last_outcome = 'no_discord', updated_at = now() where user_id = p_user;
    insert into private.discord_notify_log (kind, outcome, user_id) values ('badge_dm', 'skipped', p_user);
    return 'no_discord';
  end if;

  for v_row in
    select c.name, c.description from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key and c.kind = 'badge'
     where e.user_id = p_user and e.dm_notified_at is null order by e.earned_at, c.sort, c.key limit 5
  loop
    v_lines := v_lines || private.discord_plain(v_row.name) || ': ' || private.discord_plain(v_row.description) || E'\n';
    v_shown := v_shown + 1;
  end loop;
  v_text := case when v_total = 1 then 'You earned a new badge on Holotable Chaos:' else 'You earned new badges on Holotable Chaos:' end
    || E'\n' || v_lines
    || case when v_total > v_shown then 'and ' || (v_total - v_shown) || E' more\n' else '' end
    || E'\nSee all your badges: https://holotablechaos.com/account/#activity'
    || E'\n\nYou''re getting this because you turned on Discord notifications. You can turn them off any time on the Alerts tab of your account: <https://holotablechaos.com/account/#alerts>';
  v_nonce := 'hc-bdg-' || left(md5(p_user::text || v_total::text || coalesce(v_s.last_sent_at::text, '')), 16);

  v_dm := private.discord_call('POST', '/users/@me/channels', jsonb_build_object('recipient_id', v_discord));
  v_status := coalesce((v_dm ->> 'status')::integer, 0);
  v_channel := v_dm -> 'body' ->> 'id';
  if v_status in (200, 201) and v_channel ~ '^[0-9]{17,20}$' then
    v_res := private.discord_call('POST', format('/channels/%s/messages', v_channel), jsonb_build_object(
      'content', left(v_text, 1990), 'nonce', v_nonce, 'enforce_nonce', true,
      'allowed_mentions', jsonb_build_object('parse', '[]'::jsonb)));
    v_status := coalesce((v_res ->> 'status')::integer, 0);
    if v_status in (200, 201) then
      v_final := 'sent';
    end if;
  end if;
  if v_final is null and v_status in (400, 403) then
    select discord_guild_id into v_guild from private.site_settings where id;
    v_final := case when coalesce((private.discord_call('GET', format('/guilds/%s/members/%s', v_guild, v_discord)) ->> 'status')::integer, 0) = 404
                    then 'not_in_server' else 'dms_closed' end;
  end if;

  if v_final = 'sent' then
    -- Everything eligible is now dealt with, the listed badges and the ones counted in "and N more".
    update private.earned_badges set dm_notified_at = now() where user_id = p_user and dm_notified_at is null;
    update private.badge_dm_state set last_sent_at = now(), failures = 0, next_attempt_at = now(), last_outcome = 'sent', updated_at = now() where user_id = p_user;
    insert into private.discord_notify_log (kind, outcome, user_id, http_status) values ('badge_dm', 'done', p_user, v_status);
    return 'sent';
  end if;
  v_final := coalesce(v_final, 'error');
  update private.badge_dm_state
     set failures = failures + 1, next_attempt_at = now() + make_interval(hours => least((failures + 1) * 6, 24)),
         last_outcome = v_final, updated_at = now()
   where user_id = p_user;
  insert into private.discord_notify_log (kind, outcome, user_id, http_status)
  values ('badge_dm', case v_final when 'not_in_server' then 'not_in_server' when 'error' then 'error' else 'skipped' end, p_user, nullif(v_status, 0));
  return case when v_final = 'error' then 'retry' else v_final end;
end;
$$;

create or replace function public.my_roster_notice() returns jsonb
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
            join public.episodes e on e.number = r.aired_episode   -- shown once the episode exists
           where n.user_id = v_uid and n.dismissed_at is null
           order by n.created_at desc limit 1);
end;
$$;

create or replace function private.roster_dm_tick() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
  v_count integer := 0;
begin
  -- Still no episode after 14 days: drop the message and the banner quietly, and record why.
  with dropped as (
    update private.roster_aired_notices n
       set dismissed_at = coalesce(n.dismissed_at, now()), dropped_reason = 'episode_missing', dm_updated_at = now(),
           dm_status = case when n.dm_status = 'pending' then 'no_episode' else n.dm_status end
      from public.roster_requests r
     where r.id = n.request_id and n.created_at < now() - interval '14 days' and n.dropped_reason is null
       and (n.dismissed_at is null or n.dm_status = 'pending')
       and not exists (select 1 from public.episodes e where e.number = r.aired_episode)
    returning n.user_id)
  insert into private.discord_notify_log (kind, outcome, user_id) select 'roster_dm', 'skipped', user_id from dropped;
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

revoke execute on all functions in schema private from public, anon, authenticated;
