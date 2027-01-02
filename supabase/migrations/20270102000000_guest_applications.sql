-- "Be a guest on the show": guest applications from signed-in listeners (the email route stays for everyone).
--
-- * A private table (no grants, no policies: nobody reads or writes it directly). Everything goes through
--   security-definer functions: submit, edit (only while "new"), withdraw (any time before "recorded"), and
--   "my applications" (which never returns the admin's private notes). Admins have their own functions.
-- * Statuses: new, contacted, scheduled (open) and recorded, declined, withdrawn. One open application per account.
-- * Text goes through public.check_text first (the same filter, rate limit and one-time approvals as roster requests,
--   feedback and comments), plus 3 submissions a day per account. Banned accounts are refused with the usual 42501.
-- * A link must be https and is shown to admins only; nothing here is public.
-- * A new application posts a short note (the applicant's name and topic only, no contact details) to the admin channel.
-- * Deleted with the account (foreign key cascade); included in "Download my data" (without admin notes) and in the
--   owner's "Export everything" (with them). Declined and withdrawn ones are deleted 12 months after their status last
--   changed, by a daily job.

create table private.guest_applications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  name text not null check (char_length(name) between 1 and 40),   -- the name rules allow 40
  in_game_name text check (in_game_name is null or char_length(in_game_name) between 1 and 40),
  topic text not null check (char_length(topic) between 1 and 1000),
  background text check (background is null or char_length(background) between 1 and 1000),
  availability text not null check (char_length(availability) between 1 and 1000),
  recording_setup text check (recording_setup is null or recording_setup in ('mic_quiet_room', 'phone_only', 'not_sure')),
  link text check (link is null or (char_length(link) <= 300 and link ~ '^https://[^\s<>"]+$')),
  extra text check (extra is null or char_length(extra) between 1 and 1000),
  status text not null default 'new' check (status in ('new', 'contacted', 'scheduled', 'recorded', 'declined', 'withdrawn')),
  admin_notes text check (admin_notes is null or char_length(admin_notes) <= 2000),
  status_changed_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index guest_applications_one_open on private.guest_applications (user_id) where status in ('new', 'contacted', 'scheduled');
create index guest_applications_status on private.guest_applications (status, created_at);
alter table private.guest_applications enable row level security;
revoke all on private.guest_applications from public, anon, authenticated;

-- The text filter knows the new kind (and allows up to 8 texts in one check: this form has more fields).
create or replace function public.check_text(p_kind text, p_texts text[] default '{}', p_names text[] default '{}')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
  v_action text;
  v_max integer;
  v_texts text[] := coalesce(p_texts, '{}');
  v_names text[] := coalesce(p_names, '{}');
  v_ok boolean;
begin
  select k.action, k.max into v_action, v_max
    from (values ('comment', 'comment', 30), ('qotw_answer', 'qotw_answer', 20), ('roster_request', 'roster_request', 10),
                 ('feedback', 'feedback', 10), ('profile', 'profile_write', 30),
                 ('guest_application', 'guest_application', 10)) k(kind, action, max)
   where k.kind = p_kind;
  if v_action is null then
    raise exception 'Unknown kind of text.' using errcode = 'P0001';
  end if;
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  if cardinality(v_texts) + cardinality(v_names) > 8 then
    raise exception 'Too many texts in one check.' using errcode = 'P0001';
  end if;
  -- Length isn't a list, so it is answered without counting.
  if exists (select 1 from unnest(v_texts || v_names) t where char_length(t) > 1000) then
    return jsonb_build_object('ok', false, 'reason', 'too_long');
  end if;
  perform private.enforce_rate_limit(v_action, v_max, interval '1 hour');  -- every check counts
  v_ok := not exists (select 1 from unnest(v_texts) t where private.contains_blocked_word(btrim(t)))
          and not exists (select 1 from unnest(v_names) n where btrim(n) <> '' and not private.name_allowed(v_uid, btrim(n)));
  delete from private.text_approvals where user_id = v_uid and expires_at <= now();
  if v_ok then
    insert into private.text_approvals (user_id, kind, text_hash, expires_at)
      select distinct v_uid, p_kind, md5(btrim(t)), now() + interval '15 minutes'
        from unnest(v_texts || v_names) t where t is not null and btrim(t) <> ''
    on conflict (user_id, kind, text_hash) do update set expires_at = excluded.expires_at;
  end if;
  return jsonb_build_object('ok', v_ok);
end;
$$;

-- ---------------------------------------------------------------------------
-- What the listener calls
-- ---------------------------------------------------------------------------
create function private.guest_view(p_row private.guest_applications) returns jsonb
language sql immutable set search_path = '' as $$
  select jsonb_build_object('id', p_row.id, 'name', p_row.name, 'in_game_name', p_row.in_game_name, 'topic', p_row.topic,
    'background', p_row.background, 'availability', p_row.availability, 'recording_setup', p_row.recording_setup, 'link', p_row.link,
    'extra', p_row.extra, 'status', p_row.status, 'status_changed_at', p_row.status_changed_at, 'created_at', p_row.created_at,
    'updated_at', p_row.updated_at);
$$;

-- Cleans and checks the fields from the page. Raises a plain message for anything invalid.
create function private.guest_clean(p jsonb) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare
  v jsonb := jsonb_build_object(
    'name', btrim(coalesce(p ->> 'name', '')),
    'in_game_name', nullif(btrim(coalesce(p ->> 'in_game_name', '')), ''),
    'topic', btrim(coalesce(p ->> 'topic', '')),
    'background', nullif(btrim(coalesce(p ->> 'background', '')), ''),
    'availability', btrim(coalesce(p ->> 'availability', '')),
    'recording_setup', nullif(btrim(coalesce(p ->> 'recording_setup', '')), ''),
    'link', nullif(btrim(coalesce(p ->> 'link', '')), ''),
    'extra', nullif(btrim(coalesce(p ->> 'extra', '')), ''));
begin
  if v ->> 'name' = '' or v ->> 'topic' = '' or v ->> 'availability' = '' then
    raise exception 'Please fill in the required fields.' using errcode = 'P0001', hint = 'guest_required';
  end if;
  if char_length(v ->> 'name') > 40 or char_length(coalesce(v ->> 'in_game_name', '')) > 40
     or char_length(v ->> 'topic') > 1000 or char_length(coalesce(v ->> 'background', '')) > 1000
     or char_length(v ->> 'availability') > 1000 or char_length(coalesce(v ->> 'extra', '')) > 1000 then
    raise exception 'That text is too long. Please shorten it.' using errcode = 'P0001', hint = 'too_long';
  end if;
  if v ->> 'recording_setup' is not null and v ->> 'recording_setup' not in ('mic_quiet_room', 'phone_only', 'not_sure') then
    raise exception 'Choose one of the recording setups.' using errcode = 'P0001', hint = 'guest_setup';
  end if;
  if v ->> 'link' is not null and (char_length(v ->> 'link') > 300 or v ->> 'link' !~ '^https://[^\s<>"]+$') then
    raise exception 'Use a link that starts with https://.' using errcode = 'P0001', hint = 'guest_link';
  end if;
  return v;
end;
$$;

-- The texts the filter has to have approved (checked with check_text before saving).
create function private.guest_consume(p_kind text, p_new jsonb, p_old jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_keys text[] := array['name', 'in_game_name', 'topic', 'background', 'availability', 'extra'];
  v_texts text[] := '{}';
  k text;
begin
  foreach k in array v_keys loop
    if p_new ->> k is not null and p_new ->> k is distinct from (p_old ->> k) then
      v_texts := v_texts || (p_new ->> k);
    end if;
  end loop;
  if cardinality(v_texts) > 0 then
    perform private.consume_text_approvals(p_kind, v_texts);
  end if;
end;
$$;

create function public.my_guest_applications() returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  return query select private.guest_view(g) from private.guest_applications g where g.user_id = v_uid order by g.created_at desc;
end;
$$;

create function public.submit_guest_application(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
  v jsonb;
  v_row private.guest_applications%rowtype;
begin
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  v := private.guest_clean(p);
  perform private.guest_consume('guest_application', v, '{}'::jsonb);
  perform private.enforce_rate_limit('guest_submit', 3, interval '1 day');
  begin
    insert into private.guest_applications (user_id, name, in_game_name, topic, background, availability, recording_setup, link, extra)
    values (v_uid, v ->> 'name', v ->> 'in_game_name', v ->> 'topic', v ->> 'background', v ->> 'availability',
            v ->> 'recording_setup', v ->> 'link', v ->> 'extra')
    returning * into v_row;
  exception when unique_violation then
    raise exception 'You already have an open guest application.' using errcode = 'P0001', hint = 'guest_open';
  end;
  return private.guest_view(v_row);
end;
$$;

-- Edit: only while the status is "new".
create function public.update_guest_application(p_id uuid, p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
  v jsonb;
  v_old private.guest_applications%rowtype;
  v_row private.guest_applications%rowtype;
begin
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  select * into v_old from private.guest_applications where id = p_id and user_id = v_uid for update;
  if not found then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  if v_old.status <> 'new' then
    raise exception 'The crew has already been in touch, so this application can no longer be changed.' using errcode = 'P0001', hint = 'guest_locked';
  end if;
  v := private.guest_clean(p);
  perform private.guest_consume('guest_application', v, to_jsonb(v_old));
  perform private.enforce_rate_limit('guest_edit', 20, interval '1 hour');
  update private.guest_applications
     set name = v ->> 'name', in_game_name = v ->> 'in_game_name', topic = v ->> 'topic', background = v ->> 'background',
         availability = v ->> 'availability', recording_setup = v ->> 'recording_setup', link = v ->> 'link', extra = v ->> 'extra',
         updated_at = now()
   where id = p_id returning * into v_row;
  return private.guest_view(v_row);
end;
$$;

-- Withdraw: any time before "recorded" (banned accounts can still withdraw their own).
create function public.withdraw_guest_application(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
  v_row private.guest_applications%rowtype;
begin
  select * into v_row from private.guest_applications where id = p_id and user_id = v_uid for update;
  if not found then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  if v_row.status not in ('new', 'contacted', 'scheduled') then
    raise exception 'This application can no longer be withdrawn.' using errcode = 'P0001', hint = 'guest_closed';
  end if;
  update private.guest_applications set status = 'withdrawn', status_changed_at = now(), updated_at = now()
   where id = p_id returning * into v_row;
  return private.guest_view(v_row);
end;
$$;

-- The crew hears about each new application: the applicant's name and topic only.
create function private.after_guest_insert() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform private.notify_admins(format('New guest application from %s about: %s. Review: https://holotablechaos.com/admin/index.html#guests',
    private.discord_plain(left(new.name, 40)), private.discord_plain(left(regexp_replace(new.topic, '\s+', ' ', 'g'), 100))));
  return null;
end;
$$;
create trigger after_guest_insert after insert on private.guest_applications
  for each row execute function private.after_guest_insert();

-- ---------------------------------------------------------------------------
-- Admin
-- ---------------------------------------------------------------------------
create function public.admin_guest_applications(p_status text default null) returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.require_admin();
  return query
    select private.guest_view(g) || jsonb_build_object('author', private.member_card(g.user_id), 'admin_notes', g.admin_notes)
      from private.guest_applications g
     where p_status is null or g.status = p_status or (p_status = 'open' and g.status in ('new', 'contacted', 'scheduled'))
     order by (g.status in ('new', 'contacted', 'scheduled')) desc, g.created_at;
end;
$$;

create function public.admin_set_guest_status(p_id uuid, p_status text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_old text;
  v_user uuid;
begin
  perform private.require_admin();
  if p_status not in ('new', 'contacted', 'scheduled', 'recorded', 'declined', 'withdrawn') then
    raise exception 'Unknown status.';
  end if;
  select status, user_id into v_old, v_user from private.guest_applications where id = p_id for update;
  if v_old is null then
    raise exception 'No application with that id.';
  end if;
  if v_old = p_status then
    return;
  end if;
  update private.guest_applications set status = p_status, status_changed_at = now(), updated_at = now() where id = p_id;
  perform private.audit('guest_status_changed', v_user, jsonb_build_object('application_id', p_id, 'from', v_old, 'to', p_status));
end;
$$;

-- Private notes: the audit entry records that they changed, never what they say.
create function public.admin_set_guest_notes(p_id uuid, p_notes text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid;
  v_notes text := nullif(btrim(coalesce(p_notes, '')), '');
begin
  perform private.require_admin();
  if char_length(coalesce(v_notes, '')) > 2000 then
    raise exception 'That note is too long.' using errcode = 'P0001', hint = 'too_long';
  end if;
  select user_id into v_user from private.guest_applications where id = p_id for update;
  if v_user is null then
    raise exception 'No application with that id.';
  end if;
  update private.guest_applications set admin_notes = v_notes, updated_at = now() where id = p_id;
  perform private.audit('guest_notes_changed', v_user, jsonb_build_object('application_id', p_id, 'length', coalesce(char_length(v_notes), 0)));
end;
$$;

-- ---------------------------------------------------------------------------
-- The daily clean-up: declined and withdrawn applications go 12 months after their status last changed.
-- ---------------------------------------------------------------------------
create function private.guest_purge() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_n integer;
begin
  delete from private.guest_applications where status in ('declined', 'withdrawn') and status_changed_at < now() - interval '12 months';
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;
select cron.schedule('guest-purge', '23 4 * * *', 'select private.guest_purge()');

-- ---------------------------------------------------------------------------
-- Overview count, and the exports (latest versions with the new data added)
-- ---------------------------------------------------------------------------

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
    'guests_new', (select count(*) from private.guest_applications where status = 'new'),
    'comments', (select count(*) from public.comments where deleted_at is null),
    'comment_reports_open', (select count(*) from public.comment_reports where status = 'open'),
    'topics_open', (select count(*) from public.topics where status = 'open'));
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
    'guest_applications', coalesce((select jsonb_agg(to_jsonb(g) - 'user_id' - 'admin_notes' order by g.created_at)
                                      from private.guest_applications g where g.user_id = v_uid), '[]'::jsonb),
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
    'guest_applications', coalesce((select jsonb_agg(to_jsonb(g) order by g.created_at) from private.guest_applications g), '[]'::jsonb),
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
revoke execute on function public.my_guest_applications(), public.submit_guest_application(jsonb), public.update_guest_application(uuid, jsonb),
  public.withdraw_guest_application(uuid), public.admin_guest_applications(text), public.admin_set_guest_status(uuid, text),
  public.admin_set_guest_notes(uuid, text) from public, anon, authenticated;
grant execute on function public.my_guest_applications(), public.submit_guest_application(jsonb), public.update_guest_application(uuid, jsonb),
  public.withdraw_guest_application(uuid), public.admin_guest_applications(text), public.admin_set_guest_status(uuid, text),
  public.admin_set_guest_notes(uuid, text) to authenticated;
