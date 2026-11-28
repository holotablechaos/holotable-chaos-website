-- Synced playback progress, favorites, listened history and listen later. Fictional data only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql
\ir _direct_text_writes.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;

insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'discord', true) as b_id \gset
select pg_temp.new_user('banned@example.test', 'google', true) as banned_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');
-- Existing rows for B and the banned listener, written as maintenance (no rate limit).
insert into public.episode_progress (user_id, episode, position_seconds) values (:'b_id', 5, 300), (:'banned_id', 5, 120);
insert into public.episode_lists (user_id, list, episode) values (:'b_id', 'favorite', 5), (:'banned_id', 'later', 7);

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table still has row-level security turned on');

-- ---------------- signed-out visitor ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok('select count(*) from public.episode_progress', '42501', null, 'signed-out visitors cannot read progress');
select throws_ok('select count(*) from public.episode_lists', '42501', null, 'signed-out visitors cannot read lists');
select throws_ok($$insert into public.episode_progress (user_id, episode, position_seconds) values ('00000000-0000-0000-0000-000000000000', 1, 10)$$,
  '42501', null, 'signed-out visitors cannot save progress');
select throws_ok($$insert into public.episode_lists (user_id, list, episode) values ('00000000-0000-0000-0000-000000000000', 'favorite', 1)$$,
  '42501', null, 'signed-out visitors cannot add to lists');
reset role;

-- ---------------- listener A ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((select count(*)::int from public.episode_progress), 0, 'A sees no one else''s progress');
select is((select count(*)::int from public.episode_lists), 0, 'A sees no one else''s lists');
select lives_ok($$insert into public.episode_progress (user_id, episode, position_seconds, duration_seconds, updated_at)
                  values (auth.uid(), 5, 600, 1800, '2001-01-01')$$, 'A saves progress');
select ok((select updated_at > now() - interval '1 minute' from public.episode_progress where episode = 5), 'the server sets the save time');
select lives_ok($$insert into public.episode_progress (user_id, episode, position_seconds) values (auth.uid(), 5, 30)
                  on conflict (user_id, episode) do nothing$$, 'importing old browser progress for the same episode is a no-op');
select is((select position_seconds from public.episode_progress where episode = 5), 600, 'and never overwrites synced progress');
select lives_ok($$insert into public.episode_progress (user_id, episode, position_seconds) values (auth.uid(), 5, 900)
                  on conflict (user_id, episode) do update set position_seconds = excluded.position_seconds$$,
  'a later save from another device replaces it');
select is((select position_seconds from public.episode_progress where episode = 5), 900, 'the most recent save wins');
select throws_ok($$insert into public.episode_progress (user_id, episode, position_seconds) values (auth.uid(), 6, -1)$$,
  '23514', null, 'negative positions are refused');
select throws_ok($$insert into public.episode_progress (user_id, episode, position_seconds) values (auth.uid(), 0, 10)$$,
  '23514', null, 'episode numbers must be positive');
select throws_ok(format($$insert into public.episode_progress (user_id, episode, position_seconds) values (%L, 6, 10)$$, :'b_id'),
  '42501', null, 'A cannot save progress for B');
update public.episode_progress set user_id = :'b_id', episode = 9 where episode = 5;
select is((select count(*)::int from public.episode_progress where episode = 5 and user_id = auth.uid()), 1, 'the owner and episode of a row are pinned');
update public.episode_progress set position_seconds = 1 where user_id = :'b_id';
delete from public.episode_progress where user_id = :'b_id';

select lives_ok($$insert into public.episode_lists (user_id, list, episode, auto, created_at) values (auth.uid(), 'favorite', 5, true, '2001-01-01')$$, 'A favorites an episode');
select is((select auto from public.episode_lists where list = 'favorite'), false, 'only listened entries can be automatic');
select ok((select created_at > now() - interval '1 minute' from public.episode_lists where list = 'favorite'), 'the server sets the date added');
select throws_ok($$insert into public.episode_lists (user_id, list, episode) values (auth.uid(), 'favorite', 5)$$, '23505', null, 'an episode is favorited once');
select lives_ok($$insert into public.episode_lists (user_id, list, episode, auto) values (auth.uid(), 'listened', 5, true)$$, 'an episode is marked listened automatically');
select lives_ok($$insert into public.episode_lists (user_id, list, episode, auto) values (auth.uid(), 'listened', 5, false) on conflict do nothing$$,
  'marking it again by hand is harmless');
select lives_ok($$insert into public.episode_lists (user_id, list, episode) values (auth.uid(), 'later', 6), (auth.uid(), 'later', 7)$$, 'A queues two episodes');
select throws_ok($$insert into public.episode_lists (user_id, list, episode) values (auth.uid(), 'liked', 5)$$, '23514', null, 'unknown lists are refused');
select throws_ok(format($$insert into public.episode_lists (user_id, list, episode) values (%L, 'favorite', 6)$$, :'b_id'), '42501', null, 'A cannot add to B''s lists');
select throws_ok($$update public.episode_lists set episode = 8$$, '42501', null, 'list entries cannot be edited, only added or removed');
delete from public.episode_lists where user_id = :'b_id';
select lives_ok($$delete from public.episode_lists where list = 'listened' and episode = 5$$, 'A unmarks an episode');
select lives_ok($$delete from public.episode_lists where list = 'later' and episode = 6$$, 'A removes an episode from the queue');
select is((select count(*)::int from public.episode_lists), 2, 'A has a favorite and one queued episode left');
reset role;
select is((select count(*)::int from public.episode_lists where user_id = :'b_id'), 1, 'B''s favorite is untouched by A');
select is((select position_seconds from public.episode_progress where user_id = :'b_id'), 300, 'B''s progress is untouched by A');

-- ---------------- another listener ----------------
set local role authenticated;
select pg_temp.as_user(:'b_id');
select is((select count(*)::int from public.episode_progress), 1, 'B sees only their own progress');
select is((select count(*)::int from public.episode_lists), 1, 'B sees only their own list entries');
reset role;

-- ---------------- banned listener ----------------
set local role authenticated;
select pg_temp.as_user(:'banned_id');
select is((select count(*)::int from public.episode_progress), 1, 'a banned listener can still read their progress');
select throws_ok($$insert into public.episode_progress (user_id, episode, position_seconds) values (auth.uid(), 6, 10)$$,
  '42501', null, 'a banned listener cannot save new progress');
select throws_ok($$update public.episode_progress set position_seconds = 200 where episode = 5$$,
  '42501', null, 'or update it');
select throws_ok($$insert into public.episode_lists (user_id, list, episode) values (auth.uid(), 'favorite', 6)$$,
  '42501', null, 'a banned listener cannot add to lists');
select lives_ok($$delete from public.episode_lists where list = 'later'$$, 'but can remove entries');
select is((select count(*)::int from public.episode_lists), 0, 'the entry is gone');
reset role;

-- ---------------- admin and owner ----------------
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select is((select count(*)::int from public.episode_progress), 0, 'admins cannot read anyone''s progress');
select is((select count(*)::int from public.episode_lists), 0, 'admins cannot read anyone''s lists');
select pg_temp.as_user(:'owner_id');
select is((select count(*)::int from public.episode_progress), 0, 'even the owner cannot read anyone''s progress');
select is((select count(*)::int from public.episode_lists), 0, 'even the owner cannot read anyone''s lists');
reset role;

-- ---------------- rate limits ----------------
select 300 - count(*)::int as lists_left from private.rate_limit_hits where user_id = :'a_id' and action = 'episode_list' \gset
select 600 - count(*)::int as progress_left from private.rate_limit_hits where user_id = :'a_id' and action = 'episode_progress' \gset
set local role authenticated;
select pg_temp.as_user(:'a_id');
select lives_ok(format($$insert into public.episode_lists (user_id, list, episode) select auth.uid(), 'later', n from generate_series(100, %s) n$$, 99 + :lists_left),
  'up to 300 list changes fit in the hourly limit');
select throws_like($$insert into public.episode_lists (user_id, list, episode) values (auth.uid(), 'later', 9999)$$,
  '%Too many changes%', 'list changes are rate limited');
select lives_ok(format($$insert into public.episode_progress (user_id, episode, position_seconds) select auth.uid(), n, 10 from generate_series(1000, %s) n$$, 999 + :progress_left),
  'up to 600 progress saves fit in the hourly limit');
select throws_like($$insert into public.episode_progress (user_id, episode, position_seconds) values (auth.uid(), 2000, 10)$$,
  '%Too many changes%', 'progress saves are rate limited');
reset role;

-- ---------------- exports and deletion ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((public.export_my_data() -> 'favorites' -> 0 ->> 'episode')::int, 5, 'Download my data includes favorites');
select is(jsonb_array_length(public.export_my_data() -> 'listen_later'), 1 + :lists_left, 'and the listen-later queue');
select is(jsonb_array_length(public.export_my_data() -> 'listened'), 0, 'and the (now empty) listened history');
select ok(jsonb_array_length(public.export_my_data() -> 'playback_progress') > 500, 'and playback progress');
select ok(not (public.export_my_data() -> 'playback_progress' -> 0 ? 'user_id'), 'without repeating the account id');
select pg_temp.as_user(:'owner_id');
select ok(jsonb_array_length(public.admin_export_everything() -> 'episode_lists') > 290, 'Export everything includes the lists');
select ok(jsonb_array_length(public.admin_export_everything() -> 'playback_progress') > 500, 'and playback progress');
select pg_temp.as_user(:'a_id');
select lives_ok('select public.delete_my_account()', 'A deletes their account');
reset role;
select is((select count(*)::int from public.episode_progress where user_id = :'a_id'), 0, 'their progress is deleted with the account');
select is((select count(*)::int from public.episode_lists where user_id = :'a_id'), 0, 'and so are their lists');

select * from finish();
rollback;
