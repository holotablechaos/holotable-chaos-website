-- A retired duplicate episode is never applied again, the real episode with that number is, and removing it
-- leaves earned badges alone while the Archive rule counts only the real episodes. Fictional data only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

-- ---------------- the migration itself ----------------
select is((select count(*)::integer from private.retired_episodes where number = 27), 1, 'Episode 27''s duplicate is on the retired list');
select is((select count(*)::integer from public.episodes where number = 27), 0, 'and its row is gone from the episode list');
select ok(not has_table_privilege('anon', 'private.retired_episodes', 'select'), 'the retired list is private');
select ok(not has_table_privilege('authenticated', 'private.retired_episodes', 'select'), 'for signed-in people too');

-- ---------------- the sync skips a retired (number, title) and accepts the same number with another title ----------------
select private.episodes_apply('{"schema": 1, "episodes": [
  {"number": 27, "title": "Legends Are Finally Here! | Breaking Down the Era of Myths & Legends", "published_at": "2026-07-27T10:00:00Z", "duration_seconds": 1290},
  {"number": 9001, "title": "Fictional real episode", "published_at": "2030-01-01T12:00:00Z", "duration_seconds": 600}]}');
select is((select count(*)::integer from public.episodes where number = 27), 0, 'the hourly sync does not bring the duplicate back');
select is((select count(*)::integer from public.episodes where number = 9001), 1, 'other episodes in the same list still apply');
select private.episodes_apply('{"schema": 1, "episodes": [
  {"number": 27, "title": "Fictional real Episode 27", "published_at": "2030-01-08T01:00:00Z", "duration_seconds": 1200}]}');
select is((select title from public.episodes where number = 27), 'Fictional real Episode 27', 'the real Episode 27, with its own title, is accepted');
select is((select published_at from public.episodes where number = 27), '2030-01-08T01:00:00Z'::timestamptz, 'with its own date');
select private.episodes_apply('{"schema": 1, "episodes": [
  {"number": 27, "title": "Legends Are Finally Here! | Breaking Down the Era of Myths & Legends", "published_at": "2026-07-27T10:00:00Z", "duration_seconds": 1290}]}');
select is((select title from public.episodes where number = 27), 'Fictional real Episode 27', 'and the retired title can not replace it later');

-- ---------------- earned badges are untouched; Archive counts the episodes that exist ----------------
select pg_temp.new_user('retired-episode@example.test', 'google', true) as l_id \gset
insert into private.earned_badges (user_id, badge_key) values (:'l_id', 'archive');
select count(*)::integer as badges_before from private.earned_badges \gset
delete from public.episodes where number in (27, 9001);
select private.evaluate_badges(:'l_id');
select is((select count(*)::integer from private.earned_badges), :badges_before, 'evaluating after the removal adds or removes no badge');
select ok(exists (select 1 from private.earned_badges where user_id = :'l_id' and badge_key = 'archive'), 'an earned Archive badge stays');

select * from finish();
rollback;
