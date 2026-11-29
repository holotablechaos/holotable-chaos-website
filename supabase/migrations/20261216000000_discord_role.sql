-- Phase 4, Part E: the Discord "Site Member" role (plumbing only; switched off until set up).
--
-- A signed-in listener who connected Discord and is in the show's server can get a "Site Member" role
-- from the show's bot, and loses it when they delete their account or disconnect Discord.
-- * The bot token lives only in Supabase Vault (secret name: discord_bot_token), like the admin webhook.
--   It is read inside the database at call time and is never stored in a table, logged or returned.
-- * The server and role IDs live in the private settings row (private.site_settings).
-- * Until the token and both IDs are set, everything skips quietly: no request is ever made.
-- * Calls are synchronous (the http extension) so "Sync my role" can say what happened. They are
--   rate limited, and a scheduled job re-syncs a few people an hour.
-- * Tests replace private.discord_request() with a fake; nothing ever calls Discord during tests.

create extension if not exists http with schema extensions;

alter table private.site_settings
  add column discord_guild_id text check (discord_guild_id is null or discord_guild_id ~ '^[0-9]{17,20}$'),
  add column discord_role_id text check (discord_role_id is null or discord_role_id ~ '^[0-9]{17,20}$');

-- What happened, for the account page and the re-sync job. No token, no response bodies.
create table private.discord_role_syncs (
  id bigserial primary key,
  user_id uuid references auth.users (id) on delete set null,
  action text not null check (action in ('add', 'remove')),
  outcome text not null check (outcome in ('done', 'not_in_server', 'error')),
  http_status integer,
  created_at timestamptz not null default now()
);
create index discord_role_syncs_user on private.discord_role_syncs (user_id, created_at desc);
alter table private.discord_role_syncs enable row level security;
revoke all on private.discord_role_syncs from public, anon, authenticated;

create function private.discord_configured() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.site_settings where id and discord_guild_id is not null and discord_role_id is not null)
     and exists (select 1 from vault.decrypted_secrets where name = 'discord_bot_token' and coalesce(decrypted_secret, '') <> '');
$$;

-- The one place that talks to Discord. Returns the HTTP status (0 if the call failed). Tests replace it.
create function private.discord_request(p_method text, p_path text) returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_token text;
  v_status integer;
begin
  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'discord_bot_token';
  if coalesce(v_token, '') = '' then
    return 0;
  end if;
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '5000');
  select status into v_status from extensions.http((p_method, 'https://discord.com/api/v10' || p_path,
    array[extensions.http_header('Authorization', 'Bot ' || v_token), extensions.http_header('X-Audit-Log-Reason', 'Holotable Chaos site member role')],
    'application/json', '')::extensions.http_request);
  return coalesce(v_status, 0);
exception when others then
  return 0;  -- never let Discord being down break anything else
end;
$$;

-- Add or remove the role for one person. Returns 'not_set_up', 'no_discord', 'done', 'not_in_server' or 'error'.
create function private.discord_set_role(p_user uuid, p_add boolean, p_discord_id text default null) returns text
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
  return v_outcome;
end;
$$;

-- ---------------------------------------------------------------------------
-- What the site calls
-- ---------------------------------------------------------------------------
create function public.discord_role_status() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  return jsonb_build_object(
    'configured', private.discord_configured(),
    'has_discord', exists (select 1 from auth.identities where user_id = v_uid and provider = 'discord'),
    'last_outcome', (select outcome from private.discord_role_syncs where user_id = v_uid order by created_at desc limit 1));
end;
$$;

create function public.sync_my_discord_role() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  if not private.discord_configured() then
    return jsonb_build_object('result', 'not_set_up');
  end if;
  perform private.enforce_rate_limit('discord_sync', 5, interval '1 hour');
  return jsonb_build_object('result', private.discord_set_role(v_uid, true));
end;
$$;

-- Disconnecting Discord removes the role (quietly; does nothing until set up).
create function private.after_discord_identity_removed() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if old.provider = 'discord' then
    begin
      perform private.discord_set_role(old.user_id, false, old.provider_id);
    exception when others then
      null;
    end;
  end if;
  return null;
end;
$$;
create trigger discord_role_on_disconnect after delete on auth.identities
  for each row execute function private.after_discord_identity_removed();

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
  perform private.remove_comments_of(v_uid);
  delete from private.rate_limit_hits where user_id = v_uid;
  delete from auth.users where id = v_uid;  -- cascades to profile, switches, role, ban, likes, reports
end;
$$;

-- Low-rate re-sync: up to 10 people an hour who have Discord and haven't been synced for a day.
create function private.discord_resync_tick() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
  v_count integer := 0;
begin
  if not private.discord_configured() then
    return 0;
  end if;
  for v_row in
    select i.user_id, i.provider_id from auth.identities i join auth.users u on u.id = i.user_id
     where i.provider = 'discord' and u.deleted_at is null and not private.is_banned_user(i.user_id)
       and not exists (select 1 from private.discord_role_syncs s where s.user_id = i.user_id and s.created_at > now() - interval '1 day')
     order by (select max(s.created_at) from private.discord_role_syncs s where s.user_id = i.user_id) nulls first
     limit 10
  loop
    perform private.discord_set_role(v_row.user_id, true, v_row.provider_id);
    v_count := v_count + 1;
  end loop;
  delete from private.discord_role_syncs where created_at < now() - interval '90 days';
  return v_count;
end;
$$;
select cron.schedule('discord-role-resync', '29 * * * *', 'select private.discord_resync_tick()');

revoke execute on all functions in schema private from public, anon, authenticated;
revoke all on function public.discord_role_status(), public.sync_my_discord_role() from public, anon, authenticated;
grant execute on function public.discord_role_status(), public.sync_my_discord_role() to authenticated;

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
    'topic_votes', coalesce((select jsonb_agg(jsonb_build_object('topic', t.title, 'topic_status', t.status, 'voted_at', v.created_at) order by v.created_at)
                               from public.topic_votes v join public.topics t on t.id = v.topic_id where v.user_id = v_uid), '[]'::jsonb),
    'discord_role_syncs', coalesce((select jsonb_agg(jsonb_build_object('action', s.action, 'outcome', s.outcome, 'at', s.created_at) order by s.created_at)
                                      from private.discord_role_syncs s where s.user_id = v_uid), '[]'::jsonb),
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
    'audit_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.audit_log l), '[]'::jsonb));
  perform private.audit('everything_exported', null);
  return jsonb_strip_nulls(v_result);
end;
$$;
