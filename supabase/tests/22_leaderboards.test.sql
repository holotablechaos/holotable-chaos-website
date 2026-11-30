-- Leaderboards: listed members only, fair ties, nothing self-reported. Fictional people only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql
\ir _direct_text_writes.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.board(p_kind text) returns text[] language sql as $$
  select coalesce(array_agg(format('%s:%s:%s%s', e ->> 'rank', e -> 'member' ->> 'name', e ->> 'score', case when (e ->> 'tied')::boolean then ':tied' else '' end)
                            order by (e ->> 'rank')::int, e -> 'member' ->> 'name'), '{}')
    from jsonb_array_elements(public.leaderboard(p_kind) -> 'entries') e;
$$;

insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'google', true) as b_id \gset
select pg_temp.new_user('c@example.test', 'google', true) as c_id \gset
select pg_temp.new_user('d@example.test', 'google', true) as d_id \gset
select pg_temp.new_user('banned@example.test', 'google', true) as banned_id \gset
select pg_temp.new_user('gone@example.test', 'google', true) as gone_id \gset
insert into public.profiles (id, display_name, ally_code) values (:'a_id', 'Fictional Ana', '999999999'), (:'b_id', 'Fictional Ben', '111111111'),
  (:'c_id', 'Fictional Cy', null), (:'d_id', 'Fictional Dee', null), (:'banned_id', 'Fictional Bo', null), (:'gone_id', 'Fictional Gil', null);
-- A, B, Dee, the banned account and Gil are listed; Cy has opted out.
update public.member_settings set listed = false;
update public.member_settings set listed = true where user_id in (:'a_id', :'b_id', :'d_id', :'banned_id', :'gone_id');
update public.member_settings set show_badges = false where user_id = :'d_id';
insert into private.earned_badges (user_id, badge_key) values (:'a_id', 'rookie'), (:'d_id', 'rookie');
select private.qotw_apply(jsonb_build_object('schema', 1, 'current_episode', 6, 'questions',
  (select jsonb_agg(jsonb_build_object('episode', e, 'episode_title', 'Episode ' || e, 'text', 'Fictional question ' || e || '?', 'published_at', '2026-01-01T12:00:00Z'))
     from generate_series(1, 6) e)));
-- Answers: A 3 (episodes 1-3, streak 3), B 3 (1, 3, 5: streak 1), Cy 5 (unlisted), banned 6, Gil 2.
insert into public.qotw_answers (episode, user_id, body)
  select e, u, 'A fictional answer' from (values (:'a_id'::uuid, 1), (:'a_id', 2), (:'a_id', 3), (:'b_id', 1), (:'b_id', 3), (:'b_id', 5),
    (:'gone_id', 4), (:'gone_id', 5)) x(u, e)
  union all select e, :'c_id', 'A fictional answer' from generate_series(1, 5) e
  union all select e, :'banned_id', 'A fictional answer' from generate_series(1, 6) e;
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');
-- Upvotes on A's first answer: from B, Cy and Dee (3), one from A themselves can't exist; one from the banned account doesn't count.
insert into public.qotw_answer_votes (answer_id, user_id)
  select (select id from public.qotw_answers where user_id = :'a_id' and episode = 1), u from unnest(array[:'b_id', :'c_id', :'d_id', :'banned_id']::uuid[]) u;

-- ---------------- access ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok($$select public.leaderboard('answers')$$, '42501', null, 'signed-out visitors cannot see leaderboards');
reset role;
set local role authenticated;
select pg_temp.as_user(:'banned_id');
select throws_ok($$select public.leaderboard('answers')$$, '42501', null, 'neither can a banned listener');
select pg_temp.as_user(:'c_id');
select throws_like($$select public.leaderboard('ally_code')$$, '%Unknown leaderboard%', 'there is no board for self-reported details');

-- ---------------- the boards ----------------
select is(pg_temp.board('answers'), array['1:Fictional Ana:3:tied', '1:Fictional Ben:3:tied', '3:Fictional Gil:2'],
  'answers: listed members only, ties share a rank and are marked, then alphabetical');
select is(pg_temp.board('streak'), array['1:Fictional Ana:3', '2:Fictional Gil:2', '3:Fictional Ben:1'], 'longest streak');
select is(pg_temp.board('upvotes'), array['1:Fictional Ana:3'], 'upvotes received from other, non-banned listeners');
select ok(public.leaderboard('answers')::text !~ 'Fictional Cy|Fictional Bo', 'unlisted and banned people never appear');
select ok(public.leaderboard('answers')::text !~ '999999999|111111111|swgoh', 'nothing self-reported appears');
select ok((select e -> 'member' -> 'badges' from jsonb_array_elements(public.leaderboard('answers') -> 'entries') e where e -> 'member' ->> 'name' = 'Fictional Ana')
          ->> 0 is not null
          and jsonb_array_length((select e -> 'member' -> 'badges' from jsonb_array_elements(public.leaderboard('answers') -> 'entries') e where e -> 'member' ->> 'name' = 'Fictional Ana')) = 1,
  'badges show for people whose switch is on (one featured badge beside the name)');
reset role;
select pg_temp.new_user('e@example.test', 'google', true) as e_id \gset
insert into public.qotw_answers (episode, user_id, body) values (6, :'d_id', 'A fictional answer');
set local role authenticated;
select pg_temp.as_user(:'c_id');
select is((select e -> 'member' -> 'badges' from jsonb_array_elements(public.leaderboard('answers') -> 'entries') e where e -> 'member' ->> 'name' = 'Fictional Dee'),
  '[]'::jsonb, 'and not for people whose switch is off');
-- Hiding, unlisting, banning and deleting all remove people straight away.
select pg_temp.as_user(:'a_id');
select lives_ok('select public.save_privacy_choices(true, false, false, false, false, false, false)', 'A unlists themselves');
select pg_temp.as_user(:'gone_id');
select lives_ok('select public.delete_my_account()', 'Gil deletes their account');
reset role;
insert into public.user_roles (user_id, role) values (:'owner_id', 'owner') on conflict do nothing;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select lives_ok(format('select public.admin_set_member_hidden(%L, true)', :'d_id'), 'an admin hides Dee');
select pg_temp.as_user(:'c_id');
select is(pg_temp.board('answers'), array['1:Fictional Ben:3'], 'unlisted, hidden and deleted people disappear from the boards');
reset role;
insert into public.bans (user_id, reason) values (:'b_id', 'fictional ban');
set local role authenticated;
select pg_temp.as_user(:'c_id');
select is(pg_temp.board('answers'), '{}'::text[], 'and so do banned people');
select ok(not (public.leaderboard('streak')::text ~ '\mnull\M|undefined'), 'no null or undefined text');
reset role;

-- ---------------- rate limit ----------------
select 120 - count(*)::int as boards_left from private.rate_limit_hits where user_id = :'c_id' and action = 'leaderboard' \gset
set local role authenticated;
select pg_temp.as_user(:'c_id');
select is((select count(*)::int from generate_series(1, :boards_left) where public.leaderboard('answers') ? 'entries'), :boards_left, 'up to 120 boards an hour');
select throws_like($$select public.leaderboard('answers')$$, '%Too many changes%', 'then leaderboards are rate limited');
reset role;

select * from finish();
rollback;
