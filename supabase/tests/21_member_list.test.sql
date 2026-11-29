-- Opt-in member list, member profiles and the first-time privacy setup. Fictional people only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql
\ir _direct_text_writes.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.names(p jsonb) returns text[] language sql as $$
  select coalesce(array_agg(m ->> 'name' order by m ->> 'sort_name'), '{}') from jsonb_array_elements(p -> 'members') m;
$$;

insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'google', true) as b_id \gset
select pg_temp.new_user('c@example.test', 'google', true) as c_id \gset
select pg_temp.new_user('banned@example.test', 'google', true) as banned_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
insert into public.profiles (id, display_name, in_game_name, bio, ally_code, swgoh_gg_url) values
  (:'a_id', 'Fictional Ana', 'Ana In Game', 'A secret fictional bio', '111222333', 'https://swgoh.gg/p/111222333/'),
  (:'b_id', 'Fictional Ben', 'Ben In Game', 'Ben''s fictional bio', '444555666', 'https://swgoh.gg/p/444555666/'),
  (:'c_id', 'Fictional Cy', null, null, null, null),
  (:'banned_id', 'Fictional Bo', null, null, null, null),
  (:'admin_id', 'Fictional Admin', null, null, null, null);
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table still has row-level security turned on');
select is((select count(*)::int from public.member_settings where not listed), 0, 'everyone starts listed (display name and picture only)');
update public.member_settings set listed = false;  -- the rest of this file starts from everyone opted out
select ok((select bool_and(not show_in_game_name and not show_bio and not show_ally_code and not show_swgoh_gg and not show_role) from public.member_settings),
  'and with every field hidden');

-- ---------------- first-time setup ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((public.my_privacy() ->> 'show_setup')::boolean, true, 'a new account sees the setup card');
select is((public.my_privacy() ->> 'show_banner')::boolean, false, 'and no banner');
select lives_ok('select public.save_privacy_choices(true, true, true, true, true, true, true)', 'A lists themselves and shows every field');
select is((public.my_privacy() ->> 'show_setup')::boolean, false, 'the card doesn''t come back');
select pg_temp.as_user(:'b_id');
select lives_ok('select public.save_privacy_choices(false, true, false, false, false, false, false)', 'B lists only their name and picture, badges off');
select pg_temp.as_user(:'c_id');
select lives_ok('select public.skip_privacy_setup()', 'C skips the setup');
select is((public.my_privacy() ->> 'show_setup')::boolean, false, 'skipping also closes the card for good');
select is((public.my_privacy() ->> 'listed')::boolean, false, 'and keeps the private defaults');
select pg_temp.as_user(:'banned_id');
select lives_ok('select public.save_privacy_choices(true, true, true, true, true, true, true)', 'a banned listener can save choices');
reset role;
-- An existing account (made before the feature) gets the banner instead.
update public.member_settings set privacy_setup_pending = false, privacy_banner_pending = true where user_id = :'admin_id';
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select is((public.my_privacy() ->> 'show_banner')::boolean, true, 'an existing account sees the banner');
select is((public.my_privacy() ->> 'show_setup')::boolean, false, 'not the card');
select lives_ok('select public.dismiss_privacy_banner()', 'the banner can be dismissed');
select is((public.my_privacy() ->> 'show_banner')::boolean, false, 'and stays dismissed (stored in the database)');
reset role;

-- ---------------- who can look ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok('select public.member_directory()', '42501', null, 'signed-out visitors cannot see the member list');
select throws_ok(format('select public.member_profile(%L)', :'a_id'), '42501', null, 'or a profile');
select throws_ok('select count(*) from public.member_settings', '42501', null, 'or anyone''s settings');
reset role;
set local role authenticated;
select pg_temp.as_user(:'banned_id');
select throws_ok('select public.member_directory()', '42501', null, 'a banned listener cannot see the list');
select throws_ok(format('select public.member_profile(%L)', :'a_id'), '42501', null, 'or profiles');

-- ---------------- the list ----------------
select pg_temp.as_user(:'c_id');
select is(pg_temp.names(public.member_directory()), array['Fictional Ana', 'Fictional Ben'], 'the list shows listed, non-banned members, by name');
select ok(public.member_directory()::text !~ 'Fictional Cy|Fictional Admin|Fictional Bo', 'unlisted and banned people never appear');
select ok(public.member_directory()::text !~ 'secret fictional bio|111222333|444555666|swgoh\.gg|example\.test',
  'the list never contains a bio, ally code, SWGOH.GG link or email');
select is((select m ->> 'in_game_name' from jsonb_array_elements(public.member_directory() -> 'members') m where m ->> 'name' = 'Fictional Ana'), 'Ana In Game',
  'an in-game name shows when its owner chose to');
select is((select m -> 'in_game_name' from jsonb_array_elements(public.member_directory() -> 'members') m where m ->> 'name' = 'Fictional Ben'), 'null'::jsonb,
  'and not otherwise');
select is(pg_temp.names(public.member_directory('ana')), array['Fictional Ana'], 'search finds display names');
select is(pg_temp.names(public.member_directory('In Game')), array['Fictional Ana'], 'and in-game names only when shown');
select throws_like($$select public.member_directory('a')$$, '%2 to 40%', 'searches need at least 2 characters');
select ok(not (public.member_directory()::text ~ '\mnull\M"|undefined'), 'no null or undefined text values');

-- ---------------- profiles ----------------
select is((public.member_profile(:'a_id') ->> 'bio'), 'A secret fictional bio', 'a profile shows the bio its owner chose to show');
select is((public.member_profile(:'a_id') ->> 'swgoh_gg_url'), 'https://swgoh.gg/p/111222333/', 'and the SWGOH.GG link');
select is((public.member_profile(:'a_id') -> 'ally_code'), null, 'but an unlisted viewer never sees an ally code');
select pg_temp.as_user(:'b_id');
select is((public.member_profile(:'a_id') ->> 'ally_code'), '111222333', 'a listed member sees an ally code its owner chose to show');
select is((public.member_profile(:'a_id') ->> 'role'), null, 'A has no role to show');
select pg_temp.as_user(:'a_id');
select is(public.member_profile(:'b_id') - 'badges', jsonb_build_object('id', :'b_id'::uuid, 'name', 'Fictional Ben', 'avatar_url', null)
  - 'avatar_url', 'a member with every field off shows only a name and picture');
select ok(public.member_profile(:'b_id')::text !~ 'fictional bio|444555666|Ben In Game|swgoh|example\.test', 'and none of their private fields');
select is(public.member_profile(:'c_id'), null, 'an unlisted person is "not found"');
select is(public.member_profile(:'banned_id'), null, 'so is a banned person, even if listed');
select is(public.member_profile('00000000-0000-0000-0000-000000000000'), null, 'and someone who doesn''t exist: the same answer');
select ok(public.member_profile(:'a_id')::text !~ 'example\.test|sign_in|listening|milestone|draft', 'profiles never include email, sign-in methods, listening or milestones');
-- Badges follow the switch, except an always-public one.
reset role;
insert into private.earned_badges (user_id, badge_key) values (:'b_id', 'first_word'), (:'a_id', 'first_word');
set local role authenticated;
select pg_temp.as_user(:'c_id');
select is(public.member_profile(:'b_id') -> 'badges', '[]'::jsonb, 'badges are hidden when the switch is off');
select ok(public.member_profile(:'a_id') -> 'badges' @> '[{"key": "first_word"}]', 'and shown when it is on');
reset role;
insert into private.earned_badges (user_id, badge_key) values (:'b_id', 'completionist');
set local role authenticated;
select pg_temp.as_user(:'c_id');
select ok(public.member_profile(:'b_id') -> 'badges' @> '[{"key": "completionist"}]', 'an earned always-public badge shows even with badges off');
select ok((select m -> 'badges' from jsonb_array_elements(public.member_directory() -> 'members') m where m ->> 'name' = 'Fictional Ben') @> '[{"key": "completionist"}]',
  'in the list too');

-- ---------------- admin hide, ban and delete ----------------
select throws_like(format('select public.admin_set_member_hidden(%L, true)', :'a_id'), '%Only admins%', 'listeners cannot hide profiles');
select pg_temp.as_user(:'admin_id');
select lives_ok(format('select public.admin_set_member_hidden(%L, true)', :'a_id'), 'an admin hides A from the list');
select ok((select bool_or(m ->> 'name' = 'Fictional Ana' and (m ->> 'hidden')::boolean) from jsonb_array_elements(public.admin_member_list() -> 'members') m),
  'the admin list shows A as hidden');
select pg_temp.as_user(:'c_id');
select is(pg_temp.names(public.member_directory()), array['Fictional Ben'], 'a hidden profile disappears from the list straight away');
select is(public.member_profile(:'a_id'), null, 'and its profile is "not found"');
select pg_temp.as_user(:'admin_id');
select lives_ok(format('select public.admin_set_member_hidden(%L, false)', :'a_id'), 'an admin shows it again');
select lives_ok(format('select public.admin_ban(%L, null, null)', :'a_id'), 'then bans A');
select pg_temp.as_user(:'c_id');
select is(pg_temp.names(public.member_directory()), array['Fictional Ben'], 'a ban removes the profile automatically');
reset role;
select is((select count(*)::int from public.audit_log where action in ('member_hidden', 'member_unhidden')), 2, 'hiding and showing are audited');
set local role authenticated;
select pg_temp.as_user(:'b_id');
select lives_ok('select public.save_privacy_choices(false, false, false, false, false, false, false)', 'B unlists themselves');
select pg_temp.as_user(:'c_id');
select is(pg_temp.names(public.member_directory()), '{}'::text[], 'which takes effect immediately');
select pg_temp.as_user(:'b_id');
select lives_ok('select public.save_privacy_choices(false, true, false, false, false, false, false)', 'B lists themselves again');
select lives_ok('select public.delete_my_account()', 'B deletes their account');
select pg_temp.as_user(:'c_id');
select is(pg_temp.names(public.member_directory()), '{}'::text[], 'account deletion removes the profile immediately');
reset role;

-- ---------------- paging, caps and rate limits ----------------
select set_config('request.jwt.claims', '', true);  -- the setup below runs as maintenance
create table pg_temp.crowd as select pg_temp.new_user(format('m%s@example.test', lpad(g::text, 3, '0')), 'google', true) as id, g from generate_series(1, 60) g;
insert into public.profiles (id, display_name)
  select id, 'Crowd ' || left(translate(md5(g::text), '0123456789', 'ghijklmnop'), 12) from pg_temp.crowd;
update public.member_settings set listed = true where user_id in (select id from pg_temp.crowd);
set local role authenticated;
select pg_temp.as_user(:'c_id');
select is(jsonb_array_length(public.member_directory(null, null, null, 500) -> 'members'), 50, 'a page never has more than 50 people');
select is((public.member_directory(null, null, null, 20) ->> 'has_more')::boolean, true, 'and says when there are more');
select (m ->> 'sort_name') as last_name, (m ->> 'id') as last_id
  from jsonb_array_elements(public.member_directory(null, null, null, 20) -> 'members') with ordinality as x(m, n) where n = 20 \gset
select is((public.member_directory(null, :'last_name', :'last_id', 20) -> 'members' -> 0 ->> 'name'),
          (public.member_directory(null, null, null, 40) -> 'members' -> 20 ->> 'name'), 'the cursor continues where the page ended');
reset role;
select 120 - count(*)::int as list_left from private.rate_limit_hits where user_id = :'c_id' and action = 'member_list' \gset
set local role authenticated;
select pg_temp.as_user(:'c_id');
select is((select count(*)::int from generate_series(1, :list_left) where (public.member_directory() ->> 'has_more') is not null), :list_left, 'up to 120 list pages an hour');
select throws_like('select public.member_directory()', '%Too many changes%', 'then the list is rate limited');
reset role;
select 120 - count(*)::int as search_left from private.rate_limit_hits where user_id = :'c_id' and action = 'member_search' \gset
set local role authenticated;
select pg_temp.as_user(:'c_id');
select is((select count(*)::int from generate_series(1, :search_left) where (public.member_directory('Crowd') ->> 'has_more') is not null), :search_left, 'up to 120 searches an hour');
select throws_like($$select public.member_directory('Crowd')$$, '%Too many changes%', 'then search is rate limited too');
reset role;

-- ---------------- exports ----------------
set local role authenticated;
select pg_temp.as_user(:'c_id');
select ok((public.export_my_data() -> 'display_settings') ? 'listed' and (public.export_my_data() -> 'display_settings') ? 'show_ally_code',
  'Download my data includes the privacy choices');
select pg_temp.as_user(:'owner_id');
select ok((public.admin_export_everything() -> 'member_settings' -> 0) ? 'listed', 'Export everything includes them');
reset role;

select * from finish();
rollback;
