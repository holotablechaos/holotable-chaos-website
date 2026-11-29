-- Topic voting. Fictional topics and people only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql
\ir _direct_text_writes.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.write_result(p_sql text) returns text language plpgsql as $$
declare
  v_rows integer;
begin
  execute p_sql;
  get diagnostics v_rows = row_count;
  return case when v_rows > 0 then 'saved' else 'nothing' end;
exception when others then
  return sqlerrm;
end;
$$;

insert into private.blocked_terms (term, match_type, category) values ('grobble', 'word', 'profanity');
insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'google', true) as b_id \gset
select pg_temp.new_user('banned@example.test', 'google', true) as banned_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');

select is((select count(*)::int from public.topics), 0, 'there are no topics to start with');
select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table still has row-level security turned on');

-- ---------------- creating topics ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_like($$select public.admin_create_topic('A fictional topic')$$, '%Only admins%', 'listeners cannot create topics');
select throws_ok($$insert into public.topics (title) values ('Sneaky topic')$$, '42501', null, 'or insert them directly');
select pg_temp.as_user(:'admin_id');
select throws_like($$select public.admin_create_topic('A grobble topic')$$, '%isn''t allowed%', 'titles are filtered');
select throws_like($$select public.admin_create_topic('Fine title', 'a grobble description')$$, '%isn''t allowed%', 'descriptions are filtered');
select throws_like($$select public.admin_create_topic('   ')$$, '%title%', 'a title is required');
select throws_ok(format($$select public.admin_create_topic(%L)$$, repeat('t', 121)), '22001', null, 'titles are capped at 120 characters');
select public.admin_create_topic('  Fictional topic one  ', 'A fictional description') as t1 \gset
select public.admin_create_topic('Fictional topic two') as t2 \gset
select public.admin_create_topic('Fictional topic three') as t3 \gset
select public.admin_create_topic('Fictional topic four') as t4 \gset
select pg_temp.as_user(:'owner_id');
select lives_ok(format($$select public.admin_update_topic(%L, 'Fictional topic one, edited', null)$$, :'t1'), 'the owner edits a topic');
reset role;
select is((select title from public.topics where id = :'t2'), 'Fictional topic two', 'titles are saved');
select is((select title from public.topics where id = :'t1'), 'Fictional topic one, edited', 'and edits too');

-- ---------------- reading ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok('select count(*) from public.topics', '42501', null, 'signed-out visitors cannot read the topics table directly');
select throws_ok('select count(*) from public.topic_votes', '42501', null, 'or the votes table');
select is(jsonb_array_length(public.topic_list() -> 'topics'), 4, 'signed-out visitors see the topic titles');
select ok(not (public.topic_list()::text ~ '"votes"|my_vote|votes_left'), 'but no vote counts');
select throws_ok($$insert into public.topic_votes (topic_id, user_id) values (gen_random_uuid(), gen_random_uuid())$$, '42501', null, 'and cannot vote');
reset role;

-- ---------------- voting ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select lives_ok(format($$insert into public.topic_votes (topic_id, user_id) values (%L, auth.uid())$$, :'t1'), 'A votes for topic one');
select throws_ok(format($$insert into public.topic_votes (topic_id, user_id) values (%L, auth.uid())$$, :'t1'), '23505', null, 'one vote per topic');
select throws_ok(format($$insert into public.topic_votes (topic_id, user_id) values (%L, %L)$$, :'t2', :'b_id'), '42501', null, 'A cannot vote as B');
select lives_ok(format($$insert into public.topic_votes (topic_id, user_id) values (%L, auth.uid()), (%L, auth.uid())$$, :'t2', :'t3'), 'A votes for two more');
select throws_like(format($$insert into public.topic_votes (topic_id, user_id) values (%L, auth.uid())$$, :'t4'), '%up to 3 topics%', 'a fourth active vote is refused');
select is((public.topic_list() ->> 'votes_left')::int, 0, 'A has no votes left');
select lives_ok(format($$delete from public.topic_votes where topic_id = %L$$, :'t3'), 'A removes a vote');
select lives_ok(format($$insert into public.topic_votes (topic_id, user_id) values (%L, auth.uid())$$, :'t4'), 'and moves it to topic four');
select is((select t ->> 'my_vote' from jsonb_array_elements(public.topic_list() -> 'topics') t where t ->> 'id' = :'t4'), 'true', 'A sees their own vote');
select pg_temp.as_user(:'b_id');
select lives_ok(format($$insert into public.topic_votes (topic_id, user_id) values (%L, auth.uid())$$, :'t1'), 'B votes for topic one');
select is((select (t ->> 'votes')::int from jsonb_array_elements(public.topic_list() -> 'topics') t where t ->> 'id' = :'t1'), 2, 'signed-in listeners see counts');
select is((select t ->> 'my_vote' from jsonb_array_elements(public.topic_list() -> 'topics') t where t ->> 'id' = :'t4'), 'false', 'but not other people''s votes');
select is((select count(*)::int from public.topic_votes), 1, 'B can read only their own vote rows');
select ok(public.topic_list()::text !~ :'a_id', 'and no response names who voted');
delete from public.topic_votes where user_id = :'a_id';
select pg_temp.as_user(:'banned_id');
select throws_ok(format($$insert into public.topic_votes (topic_id, user_id) values (%L, auth.uid())$$, :'t2'), '42501', null, 'a banned listener cannot vote');
reset role;
select set_config('request.jwt.claims', '', true);
insert into public.topic_votes (topic_id, user_id) values (:'t3', :'banned_id');
set local role authenticated;
select pg_temp.as_user(:'banned_id');
select throws_ok(format($$delete from public.topic_votes where topic_id = %L$$, :'t3'), '42501', null, 'or remove a vote (with an error, not silently)');
reset role;
select set_config('request.jwt.claims', '', true);
delete from public.topic_votes where user_id = :'banned_id';
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select is((select count(*)::int from public.topic_votes), 0, 'not even admins can see who voted');
reset role;
select is((select count(*)::int from public.topic_votes where user_id = :'a_id'), 3, 'B could not delete A''s votes');

-- ---------------- closing ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_like(format($$select public.admin_set_topic_status(%L, 'closed')$$, :'t1'), '%Only admins%', 'listeners cannot close topics');
select pg_temp.as_user(:'admin_id');
select lives_ok(format($$select public.admin_set_topic_status(%L, 'closed')$$, :'t1'), 'an admin closes topic one');
select pg_temp.as_user(:'a_id');
select throws_like(format($$delete from public.topic_votes where topic_id = %L$$, :'t1'), '%has closed%', 'votes on a closed topic can''t be removed');
select is((public.topic_list() ->> 'votes_left')::int, 1, 'a vote on a closed topic no longer counts toward the limit');
select pg_temp.as_user(:'banned_id');
reset role;
select pg_temp.new_user('c@example.test', 'google', true) as c_id \gset
set local role authenticated;
select pg_temp.as_user(:'c_id');
select throws_like(format($$insert into public.topic_votes (topic_id, user_id) values (%L, auth.uid())$$, :'t1'), '%has closed%', 'a closed topic refuses new votes');
select is((select (t ->> 'votes')::int from jsonb_array_elements(public.topic_list() -> 'topics') t where t ->> 'id' = :'t1'), 2, 'and shows its final count');
select pg_temp.as_user(:'admin_id');
select lives_ok(format($$select public.admin_set_topic_status(%L, 'open')$$, :'t1'), 'an admin reopens it');
select is((select (t ->> 'votes')::int from public.admin_topics() x, jsonb_array_elements(x) t where t ->> 'id' = :'t1'), 2, 'admins see counts');

-- ---------------- rate limit ----------------
reset role;
select 60 - count(*)::int as votes_left_in_hour from private.rate_limit_hits where user_id = :'c_id' and action = 'topic_vote' \gset
set local role authenticated;
select pg_temp.as_user(:'c_id');
select is((select count(*)::int from generate_series(1, :votes_left_in_hour) n
            where pg_temp.write_result(case when n % 2 = 1 then format($$insert into public.topic_votes (topic_id, user_id) values (%L, auth.uid())$$, :'t2')
                                            else format($$delete from public.topic_votes where topic_id = %L$$, :'t2') end) = 'saved'),
  :votes_left_in_hour, 'votes can change up to 60 times an hour');
select throws_like(format($$insert into public.topic_votes (topic_id, user_id) values (%L, auth.uid())$$, :'t3'), '%Too many changes%', 'then they are rate limited');
reset role;

-- ---------------- delete, audit, exports, account deletion ----------------
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select lives_ok(format($$select public.admin_delete_topic(%L)$$, :'t4'), 'an admin deletes a topic (and its votes)');
select throws_like(format($$select public.admin_delete_topic(%L)$$, :'t4'), '%No topic%', 'deleting it again is refused');
select is((public.admin_content_counts() ->> 'topics_open')::int, 3, 'the overview counts open topics');
reset role;
select is((select count(*)::int from public.audit_log where action like 'topic_%'), 8, 'every topic action is audited (4 created, edit, close, reopen, delete)');
select ok(not exists (select 1 from public.audit_log where details::text ~* 'fictional topic'), 'without the topic text');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(jsonb_array_length(public.export_my_data() -> 'topic_votes'), 2, 'Download my data includes the listener''s votes');
select pg_temp.as_user(:'owner_id');
select ok(jsonb_array_length(public.admin_export_everything() -> 'topics') = 3 and public.admin_export_everything() ? 'topic_votes', 'Export everything includes topics and votes');
select pg_temp.as_user(:'a_id');
select lives_ok('select public.delete_my_account()', 'A deletes their account');
reset role;
select is((select count(*)::int from public.topic_votes where user_id = :'a_id'), 0, 'their votes are removed');
select is((select count(*)::int from public.topic_votes where topic_id = :'t1'), 1, 'and the topic''s count drops to the remaining vote');

select * from finish();
rollback;
