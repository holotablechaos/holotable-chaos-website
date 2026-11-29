-- The Discord "Site Member" role is also synced automatically: linking Discord, or signing in with it,
-- queues a sync for that person, and a job works through the queue every minute. Signing in never waits
-- on Discord: the trigger only writes a queue row, and any failure there is swallowed.
-- * Skips quietly until the bot token and IDs are set, and for banned accounts.
-- * At most one automatic sync per person a day; the job handles up to 20 people a minute.
-- * "Sync my role" and the hourly re-sync are unchanged (they also update the status below).
-- * Stored per person: a status (queued, done, not_in_server or error) and two timestamps. Never the
--   token or any Discord response. Included in Download my data; removed with the account.

create table private.discord_role_state (
  user_id uuid primary key references auth.users (id) on delete cascade,
  status text not null check (status in ('queued', 'done', 'not_in_server', 'error')),
  queued_at timestamptz,
  updated_at timestamptz not null default now()
);
alter table private.discord_role_state enable row level security;
revoke all on private.discord_role_state from public, anon, authenticated;

-- Queue one automatic sync (at most one a day per person). Returns whether it queued.
create function private.queue_discord_role_sync(p_user uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if p_user is null or not private.discord_configured() or private.is_banned_user(p_user) then
    return false;
  end if;
  insert into private.discord_role_state (user_id, status, queued_at, updated_at) values (p_user, 'queued', now(), now())
  on conflict (user_id) do update set status = 'queued', queued_at = now(), updated_at = now()
    where private.discord_role_state.queued_at is null or private.discord_role_state.queued_at < now() - interval '1 day';
  return found;
end;
$$;

-- Linking Discord or signing in with it queues a sync. Never blocks or breaks the sign-in.
create function private.after_discord_identity_signin() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.provider = 'discord' and (tg_op = 'INSERT' or new.last_sign_in_at is distinct from old.last_sign_in_at) then
    begin
      perform private.queue_discord_role_sync(new.user_id);
    exception when others then
      null;
    end;
  end if;
  return null;
end;
$$;
create trigger discord_role_on_signin after insert or update of last_sign_in_at on auth.identities
  for each row execute function private.after_discord_identity_signin();

-- Works through the queue (up to 20 people a minute).
create function private.discord_queue_tick() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
  v_outcome text;
  v_count integer := 0;
begin
  if not private.discord_configured() then
    return 0;
  end if;
  for v_row in
    select user_id from private.discord_role_state where status = 'queued' order by queued_at limit 20 for update skip locked
  loop
    if private.is_banned_user(v_row.user_id) then
      delete from private.discord_role_state where user_id = v_row.user_id;
      continue;
    end if;
    begin
      v_outcome := private.discord_set_role(v_row.user_id, true);
    exception when others then
      v_outcome := 'error';
      update private.discord_role_state set status = 'error', updated_at = now() where user_id = v_row.user_id;
    end;
    if v_outcome in ('no_discord', 'not_set_up') then
      delete from private.discord_role_state where user_id = v_row.user_id;
    end if;
    v_count := v_count + 1;
  end loop;
  return v_count;
end;
$$;
select cron.schedule('discord-role-queue', '* * * * *', 'select private.discord_queue_tick()');

create or replace function private.discord_set_role(p_user uuid, p_add boolean, p_discord_id text default null) returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_settings record;
  v_discord text := p_discord_id;
  v_status integer;
  v_outcome text;
begin
  if not private.discord_configured() then
    return 'not_set_up';
  end if;
  if v_discord is null then
    select provider_id into v_discord from auth.identities where user_id = p_user and provider = 'discord' limit 1;
  end if;
  if v_discord is null or v_discord !~ '^[0-9]{17,20}$' then
    return 'no_discord';
  end if;
  select discord_guild_id, discord_role_id into v_settings from private.site_settings where id;
  v_status := private.discord_request(case when p_add then 'PUT' else 'DELETE' end,
    format('/guilds/%s/members/%s/roles/%s', v_settings.discord_guild_id, v_discord, v_settings.discord_role_id));
  v_outcome := case when v_status in (200, 204) then 'done' when v_status = 404 then 'not_in_server' else 'error' end;
  insert into private.discord_role_syncs (user_id, action, outcome, http_status)
  values (p_user, case when p_add then 'add' else 'remove' end, v_outcome, nullif(v_status, 0));
  if p_add then
    insert into private.discord_role_state (user_id, status, updated_at) values (p_user, v_outcome, now())
    on conflict (user_id) do update set status = excluded.status, updated_at = now();
  else
    delete from private.discord_role_state where user_id = p_user;
  end if;
  return v_outcome;
end;
$$;

create or replace function public.discord_role_status() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  return jsonb_build_object(
    'configured', private.discord_configured(),
    'has_discord', exists (select 1 from auth.identities where user_id = v_uid and provider = 'discord'),
    'last_outcome', (select outcome from private.discord_role_syncs where user_id = v_uid order by created_at desc limit 1),
    'state', (select status from private.discord_role_state where user_id = v_uid),
    'queued_at', (select queued_at from private.discord_role_state where user_id = v_uid));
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
    'milestones', coalesce((select jsonb_agg(jsonb_build_object('milestone', c.name, 'earned_at', e.earned_at) order by c.sort)
                              from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                             where e.user_id = v_uid and c.kind = 'milestone'), '[]'::jsonb),
    'display_settings', (select to_jsonb(s) - 'user_id' from public.member_settings s where s.user_id = v_uid),
    'topic_votes', coalesce((select jsonb_agg(jsonb_build_object('topic', t.title, 'topic_status', t.status, 'voted_at', v.created_at) order by v.created_at)
                               from public.topic_votes v join public.topics t on t.id = v.topic_id where v.user_id = v_uid), '[]'::jsonb),
    'discord_role_syncs', coalesce((select jsonb_agg(jsonb_build_object('action', s.action, 'outcome', s.outcome, 'at', s.created_at) order by s.created_at)
                                      from private.discord_role_syncs s where s.user_id = v_uid), '[]'::jsonb),
    'discord_role_state', (select jsonb_build_object('status', s.status, 'queued_at', s.queued_at, 'updated_at', s.updated_at)
                             from private.discord_role_state s where s.user_id = v_uid),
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
    'site_settings', (select to_jsonb(s) from private.site_settings s where s.id),
    'topics', coalesce((select jsonb_agg(to_jsonb(t) order by t.created_at) from public.topics t), '[]'::jsonb),
    'topic_votes', coalesce((select jsonb_agg(to_jsonb(v) order by v.created_at) from public.topic_votes v), '[]'::jsonb),
    'discord_role_syncs', coalesce((select jsonb_agg(to_jsonb(s) order by s.created_at) from private.discord_role_syncs s), '[]'::jsonb),
    'discord_role_state', coalesce((select jsonb_agg(to_jsonb(s) order by s.updated_at) from private.discord_role_state s), '[]'::jsonb),
    'audit_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.audit_log l), '[]'::jsonb));
  perform private.audit('everything_exported', null);
  return jsonb_strip_nulls(v_result);
end;
$$;

revoke execute on all functions in schema private from public, anon, authenticated;
revoke all on function public.discord_role_status() from public, anon, authenticated;
grant execute on function public.discord_role_status() to authenticated;
