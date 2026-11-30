-- Featured badge: one badge beside a name (the chosen one, the top one by default, or none), plus the
-- always-public achievement once earned whatever the switch says. Validated on the server, private to
-- its owner, delivered through the existing member card. Fictional people only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql
\ir _direct_text_writes.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.keys(p jsonb) returns text language sql as $$
  select coalesce(string_agg(b ->> 'key', ',' order by n), '') from jsonb_array_elements(p) with ordinality x(b, n);
$$;
-- The member card as the current viewer sees it (comments, answers, the member list, leaderboards and search use it).
create function pg_temp.card(p_user uuid) returns jsonb language sql security definer as $$ select private.member_card(p_user) $$;
create function pg_temp.earned_count(p_user uuid) returns integer language sql security definer as $$
  select count(*)::int from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key where e.user_id = p_user and c.kind = 'badge' $$;
create function pg_temp.earn(p_user uuid, p_keys text[]) returns void language sql as $$
  insert into private.earned_badges (user_id, badge_key) select p_user, k from unnest(p_keys) k on conflict do nothing;
$$;

select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'google', true) as b_id \gset
select pg_temp.new_user('viewer@example.test', 'google', true) as viewer_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
insert into public.profiles (id, display_name) values (:'a_id', 'Fictional Ana'), (:'b_id', 'Fictional Ben'),
  (:'viewer_id', 'Fictional Viewer'), (:'admin_id', 'Fictional Admin');
insert into public.member_settings (user_id, listed) values (:'a_id', true) on conflict (user_id) do update set listed = true;
delete from private.earned_badges where user_id in (:'a_id', :'b_id');
select pg_temp.earn(:'a_id', array['archive', 'crossfader', 'first_word', 'rookie', 'm_first_listen']);
select pg_temp.earn(:'b_id', array['first_word']);

set local role authenticated;
-- ---------------- the default: one badge, the top one ----------------
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), 'archive', 'never chosen: exactly one badge, the top one in catalog order');
select pg_temp.as_user(:'a_id');
select is(public.my_badges() ->> 'featured_choice', 'default', 'my_badges says I''m on the default');
select is(public.my_badges() ->> 'featured_key', 'archive', 'and which badge that is');

-- ---------------- choosing ----------------
select lives_ok($$select public.set_featured_badge('rookie')$$, 'A features Rookie');
select is(public.my_badges() ->> 'featured_choice', 'rookie', 'my_badges remembers it');
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), 'rookie', 'beside the name: only Rookie');
reset role;
insert into public.comments (episode, user_id, body) values (23, :'a_id', 'A fictional comment');
insert into public.comments (episode, user_id, parent_id, body) select 23, :'a_id', id, 'A fictional reply' from public.comments where body = 'A fictional comment';
set local role authenticated;
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(public.episode_comments(23) -> 'comments' -> 0 -> 'author' -> 'badges'), 'rookie', 'comments show the one featured badge, inside the same request');
select ok(public.episode_comments(23)::text ~ 'A fictional reply' and (select bool_and(jsonb_array_length(r -> 'author' -> 'badges') = 1)
            from jsonb_array_elements(public.episode_comments(23) -> 'comments' -> 0 -> 'replies') r), 'replies too');
select is(pg_temp.keys((select c -> 'author' -> 'badges' from jsonb_array_elements(public.search_comments('fictional comment') -> 'comments') c limit 1)), 'rookie', 'so does search');
select is(pg_temp.keys((select m -> 'badges' from jsonb_array_elements(public.member_directory() -> 'members') m where m ->> 'name' = 'Fictional Ana')), 'rookie', 'and the member list');
select is((select count(*)::int from jsonb_array_elements(public.member_profile(:'a_id') -> 'badges')), pg_temp.earned_count(:'a_id'), 'the profile still lists every earned badge');
select pg_temp.as_user(:'a_id');
select lives_ok($$select public.set_featured_badge('none')$$, '"No featured badge"');
select is(public.my_badges() ->> 'featured_choice', 'none', 'is remembered');
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), '', 'and nothing shows beside the name');
select pg_temp.as_user(:'a_id');
select lives_ok($$select public.set_featured_badge('default')$$, '"Use my top badge (default)"');
select is(public.my_badges() ->> 'featured_choice', 'default', 'goes back to the default');
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), 'archive', 'with the top badge');

-- ---------------- validation ----------------
select pg_temp.as_user(:'a_id');
select throws_ok($$select public.set_featured_badge('legend')$$, 'P0001', 'You can only feature a badge you''ve earned.', 'unearned badges are refused');
select throws_ok($$select public.set_featured_badge('no_such_badge')$$, 'P0001', 'You can only feature a badge you''ve earned.', 'unknown keys get the same message');
select throws_ok($$select public.set_featured_badge('fan_favorite')$$, 'P0001', 'You can only feature a badge you''ve earned.', 'so do hidden badges that aren''t earned');
select throws_ok($$select public.set_featured_badge('m_first_listen')$$, 'P0001', 'You can only feature a badge you''ve earned.', 'milestones aren''t badges');
select throws_ok($$select public.set_featured_badge(null)$$, 'P0001', 'Choose a badge.', 'an empty choice is refused');
select throws_ok($$select public.set_featured_badge('  ')$$, 'P0001', 'Choose a badge.', 'so is a blank one');
select is(public.my_badges() ->> 'featured_choice', 'default', 'a refused save changes nothing');

-- ---------------- the switch ----------------
select public.set_featured_badge('crossfader');
select public.set_show_badges(false);
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), '', 'switch off: the featured badge is hidden from listeners');
select pg_temp.as_user(:'admin_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), 'crossfader', 'admins still see it');
select pg_temp.as_user(:'a_id');
select public.set_show_badges(true);

-- ---------------- the always-public achievement ----------------
reset role;
select pg_temp.earn(:'a_id', array['completionist']);
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok($$select public.set_featured_badge('completionist')$$, 'P0001', 'You can only feature a badge you''ve earned.', 'it can''t be chosen as the featured badge');
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), 'crossfader,completionist', 'it shows in addition to the featured badge (two at most)');
select pg_temp.as_user(:'a_id');
select public.set_featured_badge('none');
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), 'completionist', '"No featured badge" can''t remove it');
select pg_temp.as_user(:'a_id');
select public.set_featured_badge('default');
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), 'archive,completionist', 'the default never picks it as the featured one');
select pg_temp.as_user(:'a_id');
select public.set_show_badges(false);
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), 'completionist', 'switch off: it still shows, alone');
select pg_temp.as_user(:'a_id');
select public.set_show_badges(true);
reset role;
delete from private.earned_badges where user_id = :'a_id' and badge_key = 'completionist';
set local role authenticated;

-- ---------------- a featured badge that stops being valid falls back to the default ----------------
select pg_temp.as_user(:'a_id');
select public.set_featured_badge('rookie');
reset role;
delete from private.earned_badges where user_id = :'a_id' and badge_key = 'rookie';
set local role authenticated;
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'a_id') -> 'badges'), 'archive', 'a badge that is no longer earned falls back to the top one');
select pg_temp.as_user(:'a_id');
select is(public.my_badges() ->> 'featured_choice', 'default', 'and the saved choice is cleared quietly');

-- ---------------- privacy and access ----------------
select pg_temp.as_user(:'b_id');
select throws_ok('select count(*) from private.featured_badges', '42501', null, 'listeners cannot read the table');
select throws_ok($$insert into private.featured_badges (user_id, badge_key) values (auth.uid(), 'first_word')$$, '42501', null, 'or write it directly');
select throws_ok(format($$select private.featured_badge_key(%L)$$, :'a_id'), '42501', null, 'or call the private helpers');
select lives_ok($$select public.set_featured_badge('first_word')$$, 'B saves their own choice');
reset role;
select is((select count(*)::int from private.featured_badges where user_id = :'a_id'), 0, 'which never touches anyone else''s');
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok($$select public.set_featured_badge('first_word')$$, '42501', null, 'signed-out visitors cannot save');
select throws_ok($$select public.my_badges()$$, '42501', null, 'or read a choice');
select throws_ok('select count(*) from private.featured_badges', '42501', null, 'or the table');
reset role;
insert into public.bans (user_id, reason) values (:'b_id', 'fictional ban');
set local role authenticated;
select pg_temp.as_user(:'b_id');
select throws_ok($$select public.set_featured_badge('first_word')$$, '42501', null, 'banned listeners cannot save');
select pg_temp.as_user(:'viewer_id');
select is(pg_temp.keys(pg_temp.card(:'b_id') -> 'badges'), '', 'and show no badges');

-- ---------------- no null/undefined, data download, deletion ----------------
select ok((pg_temp.card(:'a_id') -> 'badges')::text !~ '\m(null|undefined)\M' and pg_temp.card(:'a_id') ->> 'name' is not null, 'no null or undefined badges or name in a card');
select pg_temp.as_user(:'a_id');
select public.set_featured_badge('crossfader');
select is(public.export_my_data() -> 'featured_badge' ->> 'choice', 'Crossfader', 'Download my data includes the featured badge, by name');
select public.set_featured_badge('none');
select is(public.export_my_data() -> 'featured_badge' ->> 'choice', 'No featured badge', 'or that there is none');
select ok(public.my_badges()::text !~ '\mundefined\M', 'no undefined in my_badges');
select lives_ok('select public.delete_my_account()', 'A deletes their account');
reset role;
select is((select count(*)::int from private.featured_badges where user_id = :'a_id'), 0, 'and their choice is gone');
select ok(not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                       where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity), 'every table has row-level security');

select * from finish();
rollback;
