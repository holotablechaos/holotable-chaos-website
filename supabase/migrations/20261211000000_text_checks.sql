-- Close the filter-probe risk: every check of public text counts toward the rate limit, accepted or not.
--
-- Before: a save with blocked text raised an error, and the error also rolled back that attempt's
-- rate-limit entry, so someone could test unlimited words to learn what is on the lists.
--
-- Now text is checked first, by public.check_text(), which never raises for blocked text: it counts
-- the attempt, answers {"ok": true|false} and commits, so the count always stays. Only text that
-- passed is approved, as a single-use fingerprint (md5 of the trimmed text) for 15 minutes. The
-- write triggers for comments, QotW answers, roster requests, feedback and profiles then require an
-- approval for every text field that changes, so writing directly (without checking first) is
-- refused whatever the text says and teaches nothing. A write that uses approvals isn't counted
-- again; a write that changes no text (for example withdrawing a request) counts as before. The
-- filter still runs in the triggers too, in case the lists changed in between.
--
-- The site's message for refused text is unchanged: "That text isn't allowed. Please reword it."
-- Maintenance in the SQL editor (no signed-in user) is unaffected.

create table private.text_approvals (
  user_id uuid not null references auth.users (id) on delete cascade,
  kind text not null,
  text_hash text not null,
  expires_at timestamptz not null,
  primary key (user_id, kind, text_hash)
);
alter table private.text_approvals enable row level security;
revoke all on private.text_approvals from public, anon, authenticated;

-- Check text before saving it. p_names are checked with the name rules (display and in-game names),
-- p_texts with the blocked-words filter.
create function public.check_text(p_kind text, p_texts text[] default '{}', p_names text[] default '{}')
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
                 ('feedback', 'feedback', 10), ('profile', 'profile_write', 30)) k(kind, action, max)
   where k.kind = p_kind;
  if v_action is null then
    raise exception 'Unknown kind of text.' using errcode = 'P0001';
  end if;
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  if cardinality(v_texts) + cardinality(v_names) > 6 then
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

-- Used by the write triggers: uses up one approval per distinct changed text. Returns true when the
-- write carried checked text (already counted by check_text), false when no text changed or for
-- maintenance. Refuses unchecked text without looking at it.
create function private.consume_text_approvals(p_kind text, p_texts text[])
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
  v_hashes text[];
  v_used integer;
begin
  if v_uid is null then
    return false;
  end if;
  select array_agg(distinct md5(btrim(t))) into v_hashes from unnest(p_texts) t where t is not null and btrim(t) <> '';
  if v_hashes is null then
    return false;
  end if;
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  delete from private.text_approvals a
   where a.user_id = v_uid and a.kind = p_kind and a.text_hash = any (v_hashes) and a.expires_at > now();
  get diagnostics v_used = row_count;
  if v_used < cardinality(v_hashes) then
    raise exception 'Please try saving again.' using errcode = 'P0001', hint = 'text_unchecked';
  end if;
  return true;
end;
$$;

-- Comments ---------------------------------------------------------------------------------------
create or replace function private.before_comment_write() returns trigger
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
  if not private.consume_text_approvals('comment', array[new.body]) then
    perform private.enforce_rate_limit('comment', 30, interval '1 hour');
  end if;
  if private.contains_blocked_word(new.body) then
    raise exception 'That text isn''t allowed. Please reword it.' using errcode = 'P0001', hint = 'blocked_text';
  end if;
  new.updated_at := now();
  return new;
end;
$$;

-- Question of the Week answers ------------------------------------------------------------------
create or replace function private.before_answer_write()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  -- Account deletion anonymises answers (foreign key ON DELETE SET NULL): let exactly that through.
  if tg_op = 'UPDATE' and old.user_id is not null and new.user_id is null
     and new.body is not distinct from old.body and new.episode = old.episode then
    return new;
  end if;
  new.body := btrim(new.body);
  if tg_op = 'UPDATE' then
    new.id := old.id;
    new.episode := old.episode;
    new.user_id := old.user_id;
    new.created_at := old.created_at;
    if coalesce(current_setting('app.feature_change', true), '') <> 'on' then
      new.featured_at := old.featured_at;
      new.featured_by := old.featured_by;
    end if;
  else
    new.created_at := now();
    new.featured_at := null;
    new.featured_by := null;
  end if;
  if coalesce(current_setting('app.feature_change', true), '') <> 'on' then
    if auth.uid() is not null and not public.qotw_is_open(new.episode) then
      raise exception 'This question is closed, so answers can no longer be changed.' using errcode = 'P0001', hint = 'question_closed';
    end if;
    if not private.consume_text_approvals('qotw_answer',
         case when tg_op = 'INSERT' or new.body is distinct from old.body then array[new.body] else '{}'::text[] end) then
      perform private.enforce_rate_limit('qotw_answer', 20, interval '1 hour');
    end if;
    if private.contains_blocked_word(new.body) then
      raise exception 'That text isn''t allowed. Please reword it.' using errcode = 'P0001', hint = 'blocked_text';
    end if;
    new.updated_at := now();
  end if;
  return new;
end;
$$;

-- Roster review requests ------------------------------------------------------------------------
create or replace function private.before_roster_write() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_admin_change boolean := coalesce(current_setting('app.roster_admin_change', true), '') = 'on';
  v_changed text[];
begin
  new.ally_code := regexp_replace(coalesce(new.ally_code, ''), '[^0-9]', '', 'g');
  new.swgoh_gg_url := nullif(btrim(new.swgoh_gg_url), '');
  new.in_game_name := nullif(btrim(new.in_game_name), '');
  new.goals := btrim(new.goals);
  new.current_projects := nullif(btrim(new.current_projects), '');
  if tg_op = 'INSERT' then
    if auth.uid() is not null then
      new.status := 'received';
      new.aired_episode := null;
    end if;
    new.status_changed_at := now();
    new.created_at := now();
    v_changed := array[new.goals, new.current_projects, new.in_game_name];
  else
    new.id := old.id;
    new.user_id := old.user_id;
    new.created_at := old.created_at;
    if not v_admin_change and auth.uid() is not null then
      if old.status <> 'received' then
        raise exception 'This request is already with the crew, so it can no longer be changed.'
          using errcode = 'P0001', hint = 'request_locked';
      end if;
      -- A listener may only edit the text, or withdraw (received -> closed).
      if new.status not in ('received', 'closed') then
        new.status := old.status;
      end if;
      new.aired_episode := old.aired_episode;
    end if;
    if new.status is distinct from old.status then
      new.status_changed_at := now();
    else
      new.status_changed_at := old.status_changed_at;
    end if;
    v_changed := array[case when new.goals is distinct from old.goals then new.goals end,
                       case when new.current_projects is distinct from old.current_projects then new.current_projects end,
                       case when new.in_game_name is distinct from old.in_game_name then new.in_game_name end];
  end if;
  if not v_admin_change then
    if not private.consume_text_approvals('roster_request', v_changed) then
      perform private.enforce_rate_limit('roster_request', 10, interval '1 hour');
    end if;
    if not private.name_allowed(new.user_id, coalesce(new.in_game_name, 'ok'))
       or private.contains_blocked_word(new.goals) or private.contains_blocked_word(new.current_projects) then
      raise exception 'That text isn''t allowed. Please reword it.' using errcode = 'P0001', hint = 'blocked_text';
    end if;
  end if;
  new.updated_at := now();
  return new;
end;
$$;

-- Feedback sent with an account -----------------------------------------------------------------
create or replace function private.before_feedback_write() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_admin_change boolean := coalesce(current_setting('app.feedback_admin_change', true), '') = 'on';
  v_changed text[];
begin
  new.subject := btrim(new.subject);
  new.message := btrim(new.message);
  if tg_op = 'INSERT' then
    if auth.uid() is not null then
      new.status := 'received';
    end if;
    new.status_changed_at := now();
    new.created_at := now();
    v_changed := array[new.subject, new.message];
  else
    new.id := old.id;
    new.user_id := old.user_id;
    new.created_at := old.created_at;
    if not v_admin_change and auth.uid() is not null then
      if old.status <> 'received' then
        raise exception 'The crew has already seen this message, so it can no longer be changed.'
          using errcode = 'P0001', hint = 'feedback_locked';
      end if;
      new.status := old.status;  -- listeners edit the text only
    end if;
    if new.status is distinct from old.status then
      new.status_changed_at := now();
    else
      new.status_changed_at := old.status_changed_at;
    end if;
    v_changed := array[case when new.subject is distinct from old.subject then new.subject end,
                       case when new.message is distinct from old.message then new.message end];
  end if;
  if not v_admin_change then
    if not private.consume_text_approvals('feedback', v_changed) then
      perform private.enforce_rate_limit('feedback', 10, interval '1 hour');
    end if;
    if private.contains_blocked_word(new.subject) or private.contains_blocked_word(new.message) then
      raise exception 'That text isn''t allowed. Please reword it.' using errcode = 'P0001', hint = 'blocked_text';
    end if;
  end if;
  new.updated_at := now();
  return new;
end;
$$;

-- Profiles ----------------------------------------------------------------------------------------
create or replace function private.before_profile_write()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_reclaim boolean := coalesce(current_setting('app.name_reclaim', true), '') = 'on';
  v_name_changed boolean;
  v_next timestamptz;
  v_checked boolean;
begin
  -- Saving an existing profile is an upsert: Postgres runs this trigger for the insert first and then,
  -- on the conflict, the update, which does all the checks. (A plain insert for an existing id fails
  -- on the primary key.) Stepping aside here keeps the checks, and the count, to one per save.
  if tg_op = 'INSERT' and exists (select 1 from public.profiles p where p.id = new.id) then
    return new;
  end if;
  new.display_name := nullif(btrim(new.display_name), '');
  new.bio := nullif(btrim(new.bio), '');
  new.in_game_name := nullif(btrim(new.in_game_name), '');
  new.ally_code := nullif(regexp_replace(coalesce(new.ally_code, ''), '[^0-9]', '', 'g'), '');
  new.swgoh_gg_url := nullif(btrim(new.swgoh_gg_url), '');
  if tg_op = 'UPDATE' then
    new.id := old.id;
    new.created_at := old.created_at;
  else
    new.created_at := now();
  end if;
  -- Listeners can't set the change date themselves; maintenance in the SQL editor can.
  if auth.uid() is not null then
    new.display_name_changed_at := case when tg_op = 'UPDATE' then old.display_name_changed_at end;
  end if;
  v_name_changed := new.display_name is distinct from (case when tg_op = 'UPDATE' then old.display_name end);

  -- Changed text must have been checked first (check_text counts every check).
  if not v_reclaim then
    v_checked := private.consume_text_approvals('profile', array[
      case when v_name_changed then new.display_name end,
      case when tg_op = 'INSERT' or new.in_game_name is distinct from old.in_game_name then new.in_game_name end,
      case when tg_op = 'INSERT' or new.bio is distinct from old.bio then new.bio end]);
  end if;

  -- Text checks: one generic message, never saying which list matched.
  if (new.display_name is not null and v_name_changed and not private.name_allowed(new.id, new.display_name))
     or (new.in_game_name is not null and not private.name_allowed(new.id, new.in_game_name))
     or private.contains_blocked_word(new.bio) then
    raise exception 'That text isn''t allowed. Please reword it.'
      using errcode = 'P0001', hint = 'blocked_text';
  end if;

  if v_name_changed and not v_reclaim then
    -- One change every 30 days (setting a first name is always allowed).
    if tg_op = 'UPDATE' and old.display_name is not null and auth.uid() = new.id
       and old.display_name_changed_at > now() - interval '30 days' then
      v_next := old.display_name_changed_at + interval '30 days';
      raise exception 'You can change your display name once every 30 days. You can change it again on %.',
        to_char(v_next at time zone 'UTC', 'FMMonth FMDD, YYYY')
        using errcode = 'P0001', hint = 'name_change_limit';
    end if;
    new.display_name_changed_at := now();
  elsif v_reclaim then
    new.display_name_changed_at := null;
  end if;

  new.display_name_key := private.name_key(new.display_name);
  if new.display_name_key is not null and v_name_changed and exists (
       select 1 from public.profiles p where p.display_name_key = new.display_name_key and p.id <> new.id) then
    raise exception 'That name is already taken. Please choose another.'
      using errcode = 'P0001', hint = 'name_taken';
  end if;

  new.updated_at := now();
  if not coalesce(v_checked, false) then
    perform private.enforce_rate_limit('profile_write', 30, interval '1 hour');
  end if;
  return new;
end;
$$;

-- Permissions -------------------------------------------------------------------------------------
revoke execute on all functions in schema private from public, anon, authenticated;
revoke all on function public.check_text(text, text[], text[]) from public, anon, authenticated;
grant execute on function public.check_text(text, text[], text[]) to authenticated;
