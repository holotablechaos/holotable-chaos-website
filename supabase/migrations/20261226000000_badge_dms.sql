-- Discord notifications, item 13: a direct message when a listener earns a new badge (same single switch).
-- Only people with the switch on, Discord linked, not banned and not deleted. Nothing is sent for badges already earned:
-- every existing row is marked notified here, a row added while the switch is off (or by hand) is marked as it is added,
-- and turning the switch on marks everything earned so far. The existing hourly badge job does the sending, after the
-- evaluator, so a problem here can never block badges. Tests replace private.discord_call() with a fake.

-- Which earned badges have been dealt with. Milestones are gone, and only catalog rows of kind 'badge' are ever read.
alter table private.earned_badges add column dm_notified_at timestamptz;
-- Launch marking: every badge row that exists when this is applied counts as notified. (A row is marked by existing, not
-- by its earned date, so a badge added just afterwards is eligible even if its date is backdated, like Founding Member.)
update private.earned_badges set dm_notified_at = now();

-- Rows added later: marked notified straight away unless the badge evaluator added them for someone whose switch is on.
create function private.before_badge_insert() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.dm_notified_at is null and (
       coalesce(current_setting('app.badge_evaluator', true), '') <> 'on'
       or not coalesce((select p.discord_notifications from public.notification_prefs p where p.user_id = new.user_id), false)
       or private.is_banned_user(new.user_id)) then
    new.dm_notified_at := now();
  end if;
  return new;
end;
$$;
create trigger before_badge_insert before insert on private.earned_badges
  for each row execute function private.before_badge_insert();

create table private.badge_dm_state (
  user_id uuid primary key references auth.users (id) on delete cascade,
  last_sent_at timestamptz,                    -- the 24-hour cap
  failures integer not null default 0,         -- consecutive; three stops it until the switch is turned off and on
  next_attempt_at timestamptz not null default now(),
  last_outcome text check (last_outcome in ('sent', 'dms_closed', 'not_in_server', 'error', 'no_discord')),
  updated_at timestamptz not null default now()
);
alter table private.badge_dm_state enable row level security;
revoke all on private.badge_dm_state from public, anon, authenticated;

alter table private.discord_notify_log drop constraint discord_notify_log_kind_check;
alter table private.discord_notify_log add constraint discord_notify_log_kind_check
  check (kind in ('role_add', 'role_remove', 'episode', 'completionist', 'roster_dm', 'test', 'badge_dm'));

create or replace function public.set_discord_notifications(p_on boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
  v_result text;
  v_was boolean;
begin
  if p_on is null then
    raise exception 'Choose on or off.';
  end if;
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  perform private.enforce_rate_limit('discord_notify', 10, interval '1 hour');
  select discord_notifications into v_was from public.notification_prefs where user_id = v_uid;
  insert into public.notification_prefs (user_id, discord_notifications) values (v_uid, p_on)
  on conflict (user_id) do update set discord_notifications = excluded.discord_notifications;
  if p_on and not coalesce(v_was, false) then
    -- Turning it on never sends anything for badges already earned, and starts the badge messages afresh.
    update private.earned_badges set dm_notified_at = now() where user_id = v_uid and dm_notified_at is null;
    insert into private.badge_dm_state (user_id) values (v_uid)
    on conflict (user_id) do update set failures = 0, next_attempt_at = now(), last_outcome = null;
  end if;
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

-- Sends (or decides not to send) one person's batch. Returns sent, wait, stopped, off, skipped, no_discord, not_set_up, dms_closed,
-- not_in_server or retry. At most one message per person per 24 hours, up to 5 badges listed, the rest counted.
create function private.badge_dm_send(p_user uuid) returns text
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
    || E'\n\nYou''re getting this because you turned on Discord notifications. You can turn them off any time on the Alerts tab of your account: https://holotablechaos.com/account/#alerts';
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

create function private.badge_dm_tick() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
  v_count integer := 0;
begin
  if not private.notifications_configured() then
    return 0;
  end if;
  -- Overall limit: no more than 60 of these messages an hour.
  if (select count(*) from private.discord_notify_log where kind = 'badge_dm' and outcome = 'done' and created_at > now() - interval '1 hour') >= 60 then
    return 0;
  end if;
  for v_row in
    select p.user_id
      from public.notification_prefs p
      join auth.users u on u.id = p.user_id and u.deleted_at is null
      left join private.badge_dm_state s on s.user_id = p.user_id
     where p.discord_notifications
       and coalesce(s.failures, 0) < 3
       and (s.last_sent_at is null or s.last_sent_at <= now() - interval '24 hours')
       and coalesce(s.next_attempt_at, now()) <= now()
       and exists (select 1 from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key and c.kind = 'badge'
                    where e.user_id = p.user_id and e.dm_notified_at is null)
     order by s.last_sent_at nulls first
     limit 25
  loop
    begin
      if private.badge_dm_send(v_row.user_id) = 'sent' then
        v_count := v_count + 1;
      end if;
    exception when others then
      null;   -- one person's problem never stops the others
    end;
  end loop;
  return v_count;
end;
$$;

-- The existing hourly badge job: evaluate first (as before), then send. A problem sending never affects the evaluation.
create or replace function private.evaluate_all_badges() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid;
  v_count integer := 0;
begin
  for v_user in select id from auth.users where deleted_at is null loop
    perform private.evaluate_badges_quietly(v_user);
    v_count := v_count + 1;
  end loop;
  begin
    perform private.badge_dm_tick();
  exception when others then
    raise warning 'badge messages not sent';
  end;
  return v_count;
end;
$$;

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
    'badge_direct_messages', (select jsonb_build_object('last_message_at', s.last_sent_at, 'paused_after_failures', s.failures >= 3)
                                from private.badge_dm_state s where s.user_id = v_uid),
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
    'badge_dm_state', coalesce((select jsonb_agg(to_jsonb(s) order by s.user_id) from private.badge_dm_state s), '[]'::jsonb),
    'roster_aired_notices', coalesce((select jsonb_agg(to_jsonb(n) order by n.created_at) from private.roster_aired_notices n), '[]'::jsonb),
    'audit_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.audit_log l), '[]'::jsonb));
  perform private.audit('everything_exported', null);
  return jsonb_strip_nulls(v_result);
end;
$$;

revoke execute on all functions in schema private from public, anon, authenticated;
