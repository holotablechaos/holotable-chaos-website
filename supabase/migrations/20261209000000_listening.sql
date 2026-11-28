-- Listening features for signed-in listeners: synced playback progress, favorites, "listened" history
-- and a listen-later queue. Everything here is private to its owner: nobody else (not even admins or
-- the owner) can read it. Rows go away with the account. Banned listeners keep read access and can
-- remove entries, but cannot save new ones (the same rule as profiles and alert switches).

-- ---------------------------------------------------------------------------
-- Playback position per episode. The server sets updated_at on every save, so the most recent save
-- from any device wins. Importing a browser's old progress uses "insert, do nothing if present", so
-- it never overwrites synced data.
-- ---------------------------------------------------------------------------
create table public.episode_progress (
  user_id uuid not null references auth.users (id) on delete cascade,
  episode integer not null check (episode between 1 and 9999),
  position_seconds integer not null check (position_seconds between 0 and 86400),
  duration_seconds integer check (duration_seconds between 1 and 86400),
  updated_at timestamptz not null default now(),
  primary key (user_id, episode)
);

create function private.before_progress_write() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'UPDATE' then
    new.user_id := old.user_id;
    new.episode := old.episode;
  end if;
  new.updated_at := now();
  -- A save every 15 seconds of continuous listening is 240 an hour; this leaves room for several tabs.
  perform private.enforce_rate_limit('episode_progress', 600, interval '1 hour');
  return new;
end;
$$;
create trigger before_progress_write before insert or update on public.episode_progress
  for each row execute function private.before_progress_write();

alter table public.episode_progress enable row level security;
revoke all on public.episode_progress from anon, authenticated;
grant select, insert, update, delete on public.episode_progress to authenticated;

create policy "Read your own progress" on public.episode_progress for select to authenticated
  using (user_id = (select auth.uid()));
create policy "Save your own progress unless banned" on public.episode_progress for insert to authenticated
  with check (user_id = (select auth.uid()) and not (select public.is_banned()));
create policy "Update your own progress unless banned" on public.episode_progress for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and not (select public.is_banned()));
create policy "Clear your own progress" on public.episode_progress for delete to authenticated
  using (user_id = (select auth.uid()));

-- ---------------------------------------------------------------------------
-- Favorites, listened history and listen later share one table: one row per listener, list and episode.
-- "auto" marks a listened entry made automatically near the end of an episode.
-- ---------------------------------------------------------------------------
create table public.episode_lists (
  user_id uuid not null references auth.users (id) on delete cascade,
  list text not null check (list in ('favorite', 'listened', 'later')),
  episode integer not null check (episode between 1 and 9999),
  auto boolean not null default false,
  created_at timestamptz not null default now(),
  primary key (user_id, list, episode)
);
create index episode_lists_by_date on public.episode_lists (user_id, list, created_at desc);

create function private.before_list_insert() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  new.created_at := now();
  if new.list <> 'listened' then
    new.auto := false;
  end if;
  perform private.enforce_rate_limit('episode_list', 300, interval '1 hour');
  return new;
end;
$$;
create trigger before_list_insert before insert on public.episode_lists
  for each row execute function private.before_list_insert();

alter table public.episode_lists enable row level security;
revoke all on public.episode_lists from anon, authenticated;
grant select, insert, delete on public.episode_lists to authenticated;

create policy "Read your own lists" on public.episode_lists for select to authenticated
  using (user_id = (select auth.uid()));
create policy "Add to your own lists unless banned" on public.episode_lists for insert to authenticated
  with check (user_id = (select auth.uid()) and not (select public.is_banned()));
create policy "Remove from your own lists" on public.episode_lists for delete to authenticated
  using (user_id = (select auth.uid()));

-- ---------------------------------------------------------------------------
-- Exports (latest versions of both functions, with the new data added)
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
    'audit_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.audit_log l), '[]'::jsonb));
  perform private.audit('everything_exported', null);
  return jsonb_strip_nulls(v_result);
end;
$$;

revoke execute on all functions in schema private from public, anon, authenticated;
