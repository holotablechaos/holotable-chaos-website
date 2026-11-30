-- Episode lengths: the hourly sync keeps a known length when a later list leaves it out, a listen needs real
-- playback of half the real length (not the player's reported length), and Early Listener / Day One are
-- unchanged (5 minutes within 24 hours of release). Fictional listeners only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.completions(p_user uuid, p_episode integer) returns integer language sql as $$
  select coalesce((select completions from private.listening_episodes where user_id = p_user and episode = p_episode), 0);
$$;

-- ---------------- the sync keeps known lengths ----------------
select private.episodes_apply('{"schema": 1, "episodes": [
  {"number": 9001, "title": "Fictional episode", "published_at": "2026-01-01T12:00:00Z", "duration_seconds": 1290},
  {"number": 9002, "title": "Fictional new episode", "published_at": null, "duration_seconds": 600}]}');
select is((select duration_seconds from public.episodes where number = 9001), 1290, 'a length in the list is stored');
select private.episodes_apply('{"schema": 1, "episodes": [
  {"number": 9001, "title": "Fictional episode", "published_at": "2026-01-01T12:00:00Z", "duration_seconds": null},
  {"number": 9002, "title": "Fictional new episode, renamed", "published_at": "2026-02-01T12:00:00Z"}]}');
select is((select duration_seconds from public.episodes where number = 9001), 1290, 'a later list without the length never empties it');
select is((select duration_seconds from public.episodes where number = 9002), 600, 'nor does a list that leaves the field out');
select is((select title from public.episodes where number = 9002), 'Fictional new episode, renamed', 'other details still update');
select private.episodes_apply('{"schema": 1, "episodes": [{"number": 9001, "title": "Fictional episode", "published_at": "2026-01-01T12:00:00Z", "duration_seconds": 1300}]}');
select is((select duration_seconds from public.episodes where number = 9001), 1300, 'a corrected length replaces the old one');
select private.episodes_apply('{"schema": 1, "episodes": [{"number": 9001, "title": "Fictional episode", "published_at": "2026-01-01T12:00:00Z", "duration_seconds": "junk"}]}');
select is((select duration_seconds from public.episodes where number = 9001), 1300, 'and junk is ignored');
select ctid::text as before_rerun from public.episodes where number = 9001 \gset
select private.episodes_apply('{"schema": 1, "episodes": [{"number": 9001, "title": "Fictional episode", "published_at": "2026-01-01T12:00:00Z", "duration_seconds": 1300}]}');
select is((select ctid::text from public.episodes where number = 9001), :'before_rerun', 'rerunning an unchanged list doesn''t rewrite the row');

-- ---------------- a listen needs half the real length ----------------
select pg_temp.new_user('listen@example.test', 'google', true) as l_id \gset
-- The player claims the episode is only 60 seconds long; the real length (1300 s) wins.
insert into private.listening_episodes (user_id, episode, seconds_since_completion) values (:'l_id', 9001, 100);
set local role authenticated;
select pg_temp.as_user(:'l_id');
select public.record_listening(9001, '00000000-0000-0000-0000-0000000000d1', 0, true, 60);
reset role;
select is(pg_temp.completions(:'l_id', 9001), 0, '100 seconds of a 1300-second episode is not a listen, whatever the player reports');
update private.listening_episodes set seconds_since_completion = 649 where user_id = :'l_id' and episode = 9001;
set local role authenticated;
select pg_temp.as_user(:'l_id');
select public.record_listening(9001, '00000000-0000-0000-0000-0000000000d1', 0, true, 60);
reset role;
select is(pg_temp.completions(:'l_id', 9001), 0, '649 seconds is just under half');
update private.listening_episodes set seconds_since_completion = 650 where user_id = :'l_id' and episode = 9001;
set local role authenticated;
select pg_temp.as_user(:'l_id');
select public.record_listening(9001, '00000000-0000-0000-0000-0000000000d1', 0, true, 60);
reset role;
select is(pg_temp.completions(:'l_id', 9001), 1, 'half the real length is a listen');

-- ---------------- Early Listener and Day One are unchanged ----------------
select is((select description from private.badge_catalog where key = 'early_listener'), 'Listened to an episode for at least 5 minutes within 24 hours of its release.', 'Early Listener: same rule');
select is((select description from private.badge_catalog where key = 'day_one'), 'Listened to 5 episodes for at least 5 minutes within 24 hours of their release.', 'Day One: same rule');
select pg_temp.new_user('early@example.test', 'google', true) as e_id \gset
insert into private.listening_episodes (user_id, episode, early_seconds) values (:'e_id', 9001, 299);
select private.evaluate_badges(:'e_id');
select ok(not exists (select 1 from private.earned_badges where user_id = :'e_id' and badge_key = 'early_listener'), '4 minutes 59 seconds early is not enough');
update private.listening_episodes set early_seconds = 300 where user_id = :'e_id';
select private.evaluate_badges(:'e_id');
select ok(exists (select 1 from private.earned_badges where user_id = :'e_id' and badge_key = 'early_listener'), '5 minutes early earns Early Listener (no length needed)');
insert into private.listening_episodes (user_id, episode, early_seconds) select :'e_id', n, 300 from generate_series(9002, 9005) n;
select private.evaluate_badges(:'e_id');
select ok(exists (select 1 from private.earned_badges where user_id = :'e_id' and badge_key = 'day_one'), 'five early episodes earn Day One');

select ok(not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                       where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity), 'every table has row-level security');
select * from finish();
rollback;
