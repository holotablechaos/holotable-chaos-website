-- Everyone is listed by default (display name and picture only), anyone can opt out, and people without a
-- display name show as "Listener · 1234" in the list, never their Discord or Google name. Also: First
-- Answer is gone and Rookie is untouched. Fictional people only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql
\ir _direct_text_writes.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.names() returns text[] language sql as $$
  select coalesce(array_agg(m ->> 'name' order by m ->> 'sort_name'), '{}') from jsonb_array_elements(public.member_directory() -> 'members') m;
$$;

select pg_temp.new_user('viewer@example.test', 'google', true) as viewer_id \gset
select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('banned@example.test', 'google', true) as banned_id \gset
select pg_temp.new_user('hidden@example.test', 'google', true) as hidden_id \gset
select pg_temp.new_user('gone@example.test', 'google', true) as gone_id \gset
-- A fictional provider name on an account with no display name.
select pg_temp.new_user('noname@example.test', 'google', true) as noname_id \gset
update auth.identities set identity_data = identity_data || '{"full_name": "Fictional Realname"}'::jsonb where user_id = :'noname_id';
insert into public.profiles (id, display_name, in_game_name, bio, ally_code, swgoh_gg_url) values
  (:'viewer_id', 'Fictional Viewer', null, null, null, null),
  (:'a_id', 'Fictional Ana', 'Ana In Game', 'A fictional private bio', '111222333', 'https://swgoh.gg/p/111222333/'),
  (:'banned_id', 'Fictional Bo', null, null, null, null), (:'hidden_id', 'Fictional Hid', null, null, null, null),
  (:'gone_id', 'Fictional Gil', null, null, null, null);
insert into public.user_roles (user_id, role) values (:'a_id', 'admin');
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');
update public.member_settings set hidden_by_admin_at = now() where user_id = :'hidden_id';

select is((select count(*)::int from public.member_settings where not listed), 0, 'new accounts are listed by default');
select ok((select bool_and(not show_in_game_name and not show_bio and not show_ally_code and not show_swgoh_gg and not show_role) from public.member_settings),
  'with every extra field still off');

set local role authenticated;
select pg_temp.as_user(:'viewer_id');
select is((public.my_privacy() ->> 'listed')::boolean, true, 'my_privacy says a new account is listed');
select ok(pg_temp.names() @> array['Fictional Ana', 'Fictional Viewer'], 'listed people appear without doing anything');
select ok(not (pg_temp.names() && array['Fictional Bo', 'Fictional Hid']), 'banned and admin-hidden people stay out');
-- Only the name and picture show by default.
select ok(public.member_directory()::text !~ 'Ana In Game|private bio|111222333|swgoh\.gg|example\.test', 'the list shows no extra field unless switched on');
select is(public.member_profile(:'a_id') - 'badges' - 'avatar_url', jsonb_build_object('id', :'a_id'::uuid, 'name', 'Fictional Ana'),
  'a profile shows only the display name and picture by default (not even the role badge)');
-- Fallback name: never the Discord or Google name in the list.
select ok(public.member_directory()::text !~ 'Fictional Realname', 'the provider name of someone without a display name never appears in the list');
select ok(exists (select 1 from jsonb_array_elements(public.member_directory() -> 'members') m where m ->> 'name' ~ '^Listener · [0-9]{4}$'),
  'they appear as "Listener · 1234"');
select ok(public.member_profile(:'noname_id') ->> 'name' ~ '^Listener · [0-9]{4}$', 'on their profile too');
select is(jsonb_array_length(public.member_directory('Realname') -> 'members'), 0, 'and searching their provider name finds nothing');
select ok(not (public.member_directory()::text ~ '\mundefined\M'), 'no undefined text');
-- Opting out removes someone straight away, and they get "not found" like anyone else.
select pg_temp.as_user(:'a_id');
select lives_ok('select public.save_privacy_choices(true, false, false, false, false, false, false)', 'Ana opts out');
select pg_temp.as_user(:'viewer_id');
select ok(not (pg_temp.names() @> array['Fictional Ana']), 'opting out removes her from the list');
select is(public.member_profile(:'a_id'), null, 'and her profile is "not found"');
select is(public.member_profile(:'banned_id'), public.member_profile('00000000-0000-0000-0000-000000000000'), 'banned and nonexistent look the same');
select pg_temp.as_user(:'gone_id');
select lives_ok('select public.delete_my_account()', 'a listed person deletes their account');
select pg_temp.as_user(:'viewer_id');
select ok(not (pg_temp.names() @> array['Fictional Gil']), 'and is gone from the list');
reset role;

-- Saved choices are kept: the migration only listed accounts that hadn't saved choices.
select ok(exists (select 1 from pg_attribute where attrelid = 'public.member_settings'::regclass and attname = 'listed'
                   and pg_get_expr((select adbin from pg_attrdef where adrelid = attrelid and adnum = attnum), attrelid) = 'true'),
  'the listed column now defaults to on');

-- First Answer is gone; Rookie is unaffected.
select is((select count(*)::int from private.badge_catalog where key = 'first_answer'), 0, 'First Answer is not in the catalog');
select is((select count(*)::int from private.badge_catalog where kind = 'badge'), 29, 'the catalog has 29 badges');
select is((select count(*)::int from private.badge_catalog where hidden), 7, 'seven of them hidden');
select private.qotw_apply(jsonb_build_object('schema', 1, 'current_episode', 1, 'questions',
  jsonb_build_array(jsonb_build_object('episode', 1, 'episode_title', 'Episode 1', 'text', 'Fictional question?', 'published_at', '2026-01-01T12:00:00Z'))));
insert into public.qotw_answers (episode, user_id, body) values (1, :'viewer_id', 'A fictional answer');
select ok(exists (select 1 from private.earned_badges where user_id = :'viewer_id' and badge_key = 'rookie'), 'a first answer still earns Rookie');
select ok(exists (select 1 from private.earned_badges where user_id = :'viewer_id' and badge_key = 'm_first_answer'), 'and the private first-answer milestone');
select is((select count(*)::int from private.earned_badges where badge_key = 'first_answer'), 0, 'and never First Answer');

select * from finish();
rollback;
