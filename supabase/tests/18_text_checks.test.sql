-- "Check the text first": every check of public text counts toward the rate limit (accepted or not),
-- and changed text can only be saved after it passed a check, so the blocked-words list can't be
-- probed without limit by writing directly. Fictional words and names only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.hits(p_user uuid, p_action text) returns integer language sql as $$
  select count(*)::int from private.rate_limit_hits where user_id = p_user and action = p_action;
$$;
create function pg_temp.approvals(p_user uuid) returns integer language sql as $$
  select count(*)::int from private.text_approvals where user_id = p_user;
$$;

insert into private.blocked_terms (term, match_type, category) values ('grobble', 'word', 'profanity');
insert into private.reserved_names (name, match_type) values ('Zebra Crew', 'contains');
select private.qotw_apply(jsonb_build_object('schema', 1, 'current_episode', 3, 'questions',
  jsonb_build_array(jsonb_build_object('episode', 3, 'episode_title', 'Episode 3', 'text', 'Fictional question 3?', 'published_at', '2026-01-03T12:00:00Z'))));
select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'google', true) as b_id \gset
select pg_temp.new_user('banned@example.test', 'google', true) as banned_id \gset
insert into public.profiles (id) values (:'a_id'), (:'b_id'), (:'banned_id');
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table still has row-level security turned on');

-- ---------------- who can check ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok($$select public.check_text('comment', array['hello'])$$, '42501', null, 'signed-out visitors cannot check text');
reset role;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok('select count(*) from private.text_approvals', '42501', null, 'listeners cannot read approvals');
select throws_like($$select public.check_text('poem', array['hello'])$$, '%Unknown kind%', 'unknown kinds are refused');
select pg_temp.as_user(:'banned_id');
select throws_ok($$select public.check_text('comment', array['A fictional comment'])$$, '42501', null, 'a banned listener cannot check text');
select throws_ok($$insert into public.comments (episode, user_id, body) values (5, auth.uid(), 'A fictional comment')$$, '42501', null,
  'or save it');
reset role;

-- ---------------- check, then save ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.check_text('comment', array['  A fictional comment  ']), '{"ok": true}'::jsonb, 'clean text passes the check');
reset role;
select is(pg_temp.approvals(:'a_id'), 1, 'and is approved once');
select is(pg_temp.hits(:'a_id', 'comment'), 1, 'the check counts toward the comment limit');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select lives_ok($$insert into public.comments (episode, user_id, body) values (5, auth.uid(), 'A fictional comment')$$, 'the checked comment saves (trimming doesn''t matter)');
reset role;
select is(pg_temp.approvals(:'a_id'), 0, 'the approval is used up');
select is(pg_temp.hits(:'a_id', 'comment'), 1, 'and the save isn''t counted a second time');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_like($$insert into public.comments (episode, user_id, body) values (5, auth.uid(), 'A fictional comment')$$, '%try saving again%',
  'an approval works once');

-- ---------------- blocked text: counted, not approved ----------------
select is(public.check_text('comment', array['a grobble comment']), '{"ok": false}'::jsonb, 'blocked text fails the check without an error');
reset role;
select is(pg_temp.hits(:'a_id', 'comment'), 2, 'and still counts toward the limit');
select is(pg_temp.approvals(:'a_id'), 0, 'and is not approved');

-- ---------------- writing directly teaches nothing ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_like($$insert into public.comments (episode, user_id, body) values (5, auth.uid(), 'a grobble comment')$$, '%try saving again%',
  'unchecked blocked text is refused as "unchecked"');
select throws_like($$insert into public.comments (episode, user_id, body) values (5, auth.uid(), 'A clean but unchecked comment')$$, '%try saving again%',
  'and unchecked clean text gets exactly the same answer');
select public.check_text('comment', array['A fictional reply']);
reset role;
select pg_temp.as_user(:'b_id');
set local role authenticated;
select pg_temp.as_user(:'b_id');
select throws_like($$insert into public.comments (episode, user_id, body) values (5, auth.uid(), 'A fictional reply')$$, '%try saving again%',
  'another listener cannot use someone else''s approval');
select pg_temp.as_user(:'a_id');
select throws_like($$insert into public.feedback (user_id, message_type, subject, message) values (auth.uid(), 'Other', 'A fictional reply', 'A fictional reply')$$,
  '%try saving again%', 'an approval only works for the kind of text it was checked for');
reset role;
update private.text_approvals set expires_at = now() - interval '1 second' where user_id = :'a_id';
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_like($$insert into public.comments (episode, user_id, body) values (5, auth.uid(), 'A fictional reply')$$, '%try saving again%',
  'approvals expire');
reset role;

-- ---------------- every kind of public text ----------------
set local role authenticated;
select pg_temp.as_user(:'b_id');
select is(public.check_text('qotw_answer', array['A fictional answer']) ->> 'ok', 'true', 'answers are checked');
select lives_ok($$insert into public.qotw_answers (episode, user_id, body) values (3, auth.uid(), 'A fictional answer')$$, 'and then save');
select throws_like($$update public.qotw_answers set body = 'An unchecked edit' where user_id = auth.uid()$$, '%try saving again%', 'edits need a check too');
select is(public.check_text('roster_request', array['Fictional goals', 'Fictional projects'], array['Fictional Ign']) ->> 'ok', 'true', 'roster requests are checked');
select lives_ok($$insert into public.roster_requests (user_id, ally_code, goals, current_projects, in_game_name)
                  values (auth.uid(), '123456789', 'Fictional goals', 'Fictional projects', 'Fictional Ign')$$, 'and then save');
select lives_ok($$update public.roster_requests set status = 'closed' where user_id = auth.uid()$$, 'withdrawing changes no text, so needs no check');
select is(public.check_text('feedback', array['A fictional subject', 'A fictional message']) ->> 'ok', 'true', 'feedback is checked');
select lives_ok($$insert into public.feedback (user_id, message_type, subject, message) values (auth.uid(), 'Other', 'A fictional subject', 'A fictional message')$$, 'and then saves');
select lives_ok($$update public.feedback set message_type = 'Suggestion' where user_id = auth.uid()$$, 'changing only the type needs no check');
select is(public.check_text('profile', array['A fictional bio'], array['Fictional Ben', 'Fictional Ign']) ->> 'ok', 'true', 'profile text and names are checked');
select lives_ok($$update public.profiles set display_name = 'Fictional Ben', in_game_name = 'Fictional Ign', bio = 'A fictional bio' where id = auth.uid()$$, 'and then save');
select lives_ok($$update public.profiles set ally_code = '987654321' where id = auth.uid()$$, 'changing a field without text needs no check');
select throws_like($$update public.profiles set bio = 'An unchecked bio' where id = auth.uid()$$, '%try saving again%', 'but changing text does');
-- The site saves profiles with an upsert (insert, then update on conflict): checked once, counted once.
reset role;
select pg_temp.hits(:'b_id', 'profile_write') as profile_hits \gset
set local role authenticated;
select pg_temp.as_user(:'b_id');
select lives_ok($$insert into public.profiles (id, display_name, in_game_name, bio, ally_code) values (auth.uid(), 'Fictional Ben', 'Fictional Ign', 'A fictional bio', '111222333')
                  on conflict (id) do update set display_name = excluded.display_name, in_game_name = excluded.in_game_name, bio = excluded.bio, ally_code = excluded.ally_code$$,
  'an upsert that changes no text needs no check');
select throws_like($$insert into public.profiles (id, bio) values (auth.uid(), 'Another unchecked bio') on conflict (id) do update set bio = excluded.bio$$,
  '%try saving again%', 'an upsert that changes text needs one');
select public.check_text('profile', array['Another fictional bio']);
select lives_ok($$insert into public.profiles (id, display_name, in_game_name, bio) values (auth.uid(), 'Fictional Ben', 'Fictional Ign', 'Another fictional bio')
                  on conflict (id) do update set bio = excluded.bio$$, 'and saves after the check');
reset role;
select is(pg_temp.hits(:'b_id', 'profile_write'), :profile_hits + 2, 'the no-text upsert and the checked one each count once');
set local role authenticated;
select pg_temp.as_user(:'b_id');
select is(public.check_text('profile', '{}', array['Zebra Crew']) ->> 'ok', 'false', 'reserved names fail the name check');
select is(public.check_text('profile', '{}', array['Fictiоnal']) ->> 'ok', 'false', 'look-alike letters fail it too');
select is(public.check_text('comment', array[repeat('x', 1001)]), '{"ok": false, "reason": "too_long"}'::jsonb, 'overlong text is answered as too long');
reset role;
select is(pg_temp.hits(:'b_id', 'qotw_answer'), 1, 'one answer saved = one counted attempt');
select is(pg_temp.hits(:'b_id', 'roster_request'), 2, 'the request (checked) and the withdrawal (no text) each count once');
select is(pg_temp.hits(:'b_id', 'feedback'), 2, 'the message (checked) and the type change each count once');
select is(pg_temp.hits(:'b_id', 'comment'), 0, 'the too-long answer was not counted');

-- ---------------- probing runs into the limit ----------------
-- Feedback allows 10 an hour. A has none yet: nine blocked checks, then one more check of any text.
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((select count(*)::int from generate_series(1, 10) n where public.check_text('feedback', array[format('grobble probe %s', n)]) ->> 'ok' = 'false'),
  10, 'ten blocked checks in a row are each answered "not ok"');
select throws_like($$select public.check_text('feedback', array['A clean fictional message'])$$, '%Too many changes%',
  'after ten checks, even clean text gets "too many changes" for the hour');
select throws_like($$select public.check_text('feedback', array['grobble again'])$$, '%Too many changes%',
  'and so does a probe: the answer no longer depends on the text');
reset role;
select is(pg_temp.hits(:'a_id', 'feedback'), 10, 'all ten checks were counted');

-- ---------------- maintenance is unaffected ----------------
select set_config('request.jwt.claims', '', true);
select lives_ok(format($$insert into public.comments (episode, user_id, body) values (5, %L, 'A maintenance comment')$$, :'b_id'),
  'maintenance in the SQL editor saves without a check');
select throws_like(format($$insert into public.comments (episode, user_id, body) values (5, %L, 'grobble')$$, :'b_id'),
  '%isn''t allowed%', 'and the filter still applies there');

select * from finish();
rollback;
