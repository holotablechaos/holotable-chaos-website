-- Episode comments with ONE level of replies, likes, reports and admin moderation.
--
-- * Anyone (signed out too) can read comments, but only through the read functions below, which
--   never return the text of hidden comments to non-admins. The tables themselves are not readable
--   by signed-out visitors.
-- * Signed-in, non-banned listeners can post. A reply's parent must be a top-level comment on the
--   same episode, so a reply to a reply is refused by the database whatever the client sends.
--   "Replying to <name>" (reply_to_user) is display text only and never creates another level.
-- * Authors can edit their own comment (marked "edited") while it is visible. There is no delete
--   for authors; account deletion handles their comments (see delete_my_account below).
-- * The blocked-words filter, the 1000-character guard, rate limits and bans apply.
-- * Admins can hide/restore (readers then see "removed by a moderator"), delete, dismiss reports and
--   ban the author. Every action is audited without the comment text. New reports post a Discord
--   admin alert with only the type and the reporter's display name.

create table public.comments (
  id uuid primary key default gen_random_uuid(),
  episode integer not null check (episode between 1 and 9999),
  parent_id uuid references public.comments (id) on delete cascade,
  user_id uuid references auth.users (id) on delete set null,
  reply_to_user uuid references auth.users (id) on delete set null,
  body text not null default '' check (char_length(body) <= 1000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  edited_at timestamptz,
  deleted_at timestamptz,
  hidden_at timestamptz,
  hidden_by uuid references auth.users (id) on delete set null,
  constraint comments_body_present check (deleted_at is not null or char_length(btrim(body)) >= 1),
  constraint comments_reply_to_only_on_replies check (reply_to_user is null or parent_id is not null),
  constraint comments_not_own_parent check (parent_id is distinct from id)
);
-- Chat-style paging: newest top-level comments first by (created_at, id), replies oldest first.
create index comments_top_level on public.comments (episode, created_at desc, id desc) where parent_id is null;
create index comments_replies on public.comments (parent_id, created_at, id) where parent_id is not null;
create index comments_by_user on public.comments (user_id);
create index comments_recent on public.comments (created_at desc, id desc);

create table public.comment_likes (
  comment_id uuid not null references public.comments (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (comment_id, user_id)
);
create index comment_likes_by_user on public.comment_likes (user_id);

create table public.comment_reports (
  id uuid primary key default gen_random_uuid(),
  comment_id uuid not null references public.comments (id) on delete cascade,
  reporter_id uuid not null references auth.users (id) on delete cascade,
  reason text check (reason is null or char_length(reason) between 1 and 300),
  status text not null default 'open' check (status in ('open', 'dismissed', 'actioned')),
  created_at timestamptz not null default now(),
  resolved_at timestamptz,
  resolved_by uuid references auth.users (id) on delete set null,
  unique (comment_id, reporter_id)
);
create index comment_reports_queue on public.comment_reports (status, created_at desc);
create index comment_reports_by_reporter on public.comment_reports (reporter_id);

-- ---------------------------------------------------------------------------
-- Write rules
-- ---------------------------------------------------------------------------
create function private.before_comment_write() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_system boolean := coalesce(current_setting('app.comment_system_change', true), '') = 'on';
  v_parent record;
begin
  if v_system then
    new.updated_at := now();
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.body := btrim(new.body);
    if auth.uid() is not null then
      new.created_at := clock_timestamp();
      new.edited_at := null;
      new.deleted_at := null;
      new.hidden_at := null;
      new.hidden_by := null;
    end if;
    if new.parent_id is not null then
      select c.id, c.episode, c.parent_id, c.hidden_at, c.deleted_at, c.user_id into v_parent
        from public.comments c where c.id = new.parent_id;
      if v_parent.id is null then
        raise exception 'That comment no longer exists.' using errcode = 'P0001', hint = 'comment_missing';
      end if;
      if v_parent.parent_id is not null then
        raise exception 'Replies can only go one level deep. Reply to the original comment instead.'
          using errcode = 'P0001', hint = 'reply_depth';
      end if;
      if v_parent.hidden_at is not null or v_parent.deleted_at is not null or v_parent.user_id is null then
        raise exception 'This comment can no longer be replied to.' using errcode = 'P0001', hint = 'reply_closed';
      end if;
      new.episode := v_parent.episode;
      -- "Replying to" may only name someone who wrote in this thread; anything else is dropped.
      if new.reply_to_user is not null and not exists (
           select 1 from public.comments t
            where (t.id = new.parent_id or t.parent_id = new.parent_id) and t.user_id = new.reply_to_user) then
        new.reply_to_user := null;
      end if;
    else
      new.reply_to_user := null;
    end if;
  else
    -- Listeners can only update the text (column privilege). An update that leaves the text alone is
    -- the database's own clean-up when an account is deleted (author or "replying to" set to null).
    if new.body is not distinct from old.body then
      return new;
    end if;
    new.id := old.id;
    new.episode := old.episode;
    new.parent_id := old.parent_id;
    new.user_id := old.user_id;
    new.reply_to_user := old.reply_to_user;
    new.created_at := old.created_at;
    new.deleted_at := old.deleted_at;
    new.hidden_at := old.hidden_at;
    new.hidden_by := old.hidden_by;
    if old.hidden_at is not null or old.deleted_at is not null then
      raise exception 'This comment can no longer be edited.' using errcode = 'P0001', hint = 'comment_locked';
    end if;
    new.body := btrim(new.body);
    if new.body is not distinct from old.body then
      new.edited_at := old.edited_at;
      new.updated_at := old.updated_at;
      return new;
    end if;
    new.edited_at := now();
  end if;
  if private.contains_blocked_word(new.body) then
    raise exception 'That text isn''t allowed. Please reword it.' using errcode = 'P0001', hint = 'blocked_text';
  end if;
  perform private.enforce_rate_limit('comment', 30, interval '1 hour');
  new.updated_at := now();
  return new;
end;
$$;
create trigger before_comment_write before insert or update on public.comments
  for each row execute function private.before_comment_write();

create function private.before_like_insert() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_comment record;
begin
  select c.user_id, c.hidden_at, c.deleted_at into v_comment from public.comments c where c.id = new.comment_id;
  if not found or v_comment.hidden_at is not null or v_comment.deleted_at is not null or v_comment.user_id is null then
    raise exception 'This comment can''t be liked.' using errcode = 'P0001', hint = 'like_closed';
  end if;
  if v_comment.user_id = new.user_id then
    raise exception 'You can''t like your own comment.' using errcode = 'P0001', hint = 'own_comment';
  end if;
  new.created_at := now();
  perform private.enforce_rate_limit('comment_like', 200, interval '1 hour');
  return new;
end;
$$;
create trigger before_like_insert before insert on public.comment_likes
  for each row execute function private.before_like_insert();

create function private.before_report_write() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_comment record;
begin
  if tg_op = 'UPDATE' then
    return new;  -- listeners have no update privilege; only the admin functions and clean-ups change reports
  end if;
  select c.user_id, c.deleted_at into v_comment from public.comments c where c.id = new.comment_id;
  if not found or v_comment.deleted_at is not null or v_comment.user_id is null then
    raise exception 'That comment no longer exists.' using errcode = 'P0001', hint = 'comment_missing';
  end if;
  if v_comment.user_id = new.reporter_id then
    raise exception 'You can''t report your own comment.' using errcode = 'P0001', hint = 'own_comment';
  end if;
  new.reason := nullif(btrim(coalesce(new.reason, '')), '');
  new.status := 'open';
  new.created_at := now();
  new.resolved_at := null;
  new.resolved_by := null;
  perform private.enforce_rate_limit('comment_report', 10, interval '1 hour');
  return new;
end;
$$;
create trigger before_report_write before insert or update on public.comment_reports
  for each row execute function private.before_report_write();

create function private.after_report_insert() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform private.notify_admins(format('New comment report from %s. Review: https://holotablechaos.com/admin/index.html#reports',
    private.discord_plain(private.display_name_for(new.reporter_id))));
  return null;
end;
$$;
create trigger after_report_insert after insert on public.comment_reports
  for each row execute function private.after_report_insert();

-- ---------------------------------------------------------------------------
-- Row-level security: writes only; reading goes through the functions below.
-- ---------------------------------------------------------------------------
alter table public.comments enable row level security;
alter table public.comment_likes enable row level security;
alter table public.comment_reports enable row level security;
revoke all on public.comments, public.comment_likes, public.comment_reports from anon, authenticated;
grant select, insert on public.comments to authenticated;
grant update (body) on public.comments to authenticated;
grant select, insert, delete on public.comment_likes to authenticated;
grant select, insert on public.comment_reports to authenticated;

create policy "Read your own comments; admins read all" on public.comments for select to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin()));
create policy "Post comments unless banned" on public.comments for insert to authenticated
  with check (user_id = (select auth.uid()) and not (select public.is_banned()));
create policy "Edit your own comments unless banned" on public.comments for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and not (select public.is_banned()));
-- No delete policy: authors can't delete; admins delete through admin_delete_comment (audited).

create policy "Read your own likes" on public.comment_likes for select to authenticated
  using (user_id = (select auth.uid()));
create policy "Like unless banned" on public.comment_likes for insert to authenticated
  with check (user_id = (select auth.uid()) and not (select public.is_banned()));
create policy "Remove your own likes" on public.comment_likes for delete to authenticated
  using (user_id = (select auth.uid()));

create policy "Read your own reports; admins read all" on public.comment_reports for select to authenticated
  using (reporter_id = (select auth.uid()) or (select public.is_admin()));
create policy "Report unless banned" on public.comment_reports for insert to authenticated
  with check (reporter_id = (select auth.uid()) and not (select public.is_banned()));

-- ---------------------------------------------------------------------------
-- Reading (signed out too). Hidden and deleted comments keep their place but lose their text and
-- author for everyone except admins.
-- ---------------------------------------------------------------------------
create function private.comment_json(p_id uuid, p_viewer uuid, p_admin boolean)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', c.id, 'episode', c.episode, 'parent_id', c.parent_id, 'created_at', c.created_at,
    'edited', c.edited_at is not null,
    'state', case when c.deleted_at is not null or c.user_id is null then 'deleted'
                  when c.hidden_at is not null then 'hidden' else 'visible' end,
    'body', case when c.deleted_at is null and c.user_id is not null and (c.hidden_at is null or p_admin) then c.body end,
    'author', case when c.deleted_at is null and c.user_id is not null and (c.hidden_at is null or p_admin)
                   then private.member_card(c.user_id) end,
    'reply_to', case when c.reply_to_user is not null and c.deleted_at is null and (c.hidden_at is null or p_admin)
                     then private.display_name_for(c.reply_to_user) end,
    'likes', (select count(*) from public.comment_likes l where l.comment_id = c.id),
    'liked', p_viewer is not null and exists (select 1 from public.comment_likes l where l.comment_id = c.id and l.user_id = p_viewer),
    'reported', p_viewer is not null and exists (select 1 from public.comment_reports r where r.comment_id = c.id and r.reporter_id = p_viewer),
    'mine', p_viewer is not null and c.user_id = p_viewer,
    'replyable', c.parent_id is null and c.deleted_at is null and c.hidden_at is null and c.user_id is not null)
  from public.comments c where c.id = p_id;
$$;

-- One page of replies, oldest first, after a cursor.
create function private.comment_replies_json(p_parent uuid, p_after_created timestamptz, p_after_id uuid, p_limit integer,
                                             p_viewer uuid, p_admin boolean)
returns jsonb language sql stable security definer set search_path = '' as $$
  with page as (
    select r.id, r.created_at from public.comments r
     where r.parent_id = p_parent
       and (p_after_created is null or (r.created_at, r.id) > (p_after_created, p_after_id))
     order by r.created_at, r.id
     limit p_limit + 1)
  select jsonb_build_object(
    'replies', coalesce((select jsonb_agg(private.comment_json(p.id, p_viewer, p_admin) order by p.created_at, p.id)
                           from (select * from page order by created_at, id limit p_limit) p), '[]'::jsonb),
    'has_more', (select count(*) from page) > p_limit);
$$;

-- The latest top-level comments on an episode before a cursor, returned oldest first, each with its
-- reply count and its first replies.
create function public.episode_comments(p_episode integer, p_before_created timestamptz default null,
                                        p_before_id uuid default null, p_limit integer default 20)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_viewer uuid := auth.uid();
  v_admin boolean := v_viewer is not null and public.is_admin();
  v_limit integer := least(greatest(coalesce(p_limit, 20), 1), 50);
begin
  return (
    with page as (
      select c.id, c.created_at from public.comments c
       where c.episode = p_episode and c.parent_id is null
         and (p_before_created is null or (c.created_at, c.id) < (p_before_created, p_before_id))
       order by c.created_at desc, c.id desc
       limit v_limit + 1)
    select jsonb_build_object(
      'episode', p_episode,
      'has_older', (select count(*) from page) > v_limit,
      'comments', coalesce((
        select jsonb_agg(private.comment_json(p.id, v_viewer, v_admin)
                         || jsonb_build_object('reply_count', (select count(*) from public.comments r where r.parent_id = p.id))
                         || private.comment_replies_json(p.id, null, null, 3, v_viewer, v_admin)
                         order by p.created_at, p.id)
          from (select * from page order by created_at desc, id desc limit v_limit) p), '[]'::jsonb)));
end;
$$;

create function public.comment_replies(p_parent uuid, p_after_created timestamptz, p_after_id uuid, p_limit integer default 10)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_viewer uuid := auth.uid();
begin
  return private.comment_replies_json(p_parent, p_after_created, p_after_id, least(greatest(coalesce(p_limit, 10), 1), 50),
                                      v_viewer, v_viewer is not null and public.is_admin());
end;
$$;

-- One comment in the same shape (used right after posting or editing).
create function public.comment_item(p_comment uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_viewer uuid := auth.uid();
begin
  return private.comment_json(p_comment, v_viewer, v_viewer is not null and public.is_admin());
end;
$$;

-- The latest visible comments on every episode, for the static copy built into the episode pages at
-- deploy time (shown when JavaScript is off). Signed-out view only: never hidden text.
create function public.episode_comments_snapshot()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_object_agg(e.episode::text, public.episode_comments(e.episode, null, null, 20)), '{}'::jsonb)
    from (select distinct c.episode from public.comments c where c.parent_id is null) e;
$$;

-- ---------------------------------------------------------------------------
-- Admin moderation (newest first)
-- ---------------------------------------------------------------------------
create function private.admin_comment_json(p_id uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select private.comment_json(c.id, auth.uid(), true)
         || jsonb_build_object(
              'author', case when c.user_id is not null then private.member_card(c.user_id) end,
              'author_banned', exists (select 1 from public.bans b where b.user_id = c.user_id and (b.expires_at is null or b.expires_at > now())),
              'hidden_at', c.hidden_at,
              'open_reports', (select count(*) from public.comment_reports r where r.comment_id = c.id and r.status = 'open'),
              'reply_count', (select count(*) from public.comments r where r.parent_id = c.id))
    from public.comments c where c.id = p_id;
$$;

create function public.admin_comments(p_filter text default 'all', p_before_created timestamptz default null,
                                      p_before_id uuid default null, p_limit integer default 50)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 100);
begin
  perform private.require_admin();
  return (
    with page as (
      select c.id, c.created_at from public.comments c
       where (p_before_created is null or (c.created_at, c.id) < (p_before_created, p_before_id))
         and (coalesce(p_filter, 'all') = 'all'
              or (p_filter = 'hidden' and c.hidden_at is not null)
              or (p_filter = 'reported' and exists (select 1 from public.comment_reports r where r.comment_id = c.id and r.status = 'open')))
       order by c.created_at desc, c.id desc
       limit v_limit + 1)
    select jsonb_build_object(
      'has_more', (select count(*) from page) > v_limit,
      'comments', coalesce((select jsonb_agg(private.admin_comment_json(p.id) order by p.created_at desc, p.id desc)
                              from (select * from page order by created_at desc, id desc limit v_limit) p), '[]'::jsonb)));
end;
$$;

create function public.admin_comment_reports(p_status text default 'open')
returns setof jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.require_admin();
  return query
    select jsonb_build_object('id', r.id, 'reason', r.reason, 'status', r.status, 'created_at', r.created_at,
                              'resolved_at', r.resolved_at, 'reporter', private.member_card(r.reporter_id),
                              'comment', private.admin_comment_json(r.comment_id))
      from public.comment_reports r
     where p_status is null or r.status = p_status
     order by r.created_at desc
     limit 200;
end;
$$;

create function public.admin_hide_comment(p_comment uuid, p_hidden boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
begin
  perform private.require_admin();
  select id, user_id, episode, hidden_at into v_row from public.comments where id = p_comment;
  if v_row.id is null then
    raise exception 'No comment with that id.' using errcode = 'P0001';
  end if;
  perform set_config('app.comment_system_change', 'on', true);
  update public.comments set hidden_at = case when p_hidden then coalesce(hidden_at, now()) end,
                             hidden_by = case when p_hidden then auth.uid() end
   where id = p_comment;
  perform set_config('app.comment_system_change', 'off', true);
  if p_hidden then
    perform set_config('app.comment_admin_change', 'on', true);
    update public.comment_reports set status = 'actioned', resolved_at = now(), resolved_by = auth.uid()
     where comment_id = p_comment and status = 'open';
    perform set_config('app.comment_admin_change', 'off', true);
  end if;
  perform private.audit(case when p_hidden then 'comment_hidden' else 'comment_restored' end, v_row.user_id,
    jsonb_build_object('comment_id', p_comment, 'episode', v_row.episode));
end;
$$;

create function public.admin_delete_comment(p_comment uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
  v_replies integer;
begin
  perform private.require_admin();
  select id, user_id, episode, parent_id into v_row from public.comments where id = p_comment;
  if v_row.id is null then
    raise exception 'No comment with that id.' using errcode = 'P0001';
  end if;
  select count(*) into v_replies from public.comments where parent_id = p_comment;
  delete from public.comments where id = p_comment;  -- replies, likes and reports go with it
  perform private.audit('comment_deleted', v_row.user_id,
    jsonb_build_object('comment_id', p_comment, 'episode', v_row.episode, 'was_reply', v_row.parent_id is not null,
                       'replies_deleted', v_replies));
end;
$$;

create function public.admin_dismiss_report(p_report uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
begin
  perform private.require_admin();
  select r.id, r.comment_id, r.status, c.user_id into v_row
    from public.comment_reports r left join public.comments c on c.id = r.comment_id where r.id = p_report;
  if v_row.id is null then
    raise exception 'No report with that id.' using errcode = 'P0001';
  end if;
  perform set_config('app.comment_admin_change', 'on', true);
  update public.comment_reports set status = 'dismissed', resolved_at = now(), resolved_by = auth.uid() where id = p_report;
  perform set_config('app.comment_admin_change', 'off', true);
  perform private.audit('comment_report_dismissed', v_row.user_id, jsonb_build_object('report_id', p_report, 'comment_id', v_row.comment_id));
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
    'comment_reports_open', (select count(*) from public.comment_reports where status = 'open'));
end;
$$;

-- ---------------------------------------------------------------------------
-- Account deletion: the person's replies and likes go; a top-level comment of theirs that has
-- replies from others becomes "[deleted]" (no text, no author) so the replies keep their thread;
-- one without replies is removed. Their reports are removed too.
-- ---------------------------------------------------------------------------
create function private.remove_comments_of(p_user uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  delete from public.comments where user_id = p_user and parent_id is not null;
  perform set_config('app.comment_system_change', 'on', true);
  update public.comments c
     set body = '', deleted_at = now(), user_id = null, edited_at = null, hidden_at = null, hidden_by = null
   where c.user_id = p_user and c.parent_id is null
     and exists (select 1 from public.comments r where r.parent_id = c.id);
  perform set_config('app.comment_system_change', 'off', true);
  delete from public.comment_reports r
   using public.comments c where c.id = r.comment_id and c.deleted_at is not null and c.user_id is null;
  delete from public.comments where user_id = p_user and parent_id is null;
end;
$$;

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
  perform private.remove_comments_of(v_uid);
  delete from private.rate_limit_hits where user_id = v_uid;
  delete from auth.users where id = v_uid;  -- cascades to profile, switches, role, ban, likes, reports
end;
$$;

-- ---------------------------------------------------------------------------
-- Exports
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
    'comments', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'episode', c.episode, 'reply_to_comment', c.parent_id,
                                   'comment', c.body, 'created_at', c.created_at, 'edited_at', c.edited_at,
                                   'hidden_by_moderator', c.hidden_at is not null) order by c.created_at)
                            from public.comments c where c.user_id = v_uid), '[]'::jsonb),
    'comment_likes', coalesce((select jsonb_agg(jsonb_build_object('comment_id', l.comment_id, 'created_at', l.created_at) order by l.created_at)
                                 from public.comment_likes l where l.user_id = v_uid), '[]'::jsonb),
    'comment_reports', coalesce((select jsonb_agg(jsonb_build_object('comment_id', r.comment_id, 'reason', r.reason, 'status', r.status,
                                     'created_at', r.created_at) order by r.created_at)
                                   from public.comment_reports r where r.reporter_id = v_uid), '[]'::jsonb),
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
    'comments', coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at) from public.comments c), '[]'::jsonb),
    'comment_likes', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.comment_likes l), '[]'::jsonb),
    'comment_reports', coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at) from public.comment_reports r), '[]'::jsonb),
    'audit_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.audit_log l), '[]'::jsonb));
  perform private.audit('everything_exported', null);
  return jsonb_strip_nulls(v_result);
end;
$$;

-- ---------------------------------------------------------------------------
-- Function permissions
-- ---------------------------------------------------------------------------
revoke execute on all functions in schema private from public, anon, authenticated;
revoke all on function public.episode_comments(integer, timestamptz, uuid, integer), public.comment_replies(uuid, timestamptz, uuid, integer),
  public.comment_item(uuid), public.episode_comments_snapshot(),
  public.admin_comments(text, timestamptz, uuid, integer), public.admin_comment_reports(text), public.admin_hide_comment(uuid, boolean),
  public.admin_delete_comment(uuid), public.admin_dismiss_report(uuid) from public, anon, authenticated;
-- Reading comments works signed out.
grant execute on function public.episode_comments(integer, timestamptz, uuid, integer), public.comment_replies(uuid, timestamptz, uuid, integer),
  public.comment_item(uuid), public.episode_comments_snapshot() to anon, authenticated;
-- Admin functions check the role themselves.
grant execute on function public.admin_comments(text, timestamptz, uuid, integer), public.admin_comment_reports(text),
  public.admin_hide_comment(uuid, boolean), public.admin_delete_comment(uuid), public.admin_dismiss_report(uuid) to authenticated;
