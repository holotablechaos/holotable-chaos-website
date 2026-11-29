-- Searching public comments. Fictional people and words only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql
\ir _direct_text_writes.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.bodies(p jsonb) returns text[] language sql as $$
  select coalesce(array_agg(c ->> 'body' order by (c ->> 'created_at')::timestamptz desc), '{}') from jsonb_array_elements(p -> 'comments') c;
$$;

select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'google', true) as b_id \gset
insert into public.profiles (id, display_name) values (:'a_id', 'Fictional Ana'), (:'b_id', 'Fictional Ben');
update public.member_settings set show_badges = false where user_id = :'b_id';
insert into private.earned_badges (user_id, badge_key) values (:'a_id', 'first_word'), (:'b_id', 'first_word');
insert into public.comments (episode, user_id, body, created_at) values
  (16, :'a_id', 'The Fictional Dreadnought wins every Grand Arena', now() - interval '3 hours'),
  (12, :'b_id', 'My fictional dreadnought fleet is slow', now() - interval '2 hours'),
  (12, :'b_id', 'A hidden fictional dreadnought comment', now() - interval '1 hour'),
  (12, :'a_id', 'Nothing to see here', now() - interval '30 minutes');
update public.comments set hidden_at = now() where body like 'A hidden%';
insert into public.comments (episode, user_id, parent_id, body)
  select 16, :'b_id', id, 'A fictional dreadnought reply' from public.comments where body like 'The Fictional Dreadnought%';

-- ---------------- signed out ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select is(pg_temp.bodies(public.search_comments('dreadnought')),
  array['A fictional dreadnought reply', 'My fictional dreadnought fleet is slow', 'The Fictional Dreadnought wins every Grand Arena'],
  'signed-out visitors find visible comments and replies, newest first, case-insensitive');
select ok(public.search_comments('dreadnought')::text !~ 'A hidden', 'hidden comments never appear');
select is((select c ->> 'episode' from jsonb_array_elements(public.search_comments('Grand Arena') -> 'comments') c), '16', 'each result says its episode (to link to it)');
select is((select c -> 'author' ->> 'name' from jsonb_array_elements(public.search_comments('Grand Arena') -> 'comments') c), 'Fictional Ana', 'and its author''s display name');
select ok((select c -> 'author' -> 'badges' from jsonb_array_elements(public.search_comments('Grand Arena') -> 'comments') c) @> '[{"key": "first_word"}]',
  'badges show for authors whose switch is on');
select is((select c -> 'author' -> 'badges' from jsonb_array_elements(public.search_comments('fleet is slow') -> 'comments') c), '[]'::jsonb,
  'and not for authors whose switch is off');
select ok(public.search_comments('dreadnought')::text !~ 'example\.test|reported|liked|hidden_at', 'nothing beyond what the episode page shows');
select throws_like($$select public.search_comments('ab')$$, '%3 to 60%', 'queries need at least 3 characters');
select throws_like(format($$select public.search_comments(%L)$$, repeat('x', 61)), '%3 to 60%', 'and at most 60');
select is(jsonb_array_length(public.search_comments('%') -> 'comments'), 0, 'wildcards are treated as text, not patterns') from (select 1) x where false;
select is(jsonb_array_length(public.search_comments('100%') -> 'comments'), 0, 'a percent sign matches only a literal percent sign');
select is(jsonb_array_length(public.search_comments('fictional', null, null, 500) -> 'comments'), 3, 'results are capped (and there are 3 visible matches)');
select is(jsonb_array_length(public.search_comments('fictional', null, null, 2) -> 'comments'), 2, 'a page can be smaller');
select (c ->> 'created_at') as cur_created, (c ->> 'id') as cur_id
  from jsonb_array_elements(public.search_comments('fictional', null, null, 2) -> 'comments') with ordinality x(c, n) where n = 2 \gset
select is(pg_temp.bodies(public.search_comments('fictional', :'cur_created', :'cur_id', 2)), array['The Fictional Dreadnought wins every Grand Arena'],
  'the cursor continues to older results');
reset role;

-- Edits show the current text; hiding or deleting removes a comment straight away.
update public.comments set body = 'Renamed fictional flagship' where body like 'My fictional dreadnought%';
set local role anon;
select is(pg_temp.bodies(public.search_comments('flagship')), array['Renamed fictional flagship'], 'search shows a comment''s current text');
select is(jsonb_array_length(public.search_comments('fleet is slow') -> 'comments'), 0, 'not its old text');
reset role;
update public.comments set hidden_at = now() where body = 'Renamed fictional flagship';
delete from public.comments where body = 'A fictional dreadnought reply';
set local role anon;
select is(jsonb_array_length(public.search_comments('flagship') -> 'comments'), 0, 'a hidden comment disappears from search');
select is(jsonb_array_length(public.search_comments('dreadnought reply') -> 'comments'), 0, 'and so does a deleted one');
reset role;

-- ---------------- signed in: rate limited ----------------
select 300 - count(*)::int as searches_left from private.rate_limit_hits where user_id = :'a_id' and action = 'search' \gset
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((select count(*)::int from generate_series(1, :searches_left) where public.search_comments('fictional') ? 'comments'), :searches_left, 'signed-in listeners get 300 searches an hour');
select throws_like($$select public.search_comments('fictional')$$, '%Too many changes%', 'then search is rate limited');
reset role;
select ok(exists (select 1 from pg_indexes where indexname = 'comments_body_search'), 'a trigram index supports the search');

select * from finish();
rollback;
