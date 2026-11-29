-- Earned badges, milestones and the "Show my badges" switch. Fictional people, episodes and dates only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql
\ir _direct_text_writes.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.has_badge(p_user uuid, p_key text) returns boolean language sql as $$
  select exists (select 1 from private.earned_badges where user_id = p_user and badge_key = p_key);
$$;
create function pg_temp.eval(p_user uuid) returns void language sql as $$ select private.evaluate_badges(p_user) $$;
create function pg_temp.listen(p_user uuid, p_episode integer, p_completions integer) returns void language sql as $$
  insert into private.listening_episodes (user_id, episode, completions) values (p_user, p_episode, p_completions)
  on conflict (user_id, episode) do update set completions = excluded.completions;
$$;

-- Founding Member cutoff for this test: a fictional date long ago, so the accounts below don't qualify by default.
update private.site_settings set founding_member_cutoff = '2001-01-01T05:00:00Z';
insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'discord', true) as b_id \gset
select pg_temp.new_user('c@example.test', 'google', true) as c_id \gset
select pg_temp.new_user('banned@example.test', 'google', true) as banned_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
insert into public.profiles (id, display_name) values (:'a_id', 'Fictional Ana'), (:'b_id', 'Fictional Ben'), (:'c_id', 'Fictional Cy');
insert into public.episodes (number, title, published_at, duration_seconds) values
  (1, 'Fictional episode one', '2026-01-01T12:00:00Z', 1200), (2, 'Fictional episode two', '2026-02-01T12:00:00Z', 1200),
  (3, 'Fictional episode three', now() - interval '1 hour', 1200);

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table still has row-level security turned on');
select is((select count(*)::int from private.badge_catalog where kind = 'badge'), 29, 'the catalog has 29 badges');
select is((select count(*)::int from private.badge_catalog where key = 'first_answer'), 0, 'First Answer is gone (it duplicated Rookie)');
select is((select array_agg(key order by key) from private.badge_catalog where hidden),
  array['completionist', 'connected', 'crossfader', 'day_one', 'early_listener', 'fan_favorite', 'thread_starter'], 'seven badges are hidden');
select is((select count(*)::int from private.badge_catalog where key ~ 'staff|admin|award|report|feedback|ally|swgoh|login|streak_login'), 0,
  'there are no staff, admin, award, report, feedback, ally code, SWGOH.GG or log-in badges');

-- ---------------- access matrix ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok('select count(*) from public.member_settings', '42501', null, 'signed-out visitors cannot read settings');
select throws_ok('select count(*) from private.earned_badges', '42501', null, 'or earned badges');
select throws_ok('select count(*) from private.badge_catalog', '42501', null, 'or the badge catalog');
select throws_ok('select public.my_badges()', '42501', null, 'or call my_badges');
select throws_ok($$select public.record_listening(1, gen_random_uuid(), 10)$$, '42501', null, 'or report listening');
select is((select count(*)::int from public.episodes), 3, 'episode details are public');
reset role;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok('select count(*) from private.earned_badges', '42501', null, 'listeners cannot read the earned-badges table');
select throws_ok('select count(*) from private.badge_catalog', '42501', null, 'or the catalog (hidden badges stay secret)');
select throws_ok('select count(*) from private.listening_devices', '42501', null, 'or listening activity');
select throws_ok($$insert into private.earned_badges (user_id, badge_key) values (auth.uid(), 'completionist')$$, '42501', null, 'nobody can write badges directly');
select throws_ok($$update public.member_settings set show_badges = false$$, '42501', null, 'settings change only through the functions');
select throws_ok($$insert into public.episodes (number) values (99)$$, '42501', null, 'listeners cannot add episodes');
select is((select count(*)::int from public.member_settings), 1, 'a listener sees only their own settings row');
select pg_temp.as_user(:'banned_id');
reset role;
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');
set local role authenticated;
select pg_temp.as_user(:'banned_id');
select throws_ok('select public.set_show_badges(false)', '42501', null, 'a banned listener cannot change the switch');
select lives_ok($$select public.record_listening(1, gen_random_uuid(), 10)$$, 'listening reports from a banned listener are ignored quietly');
reset role;
select is((select count(*)::int from private.listening_devices where user_id = :'banned_id'), 0, 'and nothing is stored');

-- ---------------- listening rules ----------------
select pg_temp.listen(:'a_id', 1, 1);
select pg_temp.eval(:'a_id');
select ok(pg_temp.has_badge(:'a_id', 'first_listen') and pg_temp.has_badge(:'a_id', 'm_first_listen'), 'one credited listen earns First Listen and the milestone');
select ok(not pg_temp.has_badge(:'a_id', 'archive'), 'one of three episodes is not the archive');
select pg_temp.listen(:'a_id', 2, 1);
select pg_temp.listen(:'a_id', 3, 1);
select pg_temp.eval(:'a_id');
select ok(pg_temp.has_badge(:'a_id', 'archive') and pg_temp.has_badge(:'a_id', 'm_archive'), 'every existing episode listened earns Archive');
insert into public.episodes (number, title, duration_seconds) values (4, 'Fictional episode four', 1200);
select pg_temp.eval(:'a_id');
select ok(pg_temp.has_badge(:'a_id', 'archive'), 'Archive stays earned when a new episode appears');
select ok(not pg_temp.has_badge(:'a_id', 'completionist'), 'Completionist needs a second full listen of everything');
select pg_temp.listen(:'a_id', e, 2) from generate_series(1, 3) e;
select pg_temp.eval(:'a_id');
select ok(not pg_temp.has_badge(:'a_id', 'completionist'), 'not while a newer episode has not been heard twice');
select pg_temp.listen(:'a_id', 4, 2);
select pg_temp.eval(:'a_id');
select ok(pg_temp.has_badge(:'a_id', 'completionist'), 'every episode heard twice, after Archive, earns Completionist');
select is((select announced from private.completionist_events where user_id = :'a_id'), false, 'and records a not-yet-announced event for Phase 5');
select ok(not exists (select 1 from net.http_request_queue where convert_from(body, 'utf8') ~* 'completionist'), 'nothing is posted to Discord');
-- Counts: 10 and 25 credited listens.
select pg_temp.listen(:'b_id', e, 1) from generate_series(1, 9) e;
select pg_temp.eval(:'b_id');
select ok(not pg_temp.has_badge(:'b_id', 'tuned_in'), 'nine listens are not Tuned In');
select pg_temp.listen(:'b_id', 10, 1);
select pg_temp.eval(:'b_id');
select ok(pg_temp.has_badge(:'b_id', 'tuned_in') and pg_temp.has_badge(:'b_id', 'm_ten_listens'), 'ten listens earn Tuned In and the milestone');
select pg_temp.listen(:'b_id', e, 1) from generate_series(11, 25) e;
select pg_temp.eval(:'b_id');
select ok(pg_temp.has_badge(:'b_id', 'binge_listener'), 'twenty-five listens earn Binge Listener');
-- Early Listener and Day One: at least 5 minutes of playback within 24 hours of release.
insert into private.listening_episodes (user_id, episode, early_seconds) values (:'c_id', 1, 299);
select pg_temp.eval(:'c_id');
select ok(not pg_temp.has_badge(:'c_id', 'early_listener'), 'four minutes 59 seconds early is not enough');
update private.listening_episodes set early_seconds = 300 where user_id = :'c_id' and episode = 1;
select pg_temp.eval(:'c_id');
select ok(pg_temp.has_badge(:'c_id', 'early_listener'), 'five minutes early earns Early Listener');
insert into private.listening_episodes (user_id, episode, early_seconds) select :'c_id', e, 300 from generate_series(2, 4) e;
select pg_temp.eval(:'c_id');
select ok(not pg_temp.has_badge(:'c_id', 'day_one'), 'four early episodes are not Day One');
insert into private.listening_episodes (user_id, episode, early_seconds) values (:'c_id', 5, 300);
select pg_temp.eval(:'c_id');
select ok(pg_temp.has_badge(:'c_id', 'day_one'), 'five early episodes earn Day One');
-- Crossfader: 2+ minutes on each of two devices, 2+ minutes apart, and the second finishes.
insert into private.listening_devices (user_id, episode, device_id, played_seconds, first_played_at, last_played_at, finished_at) values
  (:'b_id', 7, '00000000-0000-0000-0000-00000000000a', 120, now() - interval '1 hour', now() - interval '50 minutes', null),
  (:'b_id', 7, '00000000-0000-0000-0000-00000000000b', 119, now() - interval '49 minutes', now() - interval '10 minutes', now());
select pg_temp.eval(:'b_id');
select ok(not pg_temp.has_badge(:'b_id', 'crossfader'), 'one minute 59 seconds on the second device is not enough');
update private.listening_devices set first_played_at = now() - interval '48 minutes 30 seconds', played_seconds = 300
 where user_id = :'b_id' and device_id = '00000000-0000-0000-0000-00000000000b';
select pg_temp.eval(:'b_id');
select ok(not pg_temp.has_badge(:'b_id', 'crossfader'), 'stretches less than 2 minutes apart don''t count');
update private.listening_devices set first_played_at = now() - interval '47 minutes', finished_at = null
 where user_id = :'b_id' and device_id = '00000000-0000-0000-0000-00000000000b';
select pg_temp.eval(:'b_id');
select ok(not pg_temp.has_badge(:'b_id', 'crossfader'), 'the second device has to finish the episode');
update private.listening_devices set finished_at = now() where user_id = :'b_id' and device_id = '00000000-0000-0000-0000-00000000000b';
select pg_temp.eval(:'b_id');
select ok(pg_temp.has_badge(:'b_id', 'crossfader'), 'two devices, 2+ minutes each and apart, finished on the second: Crossfader');
-- Curator: 10 favorites.
insert into public.episode_lists (user_id, list, episode) select :'c_id', 'favorite', e from generate_series(1, 10) e;
select ok(pg_temp.has_badge(:'c_id', 'curator'), 'ten favorites earn Curator (straight away, from the trigger)');

-- ---------------- real playback only ----------------
set local role authenticated;
select pg_temp.as_user(:'c_id');
select lives_ok($$select public.record_listening(1, '00000000-0000-0000-0000-0000000000c1', 5000)$$, 'a report claiming 5000 seconds');
reset role;
select is((select played_seconds from private.listening_devices where user_id = :'c_id' and device_id = '00000000-0000-0000-0000-0000000000c1'), 20,
  'is capped (the first report from a device counts at most 20 seconds)');
set local role authenticated;
select pg_temp.as_user(:'c_id');
select public.record_listening(1, '00000000-0000-0000-0000-0000000000c1', 30);
reset role;
select is((select played_seconds from private.listening_devices where user_id = :'c_id' and device_id = '00000000-0000-0000-0000-0000000000c1'), 23,
  'and later reports by the time that has passed (no time passed here, so 3 seconds)');
set local role authenticated;
select pg_temp.as_user(:'c_id');
select public.record_listening(2, '00000000-0000-0000-0000-0000000000c1', 0, true, 1200);
reset role;
select is((select completions from private.listening_episodes where user_id = :'c_id' and episode = 2), 0,
  'jumping to the end without playback is not a listen');
update private.listening_episodes set seconds_since_completion = 600 where user_id = :'c_id' and episode = 2;
set local role authenticated;
select pg_temp.as_user(:'c_id');
select public.record_listening(2, '00000000-0000-0000-0000-0000000000c1', 0, true, 1200);
reset role;
select is((select completions from private.listening_episodes where user_id = :'c_id' and episode = 2), 1,
  'finishing after real playback of half the episode is a listen');
select is((select seconds_since_completion from private.listening_episodes where user_id = :'c_id' and episode = 2), 0, 'and starts the count again');
select ok(pg_temp.has_badge(:'c_id', 'first_listen'), 'which earns First Listen through the player');
select set_config('request.jwt.claims', '', true);  -- the setup below runs as maintenance

-- ---------------- Question of the Week rules ----------------
select private.qotw_apply(jsonb_build_object('schema', 1, 'current_episode', 13, 'questions',
  (select jsonb_agg(jsonb_build_object('episode', e, 'episode_title', 'Episode ' || e, 'text', 'Fictional question ' || e || '?',
                                       'published_at', '2026-01-01T12:00:00Z')) from generate_series(1, 13) e)));
insert into public.qotw_answers (episode, user_id, body) values (1, :'c_id', 'A fictional answer');
select ok(pg_temp.has_badge(:'c_id', 'rookie') and pg_temp.has_badge(:'c_id', 'm_first_answer'),
  'one answer earns Rookie and the first-answer milestone');
select ok(not pg_temp.has_badge(:'c_id', 'first_answer'), 'and nothing tries to award First Answer');
insert into public.qotw_answers (episode, user_id, body) select e, :'c_id', 'A fictional answer' from generate_series(3, 5) e;
select ok(pg_temp.has_badge(:'c_id', 'on_a_roll'), 'three questions in a row earn On a Roll');
select ok(not pg_temp.has_badge(:'c_id', 'regular'), 'four answers are not Regular');
insert into public.qotw_answers (episode, user_id, body) select e, :'c_id', 'A fictional answer' from generate_series(6, 13) e;
select ok(pg_temp.has_badge(:'c_id', 'regular') and pg_temp.has_badge(:'c_id', 'veteran'), 'twelve answers earn Regular and Veteran');
select ok(pg_temp.has_badge(:'c_id', 'streak_keeper'), 'eleven in a row earn Streak Keeper');
select ok(not pg_temp.has_badge(:'c_id', 'legend'), 'but not Legend');
select set_config('app.feature_change', 'on', true);
update public.qotw_answers set featured_at = now() where user_id = :'c_id' and episode = 4;
select set_config('app.feature_change', 'off', true);
select ok(pg_temp.has_badge(:'c_id', 'featured_voice'), 'a featured answer earns Featured Voice');
-- Crowd Favorite: 10 upvotes from other, non-banned listeners on one answer (closed question 1).
create function pg_temp.voters(n integer) returns setof uuid language sql as $$
  select pg_temp.new_user(format('voter%s@example.test', g), 'google', true) from generate_series(1, n) g;
$$;
create table pg_temp.voter_ids as select v as id from pg_temp.voters(10) v;
insert into public.qotw_answer_votes (answer_id, user_id)
  select (select id from public.qotw_answers where user_id = :'c_id' and episode = 1), id from pg_temp.voter_ids limit 9;
insert into public.bans (user_id) select id from pg_temp.voter_ids offset 9;
insert into public.qotw_answer_votes (answer_id, user_id)
  select (select id from public.qotw_answers where user_id = :'c_id' and episode = 1), id from pg_temp.voter_ids offset 9;
select ok(not pg_temp.has_badge(:'c_id', 'crowd_favorite'), 'nine upvotes plus one from a banned account are not Crowd Favorite');
delete from public.bans where user_id in (select id from pg_temp.voter_ids);
select pg_temp.eval(:'c_id');
select ok(pg_temp.has_badge(:'c_id', 'crowd_favorite'), 'ten upvotes from others earn Crowd Favorite');

-- ---------------- comment rules ----------------
insert into public.comments (episode, user_id, body) values (1, :'b_id', 'A fictional first comment');
select ok(pg_temp.has_badge(:'b_id', 'first_word') and pg_temp.has_badge(:'b_id', 'm_first_comment'), 'a first comment earns First Word and the milestone');
insert into public.comments (episode, user_id, body) select 1, :'b_id', 'Fictional comment ' || n from generate_series(2, 9) n;
select ok(not pg_temp.has_badge(:'b_id', 'in_the_conversation'), 'nine comments are not In the Conversation');
insert into public.comments (episode, user_id, body) values (1, :'b_id', 'Fictional comment 10');
select ok(pg_temp.has_badge(:'b_id', 'in_the_conversation'), 'ten comments earn In the Conversation');
-- Thread Starter: 5 of B's comments get replies from others (B replying to themselves doesn't count).
insert into public.comments (episode, user_id, parent_id, body)
  select 1, :'b_id', id, 'Talking to myself' from public.comments where user_id = :'b_id' and parent_id is null;
select ok(not pg_temp.has_badge(:'b_id', 'thread_starter'), 'replying to your own comments is not Thread Starter');
select ok(pg_temp.has_badge(:'b_id', 'good_replier'), 'ten replies earn Good Replier');
insert into public.comments (episode, user_id, parent_id, body)
  select 1, :'c_id', id, 'A fictional reply' from public.comments where user_id = :'b_id' and parent_id is null order by created_at limit 5;
select ok(pg_temp.has_badge(:'b_id', 'thread_starter'), 'five comments with replies from others earn Thread Starter');
-- Likes: Fan Favorite (10 on one comment) and Well Liked (25 across comments), from others, not banned, visible only.
select id as liked from public.comments where user_id = :'b_id' and body = 'A fictional first comment' \gset
insert into public.comment_likes (comment_id, user_id) select :'liked', id from pg_temp.voter_ids limit 9;
select ok(not pg_temp.has_badge(:'b_id', 'fan_favorite'), 'nine likes are not Fan Favorite');
insert into public.comment_likes (comment_id, user_id) select :'liked', id from pg_temp.voter_ids offset 9;
select ok(pg_temp.has_badge(:'b_id', 'fan_favorite'), 'ten likes from others on one comment earn Fan Favorite');
-- 10 + 10 = 20 likers, one like on a comment that is then hidden, and 4 more: 24 that count (25 with the hidden one).
insert into public.comment_likes (comment_id, user_id)
  select c.id, v.id from (select id from public.comments where user_id = :'b_id' and body = 'Fictional comment 2') c, pg_temp.voter_ids v;
insert into public.comment_likes (comment_id, user_id) select id, (select id from pg_temp.voter_ids offset 5 limit 1) from public.comments where body = 'Fictional comment 4';
update public.comments set hidden_at = now() where user_id = :'b_id' and body = 'Fictional comment 4';
insert into public.comment_likes (comment_id, user_id)
  select c.id, v.id from (select id from public.comments where user_id = :'b_id' and body = 'Fictional comment 3') c, (select id from pg_temp.voter_ids limit 4) v;
select ok(not pg_temp.has_badge(:'b_id', 'well_liked'), 'twenty-four likers across visible comments are not Well Liked (a like on a hidden comment doesn''t count)');
delete from public.comment_likes where user_id = (select id from pg_temp.voter_ids limit 1) and comment_id = (select id from public.comments where body = 'Fictional comment 3');
insert into public.comment_likes (comment_id, user_id) select id, (select id from pg_temp.voter_ids limit 1) from public.comments where body = 'Fictional comment 3';
select ok(not pg_temp.has_badge(:'b_id', 'well_liked'), 'unliking and liking again adds nothing');
insert into public.comment_likes (comment_id, user_id) select id, (select id from pg_temp.voter_ids offset 5 limit 1) from public.comments where body = 'Fictional comment 5';
select ok(pg_temp.has_badge(:'b_id', 'well_liked'), 'the twenty-fifth liker earns Well Liked');
-- Deleting the comments later never removes the badges.
delete from public.comments where user_id = :'b_id';
select pg_temp.eval(:'b_id');
select ok(pg_temp.has_badge(:'b_id', 'first_word') and pg_temp.has_badge(:'b_id', 'fan_favorite'), 'deleting comments never removes a badge');

-- ---------------- account rules ----------------
update public.profiles set in_game_name = 'Fictional Ign' where id = :'c_id';
select ok(not pg_temp.has_badge(:'c_id', 'profile_complete'), 'a display name and in-game name without a picture choice are not Profile Complete');
update public.profiles set avatar_source = 'initials' where id = :'c_id';
select ok(pg_temp.has_badge(:'c_id', 'profile_complete'), 'choosing initials completes the profile (no avatar, ally code or bio needed)');
insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values ('fictional-discord-id', :'c_id', jsonb_build_object('sub', 'fictional-discord-id', 'email', 'c@example.test'), 'discord', now(), now(), now());
select pg_temp.eval(:'c_id');
select ok(pg_temp.has_badge(:'c_id', 'connected'), 'Discord and Google both linked earn Connected');
insert into public.roster_requests (user_id, ally_code, goals) values (:'c_id', '123456789', 'Fictional goals');
select ok(pg_temp.has_badge(:'c_id', 'm_first_roster_request') and not pg_temp.has_badge(:'c_id', 'roster_reviewed'), 'a request is a milestone, not yet a badge');
update public.roster_requests set status = 'aired', aired_episode = 2 where user_id = :'c_id';
select ok(pg_temp.has_badge(:'c_id', 'roster_reviewed'), 'an aired request earns Roster Reviewed');
update auth.users set created_at = now() - interval '366 days' where id = :'c_id';
select pg_temp.eval(:'c_id');
select ok(pg_temp.has_badge(:'c_id', 'one_year_in'), 'a year-old account earns One Year In');

-- ---------------- Founding Member cutoff (fictional cutoff 2001-01-01T05:00:00Z) ----------------
select pg_temp.new_user('early@example.test', 'google', true) as early_id \gset
select pg_temp.new_user('exact@example.test', 'google', true) as exact_id \gset
select pg_temp.new_user('late@example.test', 'google', true) as late_id \gset
select ok(not pg_temp.has_badge(:'early_id', 'founding_member'), 'an account created after the cutoff does not earn Founding Member');
update auth.users set created_at = '2001-01-01T04:59:59Z' where id = :'early_id';
update auth.users set created_at = '2001-01-01T05:00:00Z' where id = :'exact_id';
update auth.users set created_at = '2001-01-01T05:00:01Z' where id = :'late_id';
select pg_temp.eval(u) from unnest(array[:'early_id', :'exact_id', :'late_id']::uuid[]) u;
select ok(pg_temp.has_badge(:'early_id', 'founding_member'), 'one second before the cutoff: Founding Member');
select ok(not pg_temp.has_badge(:'exact_id', 'founding_member'), 'exactly at the cutoff: no');
select ok(not pg_temp.has_badge(:'late_id', 'founding_member'), 'one second after: no');
select is((select earned_at from private.earned_badges where user_id = :'early_id' and badge_key = 'founding_member'), '2001-01-01T04:59:59Z'::timestamptz,
  'it is dated from when the account was created');
update private.site_settings set founding_member_cutoff = '2000-01-01T05:00:00Z';
select pg_temp.eval(:'early_id');
select ok(pg_temp.has_badge(:'early_id', 'founding_member'), 'moving the cutoff earlier later never removes it');
update private.site_settings set founding_member_cutoff = '2030-01-01T05:00:00Z';
select pg_temp.new_user('new@example.test', 'google', true) as new_id \gset
select ok(pg_temp.has_badge(:'new_id', 'founding_member'), 'with a future cutoff, a new account earns it the moment it exists');

-- ---------------- my_badges: hidden badges are never revealed before they are earned ----------------
set local role authenticated;
select pg_temp.as_user(:'new_id');
select is((public.my_badges() ->> 'hidden_locked')::int, 7, 'a new listener has seven hidden "???" slots');
select ok(public.my_badges()::text !~* 'completionist|crossfader|day one|early listener|fan favorite|thread starter|connected|two devices|archive twice|always public|discord and google|24 hours',
  'and nothing in the response names or describes a hidden badge');
select ok(public.my_badges() -> 'locked' @> '[{"name": "Archive"}]', 'visible badges not yet earned are listed with their rules');
select ok(not (public.my_badges()::text ~ '\mnull\M|undefined'), 'no null or undefined text');
select pg_temp.as_user(:'a_id');
select is((select e ->> 'description' from jsonb_array_elements(public.my_badges() -> 'earned') e where e ->> 'key' = 'completionist'),
  'You listened to the entire archive twice. This badge is always public: it stays visible next to your name even if you''ve turned badges off.',
  'an earned Completionist says plainly that it is always public');
select is((public.my_badges() ->> 'celebrate')::boolean, true, 'and its owner gets a one-time celebration');
select lives_ok('select public.dismiss_celebration()', 'which they can dismiss');
select is((public.my_badges() ->> 'celebrate')::boolean, false, 'and it does not come back');
select is((select array_agg(m ->> 'name' order by m ->> 'name') from jsonb_array_elements(public.my_badges() -> 'milestones') m),
  array['Entire archive completed', 'First episode listened'], 'milestones are listed privately, with the ones reached');
reset role;

-- ---------------- who sees whose badges ----------------
insert into public.comments (episode, user_id, body) values (2, :'a_id', 'Ana''s fictional comment'), (2, :'c_id', 'Cy''s fictional comment'),
  (2, :'banned_id', 'A banned fictional comment');
create function pg_temp.badges_of(p_name text) returns jsonb language sql as $$
  select c -> 'author' -> 'badges' from jsonb_array_elements(public.episode_comments(2) -> 'comments') c where c -> 'author' ->> 'name' = p_name;
$$;
set local role authenticated;
select pg_temp.as_user(:'b_id');
select ok(jsonb_array_length(pg_temp.badges_of('Fictional Cy')) between 1 and 3, 'with the switch on, a comment author''s badges are shown (up to 3)');
select pg_temp.as_user(:'c_id');
select lives_ok('select public.set_show_badges(false)', 'Cy turns badges off');
select pg_temp.as_user(:'a_id');
select lives_ok('select public.set_show_badges(false)', 'Ana turns badges off too');
select pg_temp.as_user(:'b_id');
select is(pg_temp.badges_of('Fictional Cy'), '[]'::jsonb, 'with the switch off, another listener sees no badges');
select is(pg_temp.badges_of('Fictional Ana'), '[{"key": "completionist", "name": "Completionist", "always_public": true}]'::jsonb,
  'except an earned Completionist, which stays visible');
reset role;
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select is(pg_temp.badges_of('Fictional Cy'), '[]'::jsonb, 'signed-out readers see no badges for someone with the switch off');
select ok(pg_temp.badges_of('Fictional Ana') @> '[{"key": "completionist"}]', 'but do see an earned Completionist');
reset role;
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select ok(jsonb_array_length(pg_temp.badges_of('Fictional Cy')) >= 1, 'admins see badges regardless of the switch');
reset role;
insert into private.earned_badges (user_id, badge_key) values (:'banned_id', 'first_word'), (:'banned_id', 'completionist') on conflict do nothing;
set local role authenticated;
select pg_temp.as_user(:'b_id');
select is((select c -> 'author' -> 'badges' from jsonb_array_elements(public.episode_comments(2) -> 'comments') c
            where c ->> 'body' = 'A banned fictional comment'), '[]'::jsonb, 'a banned person''s badges, even Completionist, are not shown');
select pg_temp.as_user(:'new_id');
select ok(public.episode_comments(2)::text !~* 'crossfader|day_one|early_listener|fan_favorite|thread_starter|connected',
  'comment responses never name a hidden badge that nobody here has earned');
reset role;

-- ---------------- notice, exports and deletion ----------------
select is((select badges_notice_pending from public.member_settings where user_id = :'new_id'), false, 'new accounts get no "badges are now shown" notice');
insert into public.member_settings (user_id, badges_notice_pending) values (:'b_id', true) on conflict (user_id) do update set badges_notice_pending = true;
set local role authenticated;
select pg_temp.as_user(:'b_id');
select is((public.my_badges() ->> 'badges_notice')::boolean, true, 'an existing account sees the one-time notice');
select lives_ok('select public.dismiss_badges_notice()', 'and can dismiss it');
select is((public.my_badges() ->> 'badges_notice')::boolean, false, 'it stays dismissed');
select ok(jsonb_array_length(public.export_my_data() -> 'badges') >= 5, 'Download my data includes earned badges');
select ok(public.export_my_data() ? 'milestones' and public.export_my_data() ? 'display_settings' and public.export_my_data() ? 'listening_activity',
  'and milestones, the badge switch and listening activity');
select pg_temp.as_user(:'owner_id');
select ok(public.admin_export_everything() ? 'earned_badges' and public.admin_export_everything() ? 'completionist_events', 'Export everything includes badges');
select ok(public.admin_export_everything()::text !~* 'grobble', 'and never the moderation lists');
select pg_temp.as_user(:'b_id');
select lives_ok('select public.delete_my_account()', 'B deletes their account');
reset role;
select is((select count(*)::int from private.earned_badges where user_id = :'b_id'), 0, 'their badges go with the account');
select is((select count(*)::int from private.listening_devices where user_id = :'b_id'), 0, 'and their device identifiers');
select is((select count(*)::int from public.member_settings where user_id = :'b_id'), 0, 'and their settings');

select * from finish();
rollback;
