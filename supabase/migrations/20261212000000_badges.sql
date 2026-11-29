-- Phase 4, Part A: earned badges, private milestones and the "Show my badges" switch.
--
-- * Badges are the same for everyone and earned automatically from activity. There are no staff,
--   hand-awarded or admin badges; the Owner/Admin role badges are separate and unchanged.
-- * The catalog is fixed (rows below, changed only by migrations). Each badge is computed from
--   existing data by private.evaluate_badges() and its date is stored the first time it is reached,
--   so deleting a comment, answer or request never removes a badge.
-- * Hidden badges are never named or described to anyone before they are earned: the catalog is
--   private, and my_badges() returns only "???" slots for hidden badges not yet earned.
-- * Listening credit comes from real playback reported by the player (record_listening), capped by
--   wall-clock time, never from opening the player, a restored position, seeking or a manual mark.
-- * Milestones are private (only the person sees them) and share the earned-dates table.
-- * The "Show my badges" switch (default on) controls whether others see a person's badges, except
--   an earned Completionist, which is always public until the account is banned or deleted.
-- * Founding Member uses a cutoff stored in private.site_settings (one row), so it can be changed
--   without touching the badge logic. Once awarded it is never removed.

-- ---------------------------------------------------------------------------
-- Settings (one private row)
-- ---------------------------------------------------------------------------
create table private.site_settings (
  id boolean primary key default true check (id),
  founding_member_cutoff timestamptz not null default '2027-01-01T05:00:00Z',  -- 2027-01-01 00:00 America/New_York
  updated_at timestamptz not null default now()
);
insert into private.site_settings (id) values (true);
alter table private.site_settings enable row level security;
revoke all on private.site_settings from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Episodes (public metadata), synced hourly from the published podcast/episodes.json
-- ---------------------------------------------------------------------------
create table public.episodes (
  number integer primary key check (number between 1 and 9999),
  title text check (char_length(title) <= 300),
  published_at timestamptz,
  duration_seconds integer check (duration_seconds between 1 and 86400),
  updated_at timestamptz not null default now()
);
alter table public.episodes enable row level security;
revoke all on public.episodes from anon, authenticated;
grant select on public.episodes to anon, authenticated;
create policy "Episode details are public" on public.episodes for select to anon, authenticated using (true);

create table private.episode_fetches (
  request_id bigint primary key,
  requested_at timestamptz not null default now(),
  processed_at timestamptz,
  status integer,
  result jsonb
);
alter table private.episode_fetches enable row level security;
revoke all on private.episode_fetches from public, anon, authenticated;

-- Apply a published list: {"schema": 1, "episodes": [{number, title, published_at, duration_seconds}]}.
-- Episodes are only ever added or updated, never removed, so earned badges never depend on a removal.
create function private.episodes_apply(p_feed jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item jsonb;
  v_count integer := 0;
begin
  if jsonb_typeof(p_feed -> 'episodes') <> 'array' or jsonb_array_length(p_feed -> 'episodes') > 5000 then
    raise exception 'The episode list is not in the expected format.';
  end if;
  for v_item in select * from jsonb_array_elements(p_feed -> 'episodes') loop
    continue when (v_item ->> 'number') !~ '^[0-9]{1,4}$' or (v_item ->> 'number')::integer < 1;
    insert into public.episodes as e (number, title, published_at, duration_seconds, updated_at)
    values ((v_item ->> 'number')::integer, left(v_item ->> 'title', 300),
            case when (v_item ->> 'published_at') ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}' then (v_item ->> 'published_at')::timestamptz end,
            case when (v_item ->> 'duration_seconds') ~ '^[0-9]{1,5}$' and (v_item ->> 'duration_seconds')::integer between 1 and 86400
                 then (v_item ->> 'duration_seconds')::integer end,
            now())
    on conflict (number) do update
      set title = excluded.title, published_at = excluded.published_at, duration_seconds = excluded.duration_seconds, updated_at = now()
      where (e.title, e.published_at, e.duration_seconds) is distinct from (excluded.title, excluded.published_at, excluded.duration_seconds);
    v_count := v_count + 1;
  end loop;
  return jsonb_build_object('episodes', v_count);
end;
$$;

create function private.episodes_sync_tick() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
  v_result jsonb := '{}'::jsonb;
begin
  for v_row in
    select r.id, r.status_code, r.content
      from net._http_response r join private.episode_fetches f on f.request_id = r.id
     where f.processed_at is null order by r.id
  loop
    begin
      v_result := case when v_row.status_code = 200 then private.episodes_apply(v_row.content::jsonb)
                       else jsonb_build_object('http_status', v_row.status_code) end;
    exception when others then
      v_result := jsonb_build_object('error', left(sqlerrm, 200));
    end;
    update private.episode_fetches set processed_at = now(), status = v_row.status_code, result = v_result where request_id = v_row.id;
  end loop;
  insert into private.episode_fetches (request_id)
  values (net.http_get(url := 'https://holotablechaos.com/podcast/episodes.json?t=' || extract(epoch from now())::bigint,
                       timeout_milliseconds := 15000));
  delete from private.episode_fetches where requested_at < now() - interval '14 days';
  return v_result;
end;
$$;
select cron.schedule('episodes-sync', '17 * * * *', 'select private.episodes_sync_tick()');

-- ---------------------------------------------------------------------------
-- Listening activity (private). device_id is a random identifier the browser keeps with its saved
-- progress; it is never shown to anyone else and goes with the account.
-- ---------------------------------------------------------------------------
create table private.listening_devices (
  user_id uuid not null references auth.users (id) on delete cascade,
  episode integer not null check (episode between 1 and 9999),
  device_id uuid not null,
  played_seconds integer not null default 0,
  first_played_at timestamptz,
  last_played_at timestamptz,
  last_report_at timestamptz,
  finished_at timestamptz,
  primary key (user_id, episode, device_id)
);
create table private.listening_episodes (
  user_id uuid not null references auth.users (id) on delete cascade,
  episode integer not null check (episode between 1 and 9999),
  completions integer not null default 0,
  seconds_since_completion integer not null default 0,
  early_seconds integer not null default 0,
  first_completed_at timestamptz,
  last_completed_at timestamptz,
  primary key (user_id, episode)
);
alter table private.listening_devices enable row level security;
alter table private.listening_episodes enable row level security;
revoke all on private.listening_devices, private.listening_episodes from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Badge catalog (private: hidden badges must never be readable before they are earned)
-- ---------------------------------------------------------------------------
create table private.badge_catalog (
  key text primary key,
  kind text not null check (kind in ('badge', 'milestone')),
  name text not null,
  description text not null,
  badge_group text not null,
  hidden boolean not null default false,
  always_public boolean not null default false,
  sort integer not null
);
alter table private.badge_catalog enable row level security;
revoke all on private.badge_catalog from public, anon, authenticated;

insert into private.badge_catalog (key, kind, name, description, badge_group, hidden, always_public, sort) values
  ('completionist', 'badge', 'Completionist', 'You listened to the entire archive twice. This badge is always public: it stays visible next to your name even if you''ve turned badges off.', 'Listening', true, true, 1),
  ('archive', 'badge', 'Archive', 'Listen to every episode in the archive.', 'Listening', false, false, 10),
  ('crossfader', 'badge', 'Crossfader', 'Listened to one episode across two devices: at least 2 minutes on each, at least 2 minutes apart, and finished it on the second.', 'Listening', true, false, 11),
  ('day_one', 'badge', 'Day One', 'Listened to 5 episodes for at least 5 minutes within 24 hours of their release.', 'Listening', true, false, 12),
  ('early_listener', 'badge', 'Early Listener', 'Listened to an episode for at least 5 minutes within 24 hours of its release.', 'Listening', true, false, 13),
  ('binge_listener', 'badge', 'Binge Listener', 'Listen to 25 episodes.', 'Listening', false, false, 14),
  ('tuned_in', 'badge', 'Tuned In', 'Listen to 10 episodes.', 'Listening', false, false, 15),
  ('first_listen', 'badge', 'First Listen', 'Listen to your first episode.', 'Listening', false, false, 16),
  ('curator', 'badge', 'Curator', 'Save 10 episodes to your favorites.', 'Listening', false, false, 17),
  ('legend', 'badge', 'Legend', 'Answer 25 Questions of the Week.', 'Question of the Week', false, false, 20),
  ('streak_keeper', 'badge', 'Streak Keeper', 'Answer 10 Questions of the Week in a row.', 'Question of the Week', false, false, 21),
  ('featured_voice', 'badge', 'Featured Voice', 'Have an answer featured by the hosts.', 'Question of the Week', false, false, 22),
  ('crowd_favorite', 'badge', 'Crowd Favorite', 'Get 10 or more upvotes on one answer.', 'Question of the Week', false, false, 23),
  ('veteran', 'badge', 'Veteran', 'Answer 10 Questions of the Week.', 'Question of the Week', false, false, 24),
  ('on_a_roll', 'badge', 'On a Roll', 'Answer 3 Questions of the Week in a row.', 'Question of the Week', false, false, 25),
  ('regular', 'badge', 'Regular', 'Answer 5 Questions of the Week.', 'Question of the Week', false, false, 26),
  ('rookie', 'badge', 'Rookie', 'Answer a Question of the Week.', 'Question of the Week', false, false, 27),
  ('first_answer', 'badge', 'First Answer', 'Post your first Question of the Week answer.', 'Question of the Week', false, false, 28),
  ('fan_favorite', 'badge', 'Fan Favorite', 'One of your comments got 10 or more likes.', 'Comments', true, false, 30),
  ('well_liked', 'badge', 'Well Liked', 'Get 25 likes from other listeners across your comments.', 'Comments', false, false, 31),
  ('regular_voice', 'badge', 'Regular Voice', 'Post 50 comments.', 'Comments', false, false, 32),
  ('thread_starter', 'badge', 'Thread Starter', '5 of your comments got replies from other listeners.', 'Comments', true, false, 33),
  ('good_replier', 'badge', 'Good Replier', 'Post 10 replies.', 'Comments', false, false, 34),
  ('in_the_conversation', 'badge', 'In the Conversation', 'Post 10 comments.', 'Comments', false, false, 35),
  ('first_word', 'badge', 'First Word', 'Post your first comment.', 'Comments', false, false, 36),
  ('founding_member', 'badge', 'Founding Member', 'Joined Holotable Chaos in its first days.', 'Account', false, false, 40),
  ('one_year_in', 'badge', 'One Year In', 'Have an account for a year.', 'Account', false, false, 41),
  ('roster_reviewed', 'badge', 'Roster Reviewed', 'Have your roster reviewed on the show.', 'Account', false, false, 42),
  ('connected', 'badge', 'Connected', 'Linked both Discord and Google to your account.', 'Account', true, false, 43),
  ('profile_complete', 'badge', 'Profile Complete', 'Set a display name and an in-game name, and choose a picture (initials count).', 'Account', false, false, 44),
  ('m_first_listen', 'milestone', 'First episode listened', '', 'Milestones', false, false, 100),
  ('m_ten_listens', 'milestone', '10 episodes listened', '', 'Milestones', false, false, 101),
  ('m_archive', 'milestone', 'Entire archive completed', '', 'Milestones', false, false, 102),
  ('m_first_comment', 'milestone', 'First comment', '', 'Milestones', false, false, 103),
  ('m_first_answer', 'milestone', 'First Question of the Week answer', '', 'Milestones', false, false, 104),
  ('m_first_roster_request', 'milestone', 'First roster review request', '', 'Milestones', false, false, 105);

-- Earned badges and milestones: the date is stored the first time; rows are never removed (except
-- with the account).
create table private.earned_badges (
  user_id uuid not null references auth.users (id) on delete cascade,
  badge_key text not null references private.badge_catalog (key),
  earned_at timestamptz not null default now(),
  seen_at timestamptz,
  primary key (user_id, badge_key)
);
alter table private.earned_badges enable row level security;
revoke all on private.earned_badges from public, anon, authenticated;

-- For the Phase 5 site-wide announcement. Nothing is posted anywhere in Phase 4.
create table private.completionist_events (
  user_id uuid primary key references auth.users (id) on delete cascade,
  badge_key text not null default 'completionist',
  earned_at timestamptz not null default now(),
  announced boolean not null default false
);
alter table private.completionist_events enable row level security;
revoke all on private.completionist_events from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Per-person display settings ("Show my badges" and the one-time notice)
-- ---------------------------------------------------------------------------
create table public.member_settings (
  user_id uuid primary key references auth.users (id) on delete cascade,
  show_badges boolean not null default true,
  badges_notice_pending boolean not null default false,
  updated_at timestamptz not null default now()
);
alter table public.member_settings enable row level security;
revoke all on public.member_settings from anon, authenticated;
grant select on public.member_settings to authenticated;
create policy "Read your own settings" on public.member_settings for select to authenticated
  using (user_id = (select auth.uid()));
-- Changes go through set_show_badges() and dismiss_badges_notice().

-- Existing accounts: badges are on, with a one-time notice saying so.
insert into public.member_settings (user_id, show_badges, badges_notice_pending)
  select id, true, true from auth.users on conflict (user_id) do nothing;

-- ---------------------------------------------------------------------------
-- Rules
-- ---------------------------------------------------------------------------
-- The real playback each like/upvote may count from: other, non-banned people only.
create function private.is_banned_user(p_user uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.bans b where b.user_id = p_user and (b.expires_at is null or b.expires_at > now()));
$$;

create function private.evaluate_badges(p_user uuid) returns void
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
  if v_answers >= 1 then v_keys := v_keys || array['first_answer', 'rookie', 'm_first_answer']; end if;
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

-- Never let badge bookkeeping break the write that triggered it.
create function private.evaluate_badges_quietly(p_user uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if p_user is not null then
    perform private.evaluate_badges(p_user);
  end if;
exception when others then
  null;
end;
$$;

-- ---------------------------------------------------------------------------
-- Real playback from the player
-- ---------------------------------------------------------------------------
create function public.record_listening(p_episode integer, p_device uuid, p_seconds integer, p_finished boolean default false,
                                        p_duration integer default null)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
  v_device private.listening_devices%rowtype;
  v_allowed integer;
  v_seconds integer;
  v_published timestamptz;
  v_duration integer;
  v_episode private.listening_episodes%rowtype;
begin
  if v_uid is null or public.is_banned() or p_episode is null or p_episode not between 1 and 9999 or p_device is null then
    return;  -- the player never depends on this
  end if;
  perform private.enforce_rate_limit('listening', 600, interval '1 hour');
  select * into v_device from private.listening_devices where user_id = v_uid and episode = p_episode and device_id = p_device;
  -- Credit is capped by the time since this device last reported (up to 2.5x speed), and 75 s per report.
  v_allowed := case when v_device.last_report_at is null then 20
                    else least(75, ceil(extract(epoch from (now() - v_device.last_report_at)) * 2.5)::integer + 3) end;
  v_seconds := greatest(0, least(coalesce(p_seconds, 0), v_allowed));
  insert into private.listening_devices as d (user_id, episode, device_id, played_seconds, first_played_at, last_played_at, last_report_at)
  values (v_uid, p_episode, p_device, v_seconds, case when v_seconds > 0 then now() end, case when v_seconds > 0 then now() end, now())
  on conflict (user_id, episode, device_id) do update
    set played_seconds = d.played_seconds + v_seconds,
        first_played_at = case when v_seconds > 0 then coalesce(d.first_played_at, now()) else d.first_played_at end,
        last_played_at = case when v_seconds > 0 then now() else d.last_played_at end,
        last_report_at = now();
  select published_at, duration_seconds into v_published, v_duration from public.episodes where number = p_episode;
  insert into private.listening_episodes as l (user_id, episode, seconds_since_completion, early_seconds)
  values (v_uid, p_episode, v_seconds, case when v_published is not null and now() <= v_published + interval '24 hours' then v_seconds else 0 end)
  on conflict (user_id, episode) do update
    set seconds_since_completion = l.seconds_since_completion + v_seconds,
        early_seconds = l.early_seconds + case when v_published is not null and now() <= v_published + interval '24 hours' then v_seconds else 0 end;
  if coalesce(p_finished, false) then
    v_duration := coalesce(v_duration, case when p_duration between 60 and 86400 then p_duration end);
    select * into v_episode from private.listening_episodes where user_id = v_uid and episode = p_episode;
    -- A finish counts only after real playback of at least half the episode since the last one.
    if v_duration is not null and v_episode.seconds_since_completion >= v_duration / 2 then
      update private.listening_episodes
         set completions = completions + 1, seconds_since_completion = 0,
             first_completed_at = coalesce(first_completed_at, now()), last_completed_at = now()
       where user_id = v_uid and episode = p_episode;
      update private.listening_devices set finished_at = now()
       where user_id = v_uid and episode = p_episode and device_id = p_device;
    end if;
  end if;
  perform private.evaluate_badges_quietly(v_uid);
end;
$$;

-- ---------------------------------------------------------------------------
-- Keeping badges current
-- ---------------------------------------------------------------------------
create function private.after_badge_source_change() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_row record;
begin
  v_row := new;  -- these triggers run after inserts and updates only
  case tg_table_name
    when 'comments' then
      perform private.evaluate_badges_quietly(v_row.user_id);
      if v_row.parent_id is not null then
        perform private.evaluate_badges_quietly((select user_id from public.comments where id = v_row.parent_id));
      end if;
    when 'comment_likes' then
      perform private.evaluate_badges_quietly((select user_id from public.comments where id = v_row.comment_id));
    when 'qotw_answers' then
      perform private.evaluate_badges_quietly(v_row.user_id);
    when 'qotw_answer_votes' then
      perform private.evaluate_badges_quietly((select user_id from public.qotw_answers where id = v_row.answer_id));
    when 'roster_requests' then
      perform private.evaluate_badges_quietly(v_row.user_id);
    when 'episode_lists' then
      perform private.evaluate_badges_quietly(v_row.user_id);
    when 'profiles' then
      perform private.evaluate_badges_quietly(v_row.id);
    else
      null;
  end case;
  return null;
end;
$$;
create trigger badges_from_comments after insert on public.comments for each row execute function private.after_badge_source_change();
create trigger badges_from_comment_likes after insert on public.comment_likes for each row execute function private.after_badge_source_change();
create trigger badges_from_answers after insert or update on public.qotw_answers for each row execute function private.after_badge_source_change();
create trigger badges_from_votes after insert on public.qotw_answer_votes for each row execute function private.after_badge_source_change();
create trigger badges_from_roster after insert or update on public.roster_requests for each row execute function private.after_badge_source_change();
create trigger badges_from_lists after insert on public.episode_lists for each row execute function private.after_badge_source_change();
create trigger badges_from_profiles after insert or update on public.profiles for each row execute function private.after_badge_source_change();

-- A new account earns Founding Member (if before the cutoff) as soon as it exists.
create function private.after_user_created() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.member_settings (user_id) values (new.id) on conflict (user_id) do nothing;
  perform private.evaluate_badges_quietly(new.id);
  return null;
end;
$$;
create trigger badges_for_new_user after insert on auth.users for each row execute function private.after_user_created();

-- Hourly catch-up for time-based badges (One Year In, Connected, new episodes, ...).
create function private.evaluate_all_badges() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid;
  v_count integer := 0;
begin
  for v_user in select id from auth.users where deleted_at is null loop
    perform private.evaluate_badges_quietly(v_user);
    v_count := v_count + 1;
  end loop;
  return v_count;
end;
$$;
select cron.schedule('badges-catch-up', '41 * * * *', 'select private.evaluate_all_badges()');

-- ---------------------------------------------------------------------------
-- Who sees whose badges
-- ---------------------------------------------------------------------------
-- Badges of p_user that the current viewer may see, best first (at most p_limit). Banned people show
-- none. Admins see all. Otherwise the person's switch decides, except an earned Completionist.
create function private.visible_badges(p_user uuid, p_limit integer default 3) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('key', b.key, 'name', b.name, 'always_public', b.always_public) order by b.sort), '[]'::jsonb)
    from (select c.key, c.name, c.always_public, c.sort
            from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
           where e.user_id = p_user and c.kind = 'badge'
             and not private.is_banned_user(p_user)
             and (c.always_public
                  or public.is_admin()
                  or coalesce((select s.show_badges from public.member_settings s where s.user_id = p_user), true))
           order by c.sort
           limit greatest(coalesce(p_limit, 3), 0)) b;
$$;

create or replace function private.member_card(p_user uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', p_user,
    'name', private.display_name_for(p_user),
    'avatar_url', private.avatar_url_for(p_user),
    'role', (select role from public.user_roles where user_id = p_user),
    'badges', private.visible_badges(p_user, 3)
  );
$$;

-- ---------------------------------------------------------------------------
-- The signed-in listener's own badges, milestones and settings
-- ---------------------------------------------------------------------------
create function public.my_badges() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  perform private.evaluate_badges_quietly(v_uid);
  return jsonb_build_object(
    'show_badges', coalesce((select show_badges from public.member_settings where user_id = v_uid), true),
    'badges_notice', coalesce((select badges_notice_pending from public.member_settings where user_id = v_uid), false),
    'earned', coalesce((select jsonb_agg(jsonb_build_object('key', c.key, 'name', c.name, 'description', c.description, 'group', c.badge_group,
                                 'earned_at', e.earned_at, 'always_public', c.always_public) order by c.sort)
                          from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                         where e.user_id = v_uid and c.kind = 'badge'), '[]'::jsonb),
    -- Visible badges not yet earned, with their rules.
    'locked', coalesce((select jsonb_agg(jsonb_build_object('name', c.name, 'description', c.description, 'group', c.badge_group) order by c.sort)
                          from private.badge_catalog c
                         where c.kind = 'badge' and not c.hidden
                           and not exists (select 1 from private.earned_badges e where e.user_id = v_uid and e.badge_key = c.key)), '[]'::jsonb),
    -- Hidden badges not yet earned: a count only (shown as "???" slots). No name, key, group or rule.
    'hidden_locked', (select count(*) from private.badge_catalog c
                       where c.kind = 'badge' and c.hidden
                         and not exists (select 1 from private.earned_badges e where e.user_id = v_uid and e.badge_key = c.key)),
    'milestones', coalesce((select jsonb_agg(jsonb_build_object('name', c.name, 'earned_at', e.earned_at) order by c.sort)
                              from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                             where e.user_id = v_uid and c.kind = 'milestone'), '[]'::jsonb),
    'celebrate', exists (select 1 from private.earned_badges e
                          where e.user_id = v_uid and e.badge_key = 'completionist' and e.seen_at is null));
end;
$$;

create function public.set_show_badges(p_show boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  if p_show is null then
    raise exception 'Choose on or off.' using errcode = 'P0001';
  end if;
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  perform private.enforce_rate_limit('settings', 60, interval '1 hour');
  insert into public.member_settings (user_id, show_badges, badges_notice_pending, updated_at)
  values (v_uid, p_show, false, now())
  on conflict (user_id) do update set show_badges = excluded.show_badges, badges_notice_pending = false, updated_at = now();
end;
$$;

create function public.dismiss_badges_notice() returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  update public.member_settings set badges_notice_pending = false, updated_at = now() where user_id = v_uid;
end;
$$;

create function public.dismiss_celebration() returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  update private.earned_badges set seen_at = now() where user_id = v_uid and badge_key = 'completionist' and seen_at is null;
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
    'audit_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.audit_log l), '[]'::jsonb));
  perform private.audit('everything_exported', null);
  return jsonb_strip_nulls(v_result);
end;
$$;

-- ---------------------------------------------------------------------------
-- Permissions, then the one-time backfill
-- ---------------------------------------------------------------------------
revoke execute on all functions in schema private from public, anon, authenticated;
revoke all on function public.record_listening(integer, uuid, integer, boolean, integer), public.my_badges(), public.set_show_badges(boolean),
  public.dismiss_badges_notice(), public.dismiss_celebration() from public, anon, authenticated;
grant execute on function public.record_listening(integer, uuid, integer, boolean, integer), public.my_badges(), public.set_show_badges(boolean),
  public.dismiss_badges_notice(), public.dismiss_celebration() to authenticated;

select private.evaluate_all_badges();
