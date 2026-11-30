-- No real names by default: someone without a display name shows as "Listener · 1234" in comments, replies,
-- Question of the Week answers, search, the member list, leaderboards, reports and admin-channel notes, never
-- their Discord or Google name. Only the admin Accounts list keeps the provider name (to identify accounts).
-- Fictional people and fictional provider names only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql
\ir _direct_text_writes.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.feed(p_current integer, p_episodes integer[]) returns jsonb language sql as $$
  select jsonb_build_object('schema', 1, 'current_episode', p_current, 'questions',
    (select jsonb_agg(jsonb_build_object('episode', e, 'episode_title', 'Episode ' || e, 'text', 'Fictional question ' || e || '?',
                                         'published_at', '2026-01-0' || least(e, 9) || 'T12:00:00Z')) from unnest(p_episodes) e));
$$;
-- Every provider name used below; none of them may appear anywhere public.
create function pg_temp.leaks(p_text text) returns boolean language sql as $$
  select p_text ~* 'Realname|Secondreal|fictional_handle';
$$;
create function pg_temp.bad_text(p_text text) returns boolean language sql as $$
  select p_text ~ '"name": null|"(name|reply_to)": "(null|undefined)"|Listener · (null|undefined)|\mundefined\M|\mNaN\M';
$$;

insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
select pg_temp.new_user('viewer@example.test', 'google', true) as viewer_id \gset
select pg_temp.new_user('named@example.test', 'discord', true, '171717171717171717') as named_id \gset
select pg_temp.new_user('noname@example.test', 'google', true) as noname_id \gset
select pg_temp.new_user('noname2@example.test', 'discord', true, '181818181818181818') as noname2_id \gset
update auth.identities set identity_data = identity_data || '{"full_name": "Fictional Realname", "name": "Fictional Realname"}' where user_id = :'noname_id';
update auth.identities set identity_data = identity_data || '{"full_name": "fictional_handle", "name": "fictional_handle", "custom_claims": {"global_name": "Fictional Secondreal"}}'
 where user_id = :'noname2_id';
update auth.identities set identity_data = identity_data || '{"custom_claims": {"global_name": "Fictional Namedreal"}}' where user_id = :'named_id';
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
insert into public.profiles (id, display_name) values (:'viewer_id', 'Fictional Viewer'), (:'named_id', 'Fictional Named');
select private.fallback_suffix(:'noname_id') as nn_suffix \gset
select vault.create_secret('https://discord.com/api/webhooks/1/fictional-token', 'discord_admin_webhook_url');

-- ---------------- the name rule ----------------
select is(private.display_name_for(:'noname_id'), 'Listener · ' || private.fallback_suffix(:'noname_id'), 'no display name: "Listener" and the four-digit suffix');
select matches(private.display_name_for(:'noname2_id'), '^Listener · [0-9]{4}$', 'the same for a Discord account');
select is(private.display_name_for(:'named_id'), 'Fictional Named', 'a display name is unaffected');
select is(private.display_name_for(:'noname_id'), private.display_name_for(:'noname_id'), 'the suffix is stable for the same person');
select is(private.display_name_for(:'noname_id'), private.member_list_name(:'noname_id'), 'and matches the member list');
select isnt(private.display_name_for('00000000-0000-4000-8000-000000000001'), private.display_name_for('00000000-0000-4000-8000-000000000002'),
  'different people get different suffixes');
select is((select count(distinct private.fallback_suffix(('00000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid))::int from generate_series(1, 20) g),
  20, 'twenty different people, twenty different suffixes');

-- ---------------- content from people without a display name ----------------
select is(private.qotw_apply(pg_temp.feed(3, array[1, 2, 3])) ->> 'open', '3', 'a fictional question opens');
set local role authenticated;
select pg_temp.as_user(:'noname_id');
insert into public.qotw_answers (episode, user_id, body) values (3, auth.uid(), 'A fictional answer');
insert into public.comments (episode, user_id, body) values (23, auth.uid(), 'A fictional comment about dreadnoughts') returning id as top_id \gset
select pg_temp.as_user(:'named_id');
insert into public.qotw_answers (episode, user_id, body) values (3, auth.uid(), 'A named answer');
insert into public.comments (episode, user_id, parent_id, body, reply_to_user) values (23, auth.uid(), :'top_id', 'A fictional reply', :'noname_id');
select pg_temp.as_user(:'noname2_id');
insert into public.comments (episode, user_id, body) values (23, auth.uid(), 'Another fictional dreadnought comment') returning id as other_id \gset
insert into public.comment_reports (comment_id, reporter_id, reason) values (:'top_id', auth.uid(), 'A fictional reason');
reset role;
select is(private.qotw_apply(pg_temp.feed(4, array[1, 2, 3, 4])) ->> 'open', '4', 'the question closes');

-- What a signed-in listener sees.
set local role authenticated;
select pg_temp.as_user(:'viewer_id');
create temp table seen (place text, body text) on commit drop;
grant all on seen to authenticated, anon;
insert into seen values
  ('comments', public.episode_comments(23)::text),
  ('replies', public.comment_replies(:'top_id', '-infinity', '00000000-0000-0000-0000-000000000000')::text),
  ('search', public.search_comments('dreadnought')::text),
  ('answers', (select jsonb_agg(a)::text from public.qotw_answers_for(3) a)),
  ('member list', public.member_directory()::text),
  ('profile', public.member_profile(:'noname_id')::text),
  ('leaderboard', public.leaderboard('answers')::text);
reset role;
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
insert into seen values ('signed-out comments', public.episode_comments(23)::text), ('no-JavaScript copy', public.episode_comments_snapshot()::text);
reset role;
set local role authenticated;
select pg_temp.as_user(:'admin_id');
insert into seen values
  ('admin reports', (select jsonb_agg(r)::text from public.admin_comment_reports() r)),
  ('admin member list', public.admin_member_list()::text),
  ('admin cards', (select jsonb_agg(c)::text from public.admin_member_cards(array[:'noname_id', :'noname2_id']::uuid[]) c));
reset role;
insert into seen select 'admin channel note', string_agg(convert_from(body, 'utf8'), ' | ') from net.http_request_queue;

select is((select array_agg(place order by place) from seen where pg_temp.leaks(body)), null, 'no Discord or Google name anywhere above');
select is((select array_agg(place order by place) from seen where body is null), null, 'every place was checked');
select is((select array_agg(place order by place) from seen where pg_temp.bad_text(body)), null, 'no "null" or "undefined" names');
select is((select array_agg(place order by place) from seen where place <> 'admin channel note' and position(private.display_name_for(:'noname_id') in body) = 0
             and place not in ('admin cards', 'admin reports', 'replies') and place <> 'search'), null,
  'each place shows "Listener · ' || private.fallback_suffix(:'noname_id') || '" instead');
select ok((select body from seen where place = 'replies') ~ ('"reply_to": "' || private.display_name_for(:'noname_id') || '"'), 'replies name the person as "Listener · 1234" too');
select ok((select body from seen where place = 'search') ~ 'Listener · [0-9]{4}', 'search results too');
select ok((select body from seen where place = 'comments') ~ 'Fictional Named', 'people with a display name keep it');
select ok((select bool_and(body !~ 'Namedreal') from seen), 'and their provider name never shows either');
select ok((select body from seen where place = 'admin channel note') ~ 'Listener · [0-9]{4}', 'the admin-channel note says "Listener · 1234"');

-- ---------------- the account page and the admin Accounts list ----------------
set local role authenticated;
select pg_temp.as_user(:'noname_id');
select is(public.my_member_card() ->> 'name', 'Listener · ' || :'nn_suffix', 'my own card shows the name others see');
select is(public.my_member_card() ->> 'fallback_name', 'Listener · ' || :'nn_suffix', 'and says what I appear as without a display name');
select ok(not (public.my_member_card() ? 'provider_name'), 'the provider name is no longer sent');
select pg_temp.as_user(:'admin_id');
select is((select display_name from public.admin_list_accounts() where id = :'noname_id'), 'Fictional Realname · ' || :'nn_suffix',
  'admins still see the provider name in the Accounts list, with the same suffix');
select is((select display_name from public.admin_list_accounts() where id = :'named_id'), 'Fictional Named', 'and display names there as usual');
select pg_temp.as_user(:'viewer_id');
select throws_ok('select count(*) from public.admin_list_accounts()', '42501', null, 'listeners cannot open the Accounts list');
reset role;
set local role anon;
select throws_ok('select public.my_member_card()', '42501', null, 'signed-out visitors cannot read a member card');
reset role;

select ok(not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                       where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity), 'every table has row-level security');

select * from finish();
rollback;
