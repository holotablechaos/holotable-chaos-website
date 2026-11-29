-- Everyone is listed in the member list by default, showing only their list name and chosen picture;
-- the "List me in the member list" switch lets anyone opt out. The per-field switches stay off.
-- Accounts that already saved explicit privacy choices keep them; everyone else becomes listed.
-- Banned, admin-hidden and deleted accounts stay excluded, exactly as before.
--
-- In the member list, member profiles, leaderboards and people search, someone without a display
-- name is shown as "Listener · 1234" (never their Discord or Google name). Comments and answers keep
-- using the existing fallback.
--
-- Also removes the First Answer badge, which duplicated Rookie (both came from the first QotW answer).
-- The private "first QotW answer" milestone stays.

alter table public.member_settings alter column listed set default true;
update public.member_settings set listed = true, updated_at = now() where privacy_choices_at is null and not listed;

-- The name the member list shows: the display name, or "Listener · 1234".
create function private.member_list_name(p_user uuid) returns text
language sql stable security definer set search_path = '' as $$
  select coalesce((select display_name from public.profiles where id = p_user), 'Listener · ' || private.fallback_suffix(p_user));
$$;

create or replace function private.member_list_card(p_user uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', p_user,
    'name', private.member_list_name(p_user),
    'avatar_url', private.avatar_url_for(p_user),
    'role', case when s.show_role then (select role from public.user_roles where user_id = p_user) end,
    'in_game_name', case when s.show_in_game_name then p.in_game_name end,
    'badges', private.visible_badges(p_user, 3))
  from public.member_settings s left join public.profiles p on p.id = s.user_id
  where s.user_id = p_user;
$$;

create or replace function public.member_directory(p_search text default null, p_after_name text default null, p_after_id uuid default null,
                                        p_limit integer default 20)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_member_viewer();
  v_limit integer := least(greatest(coalesce(p_limit, 20), 1), 50);
  v_search text := nullif(btrim(coalesce(p_search, '')), '');
begin
  if v_search is not null then
    if char_length(v_search) < 2 or char_length(v_search) > 40 then
      raise exception 'Search for 2 to 40 characters.' using errcode = 'P0001';
    end if;
    perform private.enforce_rate_limit('member_search', 120, interval '1 hour');
  else
    perform private.enforce_rate_limit('member_list', 120, interval '1 hour');
  end if;
  return (
    with people as (
      select s.user_id, lower(private.member_list_name(s.user_id)) as sort_name
        from public.member_settings s join auth.users u on u.id = s.user_id
        left join public.profiles p on p.id = s.user_id
       where s.listed and s.hidden_by_admin_at is null and u.deleted_at is null
         and not private.is_banned_user(s.user_id)
         and (v_search is null
              or private.member_list_name(s.user_id) ilike '%' || replace(replace(replace(v_search, '\', '\\'), '%', '\%'), '_', '\_') || '%'
              or (s.show_in_game_name and p.in_game_name ilike '%' || replace(replace(replace(v_search, '\', '\\'), '%', '\%'), '_', '\_') || '%'))),
    page as (
      select * from people
       where p_after_name is null or (sort_name, user_id) > (lower(p_after_name), p_after_id)
       order by sort_name, user_id
       limit v_limit + 1)
    select jsonb_build_object(
      'has_more', (select count(*) from page) > v_limit,
      'members', coalesce((select jsonb_agg(private.member_list_card(x.user_id) || jsonb_build_object('sort_name', x.sort_name) order by x.sort_name, x.user_id)
                             from (select * from page order by sort_name, user_id limit v_limit) x), '[]'::jsonb)));
end;
$$;

create or replace function public.member_profile(p_member uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_member_viewer();
  v_settings public.member_settings%rowtype;
  v_profile public.profiles%rowtype;
begin
  perform private.enforce_rate_limit('member_profile', 300, interval '1 hour');
  if p_member is null or not private.is_listed_member(p_member) then
    return null;
  end if;
  select * into v_settings from public.member_settings where user_id = p_member;
  select * into v_profile from public.profiles where id = p_member;
  return jsonb_strip_nulls(jsonb_build_object(
    'id', p_member,
    'name', private.member_list_name(p_member),
    'avatar_url', private.avatar_url_for(p_member),
    'role', case when v_settings.show_role then (select role from public.user_roles where user_id = p_member) end,
    'in_game_name', case when v_settings.show_in_game_name then v_profile.in_game_name end,
    'bio', case when v_settings.show_bio then v_profile.bio end,
    -- The ally code is shown only to other listed members.
    'ally_code', case when v_settings.show_ally_code and private.is_listed_member(v_uid) then v_profile.ally_code end,
    'swgoh_gg_url', case when v_settings.show_swgoh_gg then v_profile.swgoh_gg_url end,
    'badges', private.visible_badges(p_member, 100)));
end;
$$;

create or replace function public.leaderboard(p_kind text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_member_viewer();
begin
  if p_kind is null or p_kind not in ('answers', 'streak', 'upvotes') then
    raise exception 'Unknown leaderboard.' using errcode = 'P0001';
  end if;
  perform private.enforce_rate_limit('leaderboard', 120, interval '1 hour');
  return (
    with members as (
      select s.user_id from public.member_settings s
       where s.listed and private.is_listed_member(s.user_id)),
    scores as (
      select m.user_id,
             case p_kind
               when 'answers' then (select count(*) from public.qotw_answers a where a.user_id = m.user_id)
               when 'streak' then coalesce((private.qotw_stats_for(m.user_id) ->> 'best_streak')::bigint, 0)
               else (select count(*) from public.qotw_answers a join public.qotw_answer_votes v on v.answer_id = a.id
                      where a.user_id = m.user_id and v.user_id <> m.user_id and not private.is_banned_user(v.user_id))
             end as score
        from members m),
    ranked as (
      select user_id, score, rank() over (order by score desc) as place,
             count(*) over (partition by score) as same_score,
             lower(private.member_list_name(user_id)) as sort_name
        from scores where score > 0)
    select jsonb_build_object('kind', p_kind,
      'entries', coalesce((select jsonb_agg(jsonb_build_object('rank', r.place, 'score', r.score, 'tied', r.same_score > 1,
                                                               'member', private.member_list_card(r.user_id))
                                            order by r.place, r.sort_name, r.user_id)
                             from (select * from ranked order by place, sort_name, user_id limit 25) r), '[]'::jsonb)));
end;
$$;


-- First Answer duplicated Rookie: remove its earned records, its catalog row, and stop awarding it.
delete from private.earned_badges where badge_key = 'first_answer';
delete from private.badge_catalog where key = 'first_answer';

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
  if v_listens >= 1 then v_keys := v_keys || array['first_listen', 'm_first_listen']; end if;
  if v_listens >= 10 then v_keys := v_keys || array['tuned_in', 'm_ten_listens']; end if;
  if v_listens >= 25 then v_keys := v_keys || 'binge_listener'::text; end if;
  if v_episodes > 0 and v_unheard = 0 then v_keys := v_keys || array['archive', 'm_archive']; end if;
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
  if v_answers >= 1 then v_keys := v_keys || array['rookie', 'm_first_answer']; end if;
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
  if v_comments >= 1 then v_keys := v_keys || array['first_word', 'm_first_comment']; end if;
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
  if exists (select 1 from public.roster_requests where user_id = p_user) then
    v_keys := v_keys || 'm_first_roster_request'::text;
  end if;

  insert into private.earned_badges (user_id, badge_key, earned_at)
    select p_user, k, case when k = 'founding_member' then least(v_created, now()) else now() end
      from unnest(v_keys) k
  on conflict (user_id, badge_key) do nothing;

  if 'completionist' = any (v_keys) then
    insert into private.completionist_events (user_id, earned_at)
      select p_user, earned_at from private.earned_badges where user_id = p_user and badge_key = 'completionist'
    on conflict (user_id) do nothing;
  end if;
end;
$$;


revoke execute on all functions in schema private from public, anon, authenticated;
