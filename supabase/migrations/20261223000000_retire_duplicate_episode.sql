-- Retire a duplicate episode and keep the hourly episode sync from bringing it back.
--
-- A reupload of Episode 9 reached the site as a new "Episode 27" (same show notes, a different title spelling).
-- The website removes it, and the real Episode 27 will be published later under that number with its own title.
-- This does three things, and nothing else:
--   1. private.retired_episodes lists (number, title) pairs the sync must never apply. It matches the title as well
--      as the number, so the real Episode 27, which has a different title, is accepted as usual.
--   2. private.episodes_apply skips an item whose number AND title are retired. Until the website's published list
--      stops listing the duplicate, the hourly sync would otherwise add it again. Everything else is unchanged from
--      the previous version (known lengths are kept, rows are only added or updated).
--   3. The duplicate's row is removed from public.episodes, so the badge rules (Archive, Completionist) count the
--      real episodes only. It stops if anything is recorded against that number (comments, lists, progress,
--      listening credit, answers, requests), so no data can be orphaned or later attach to the real Episode 27.
--
-- Earned badges and milestones are not touched: private.earned_badges does not refer to public.episodes, and
-- the badge evaluator only ever adds badges.

create table private.retired_episodes (
  number integer not null check (number between 1 and 9999),
  title text not null,
  reason text,
  retired_at timestamptz not null default now(),
  primary key (number, title)
);
alter table private.retired_episodes enable row level security;
revoke all on private.retired_episodes from public, anon, authenticated;

insert into private.retired_episodes (number, title, reason)
values (27, 'Legends Are Finally Here! | Breaking Down the Era of Myths & Legends',
        'Duplicate of Episode 9 created by a Buzzsprout reupload; the real Episode 27 is a later episode.');

create or replace function private.episodes_apply(p_feed jsonb) returns jsonb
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
    -- A retired (number, title) pair is never applied. The same number with another title is a different episode.
    continue when exists (
      select 1 from private.retired_episodes r
       where r.number = (v_item ->> 'number')::integer and r.title = left(v_item ->> 'title', 300));
    insert into public.episodes as e (number, title, published_at, duration_seconds, updated_at)
    values ((v_item ->> 'number')::integer, left(v_item ->> 'title', 300),
            case when (v_item ->> 'published_at') ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}' then (v_item ->> 'published_at')::timestamptz end,
            case when (v_item ->> 'duration_seconds') ~ '^[0-9]{1,5}$' and (v_item ->> 'duration_seconds')::integer between 1 and 86400
                 then (v_item ->> 'duration_seconds')::integer end,
            now())
    on conflict (number) do update
      set title = excluded.title, published_at = excluded.published_at,
          duration_seconds = coalesce(excluded.duration_seconds, e.duration_seconds), updated_at = now()
      where (e.title, e.published_at, e.duration_seconds)
            is distinct from (excluded.title, excluded.published_at, coalesce(excluded.duration_seconds, e.duration_seconds));
    v_count := v_count + 1;
  end loop;
  return jsonb_build_object('episodes', v_count);
end;
$$;

revoke execute on function private.episodes_apply(jsonb) from public, anon, authenticated;

-- Remove the duplicate's row, but only when nothing at all is recorded against its number.
do $$
declare
  v_number constant integer := 27;
  v_found text;
begin
  select string_agg(t.what || ' (' || t.n || ')', ', ') into v_found from (
    select 'comments' as what, count(*) as n from public.comments where episode = v_number
    union all select 'episode_lists', count(*) from public.episode_lists where episode = v_number
    union all select 'episode_progress', count(*) from public.episode_progress where episode = v_number
    union all select 'listening_episodes', count(*) from private.listening_episodes where episode = v_number
    union all select 'listening_devices', count(*) from private.listening_devices where episode = v_number
    union all select 'qotw_answers', count(*) from public.qotw_answers where episode = v_number
    union all select 'qotw_questions', count(*) from public.qotw_questions where episode = v_number
    union all select 'roster_requests', count(*) from public.roster_requests where aired_episode = v_number
  ) t where t.n > 0;
  if v_found is not null then
    raise exception 'Episode % has records (%). Not retiring it; move or remove them first.', v_number, v_found;
  end if;
  delete from public.episodes e using private.retired_episodes r where e.number = r.number and e.title = r.title;
end;
$$;
