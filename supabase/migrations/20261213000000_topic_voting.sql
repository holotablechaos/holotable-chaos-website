-- Phase 4, Part B: listeners vote on future episode topics.
--
-- * Only admins (and the owner) create, edit, close, reopen and delete topics, through audited
--   functions; titles and descriptions go through the blocked-words filter. Nothing is created here:
--   the list starts empty.
-- * Signed-in, non-banned listeners vote: one vote per topic, at most 3 active votes across open
--   topics, rate limited. A vote can be moved or removed while its topic is open; closed topics keep
--   their final count and refuse changes.
-- * Counts are visible to signed-in listeners; who voted is never shown to anyone (not even admins).

create table public.topics (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(title) between 1 and 120),
  description text check (description is null or char_length(description) between 1 and 500),
  status text not null default 'open' check (status in ('open', 'closed')),
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  closed_at timestamptz
);
create index topics_status on public.topics (status, created_at desc);

create table public.topic_votes (
  topic_id uuid not null references public.topics (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (topic_id, user_id)
);
create index topic_votes_by_user on public.topic_votes (user_id);

alter table public.topics enable row level security;
alter table public.topic_votes enable row level security;
revoke all on public.topics, public.topic_votes from anon, authenticated;
grant select, insert, delete on public.topic_votes to authenticated;
-- Topics are read through topic_list() (signed in) and changed through the admin functions.

create policy "See your own votes" on public.topic_votes for select to authenticated
  using (user_id = (select auth.uid()));
create policy "Vote unless banned" on public.topic_votes for insert to authenticated
  with check (user_id = (select auth.uid()) and not (select public.is_banned()));
-- Banned listeners are refused by the trigger below (with an error, not a silent no-op).
create policy "Remove your own votes" on public.topic_votes for delete to authenticated
  using (user_id = (select auth.uid()));

create function private.before_topic_vote() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_topic uuid := case when tg_op = 'DELETE' then old.topic_id else new.topic_id end;
  v_user uuid := case when tg_op = 'DELETE' then old.user_id else new.user_id end;
begin
  -- Deleting a topic removes its votes (cascade): let that through.
  if tg_op = 'DELETE' and not exists (select 1 from public.topics where id = v_topic) then
    return old;
  end if;
  if auth.uid() is not null then
    if public.is_banned() then
      raise exception 'permission denied' using errcode = '42501';
    end if;
    if not exists (select 1 from public.topics where id = v_topic and status = 'open') then
      raise exception 'Voting on this topic has closed.' using errcode = 'P0001', hint = 'topic_closed';
    end if;
    perform private.enforce_rate_limit('topic_vote', 60, interval '1 hour');
  end if;
  if tg_op = 'INSERT' then
    new.created_at := now();
    if (select count(*) from public.topic_votes v join public.topics t on t.id = v.topic_id
         where v.user_id = v_user and t.status = 'open') >= 3 then
      raise exception 'You can vote for up to 3 topics. Remove a vote to use it elsewhere.' using errcode = 'P0001', hint = 'vote_limit';
    end if;
    return new;
  end if;
  return old;
end;
$$;
create trigger before_topic_vote before insert or delete on public.topic_votes
  for each row execute function private.before_topic_vote();

-- Topics for the Community page. Titles and descriptions are public; vote counts, your own votes and
-- votes left are returned only to signed-in listeners. Nobody is ever told who voted.
create function public.topic_list() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    return jsonb_build_object('signed_in', false,
      'topics', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'title', t.title, 'description', t.description, 'status', t.status)
                           order by (t.status = 'open') desc, t.created_at) from public.topics t), '[]'::jsonb));
  end if;
  return jsonb_build_object(
    'signed_in', true,
    'votes_left', greatest(0, 3 - (select count(*) from public.topic_votes v join public.topics t on t.id = v.topic_id
                                    where v.user_id = v_uid and t.status = 'open')),
    'topics', coalesce((select jsonb_agg(jsonb_build_object(
                 'id', t.id, 'title', t.title, 'description', t.description, 'status', t.status, 'closed_at', t.closed_at,
                 'votes', (select count(*) from public.topic_votes v where v.topic_id = t.id),
                 'my_vote', exists (select 1 from public.topic_votes v where v.topic_id = t.id and v.user_id = v_uid))
               order by (t.status = 'open') desc, (select count(*) from public.topic_votes v where v.topic_id = t.id) desc, t.created_at)
               from public.topics t), '[]'::jsonb));
end;
$$;

-- Admin functions ---------------------------------------------------------------------------------
create function private.clean_topic_text(p_title text, p_description text, out o_title text, out o_description text)
language plpgsql stable security definer set search_path = '' as $$
begin
  o_title := btrim(coalesce(p_title, ''));
  o_description := nullif(btrim(coalesce(p_description, '')), '');
  if o_title = '' then
    raise exception 'Give the topic a title.' using errcode = 'P0001';
  end if;
  if char_length(o_title) > 120 or char_length(coalesce(o_description, '')) > 500 then
    raise exception 'That text is too long. Please shorten it.' using errcode = '22001', hint = 'too_long';
  end if;
  if private.contains_blocked_word(o_title) or private.contains_blocked_word(o_description) then
    raise exception 'That text isn''t allowed. Please reword it.' using errcode = 'P0001', hint = 'blocked_text';
  end if;
end;
$$;

create function public.admin_topics() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.require_admin();
  return coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'title', t.title, 'description', t.description, 'status', t.status,
                     'created_at', t.created_at, 'updated_at', t.updated_at, 'closed_at', t.closed_at,
                     'votes', (select count(*) from public.topic_votes v where v.topic_id = t.id))
                   order by (t.status = 'open') desc, t.created_at desc) from public.topics t), '[]'::jsonb);
end;
$$;

create function public.admin_create_topic(p_title text, p_description text default null) returns uuid
language plpgsql security definer set search_path = '' as $$
declare
  v_clean record;
  v_id uuid;
begin
  perform private.require_admin();
  select * into v_clean from private.clean_topic_text(p_title, p_description);
  insert into public.topics (title, description, created_by) values (v_clean.o_title, v_clean.o_description, auth.uid()) returning id into v_id;
  perform private.audit('topic_created', null, jsonb_build_object('topic_id', v_id));
  return v_id;
end;
$$;

create function public.admin_update_topic(p_topic uuid, p_title text, p_description text default null) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_clean record;
begin
  perform private.require_admin();
  select * into v_clean from private.clean_topic_text(p_title, p_description);
  update public.topics set title = v_clean.o_title, description = v_clean.o_description, updated_at = now() where id = p_topic;
  if not found then
    raise exception 'No topic with that id.' using errcode = 'P0001';
  end if;
  perform private.audit('topic_updated', null, jsonb_build_object('topic_id', p_topic));
end;
$$;

create function public.admin_set_topic_status(p_topic uuid, p_status text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform private.require_admin();
  if p_status is null or p_status not in ('open', 'closed') then
    raise exception 'Unknown status.' using errcode = 'P0001';
  end if;
  update public.topics set status = p_status, closed_at = case when p_status = 'closed' then now() end, updated_at = now() where id = p_topic;
  if not found then
    raise exception 'No topic with that id.' using errcode = 'P0001';
  end if;
  perform private.audit(case when p_status = 'closed' then 'topic_closed' else 'topic_reopened' end, null, jsonb_build_object('topic_id', p_topic));
end;
$$;

create function public.admin_delete_topic(p_topic uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_votes integer;
begin
  perform private.require_admin();
  select count(*) into v_votes from public.topic_votes where topic_id = p_topic;
  delete from public.topics where id = p_topic;
  if not found then
    raise exception 'No topic with that id.' using errcode = 'P0001';
  end if;
  perform private.audit('topic_deleted', null, jsonb_build_object('topic_id', p_topic, 'votes', v_votes));
end;
$$;

create or replace function public.admin_content_counts()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.require_admin();
  return jsonb_build_object(
    'answers', (select count(*) from public.qotw_answers),
    'answers_open_question', (select count(*) from public.qotw_answers a join public.qotw_questions q on q.episode = a.episode where q.closed_at is null),
    'roster_open', (select count(*) from public.roster_requests where status in ('received', 'queued', 'reviewed')),
    'roster_received', (select count(*) from public.roster_requests where status = 'received'),
    'feedback_received', (select count(*) from public.feedback where status = 'received'),
    'comments', (select count(*) from public.comments where deleted_at is null),
    'comment_reports_open', (select count(*) from public.comment_reports where status = 'open'),
    'topics_open', (select count(*) from public.topics where status = 'open'));
end;
$$;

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
    'audit_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.audit_log l), '[]'::jsonb));
  perform private.audit('everything_exported', null);
  return jsonb_strip_nulls(v_result);
end;
$$;

-- ---------------------------------------------------------------------------
-- Permissions
-- ---------------------------------------------------------------------------
revoke execute on all functions in schema private from public, anon, authenticated;
revoke all on function public.topic_list(), public.admin_topics(), public.admin_create_topic(text, text),
  public.admin_update_topic(uuid, text, text), public.admin_set_topic_status(uuid, text), public.admin_delete_topic(uuid)
  from public, anon, authenticated;
grant execute on function public.topic_list() to anon, authenticated;
grant execute on function public.admin_topics(), public.admin_create_topic(text, text), public.admin_update_topic(uuid, text, text),
  public.admin_set_topic_status(uuid, text), public.admin_delete_topic(uuid) to authenticated;
