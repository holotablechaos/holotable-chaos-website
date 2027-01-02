-- Discord notifications, Part B: roster review "aired" notices (DM + banner), the Completionist announcement,
-- the owner's Alerts tools, and the removal of milestones. A FAKE Discord API only: private.discord_call() and
-- private.http_head_status() are replaced for this transaction. Fictional IDs, token and people only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create table private.fake_calls (id serial, method text, path text, body jsonb);
-- One status per kind of call, so each case can be tested: default (most posts), dm_channel (open a DM), dm_message, member (GET).
create table private.fake_api (status integer, head integer, dm_channel integer, dm_message integer, member integer);
insert into private.fake_api values (200, 200, 200, 200, 200);
create or replace function private.discord_call(p_method text, p_path text, p_body jsonb default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_s integer; f private.fake_api%rowtype;
begin
  insert into private.fake_calls (method, path, body) values (p_method, p_path, p_body);
  select * into f from private.fake_api limit 1;
  v_s := case when p_path = '/users/@me/channels' then f.dm_channel
              when p_path like '/channels/999999999999999999/messages' then f.dm_message
              when p_method = 'GET' and p_path like '/guilds/%/members/%' then f.member
              else f.status end;
  return jsonb_build_object('status', v_s, 'body', jsonb_build_object('id', '999999999999999999'));
end;
$$;
create or replace function private.http_head_status(p_url text) returns integer
language sql security definer set search_path = '' as $$ select head from private.fake_api limit 1; $$;
alter table private.fake_calls enable row level security;
alter table private.fake_api enable row level security;

insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
select pg_temp.new_user('a@example.test', 'discord', true, '111111111111111111') as a_id \gset
select pg_temp.new_user('b@example.test', 'discord', true, '222222222222222222') as b_id \gset
select pg_temp.new_user('c@example.test', 'google', true) as c_id \gset
select pg_temp.new_user('banned@example.test', 'discord', true, '333333333333333333') as banned_id \gset
select pg_temp.new_user('d@example.test', 'discord', true, '444444444444444444') as d_id \gset
select pg_temp.new_user('e@example.test', 'discord', true, '555555555555555551') as e_id \gset

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table has row-level security turned on');
select is((select count(*)::int from cron.job where jobname in ('roster-dm', 'completionist-announce')), 2, 'the two new jobs are scheduled');

-- ---------------- milestones are gone ----------------
select is((select count(*)::int from private.badge_catalog where kind = 'milestone'), 0, 'no milestone rows in the catalog');
select is((select count(*)::int from private.earned_badges where badge_key like 'm\_%'), 0, 'and none earned');
select ok(pg_get_functiondef('private.evaluate_badges(uuid)'::regprocedure) !~* 'milestone|''m_', 'the evaluator no longer mentions them');
select ok(pg_get_functiondef('public.my_badges()'::regprocedure) !~* 'milestone', 'nor does my_badges');
select ok(pg_get_functiondef('public.export_my_data()'::regprocedure) !~* 'milestone', 'nor Download my data');
select ok(pg_get_functiondef('public.admin_export_everything()'::regprocedure) !~* 'milestone', 'nor Export everything');
select is((select count(*)::int from private.badge_catalog where kind = 'badge'), 29, 'all 29 real badges are still in the catalog');

-- Archive and Completionist still evaluate, with no milestone key involved.
update private.site_settings set founding_member_cutoff = '2001-01-01T05:00:00Z';
select private.episodes_apply(jsonb_build_object('schema', 1, 'episodes', jsonb_build_array(
  jsonb_build_object('number', 5, 'title', 'The "Big" *Review*', 'published_at', to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'summary', 'Fictional.', 'has_question', false))));
insert into private.listening_episodes (user_id, episode, completions) select :'e_id', number, 2 from public.episodes;
select private.evaluate_badges(:'e_id');
select ok(exists (select 1 from private.earned_badges where user_id = :'e_id' and badge_key = 'archive'), 'listening to every episode still earns Archive');
select ok(exists (select 1 from private.earned_badges where user_id = :'e_id' and badge_key = 'completionist'), 'and twice still earns Completionist');
select ok(exists (select 1 from private.completionist_events where user_id = :'e_id' and announce_status = 'pending'), 'which queues the announcement');
select is((select count(*)::int from private.earned_badges where user_id = :'e_id' and badge_key like 'm\_%'), 0, 'with no milestone recorded');

-- ---------------- not set up: everything skips quietly ----------------
select is(private.roster_dm_tick(), 0, 'the roster job does nothing with nothing to send');
select is(private.completionist_tick(), 0, 'the Completionist job waits quietly until a channel exists');
select is((select announce_status from private.completionist_events where user_id = :'e_id'), 'pending', 'and the record stays pending');
select is((select count(*)::int from private.fake_calls), 0, 'no request is made');

update private.site_settings set discord_guild_id = '888888888888888888', discord_alert_role_id = '666666666666666666',
  discord_announce_channel_id = '777777777777777777';
select vault.create_secret('fictional-bot-token-value', 'discord_bot_token');

-- ---------------- roster review notices ----------------
insert into public.notification_prefs (user_id, discord_notifications) values (:'a_id', true), (:'b_id', false), (:'banned_id', true), (:'d_id', true), (:'c_id', true);
insert into public.roster_requests (user_id, ally_code, goals) values
  (:'a_id', '111222333', 'Fictional goals A'), (:'b_id', '111222334', 'Fictional goals B'), (:'c_id', '111222335', 'Fictional goals C'),
  (:'d_id', '111222336', 'Fictional goals D'), (:'banned_id', '111222337', 'Fictional goals X');
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');
delete from private.fake_calls;   -- the ban removes the role, which is a call of its own

select is((select count(*)::int from private.roster_aired_notices), 0, 'nothing is recorded before a review airs');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok($$select public.admin_set_roster_status((select id from public.roster_requests limit 1), 'aired', 5)$$, '42501', null, 'a listener cannot mark a request as aired');
select pg_temp.as_user(:'admin_id');
select lives_ok(format($$select public.admin_set_roster_status(%L, 'queued')$$, (select id from public.roster_requests where user_id = :'a_id')), 'queued is fine');
reset role;
select is((select count(*)::int from private.roster_aired_notices), 0, 'and records nothing');

set local role authenticated;
select pg_temp.as_user(:'admin_id');
select public.admin_set_roster_status(id, 'aired', 5) from public.roster_requests where user_id in (:'a_id', :'b_id', :'c_id', :'d_id', :'banned_id');
reset role;
select is((select count(*)::int from private.roster_aired_notices where dm_status = 'pending'), 5, 'each aired request gets one notice');
-- Nothing is sent inside the admin's change; the job does it.
select is((select count(*)::int from private.fake_calls), 0, 'the admin change itself contacts nobody');

-- the job
select is(private.roster_dm_tick(), 2, 'the job sends two messages (A and D are eligible)');
select is((select dm_status from private.roster_aired_notices where user_id = :'a_id'), 'sent', 'A: sent');
select is((select dm_status from private.roster_aired_notices where user_id = :'b_id'), 'off', 'B (switch off): skipped');
select is((select dm_status from private.roster_aired_notices where user_id = :'c_id'), 'no_discord', 'C (no Discord linked): skipped');
select is((select dm_status from private.roster_aired_notices where user_id = :'banned_id'), 'banned', 'a banned account is skipped');
select is((select dm_status from private.roster_aired_notices where user_id = :'d_id'), 'sent', 'D: sent');
select is((select count(*)::int from private.fake_calls where path = '/users/@me/channels'), 2, 'two DM channels opened, for A and D only');
select is((select array_agg(body ->> 'recipient_id' order by body ->> 'recipient_id') from private.fake_calls where path = '/users/@me/channels'), array['111111111111111111', '444444444444444444'], 'the DMs go to A''s and D''s own Discord IDs');
select is((select count(*)::int from private.fake_calls where path = '/channels/999999999999999999/messages'), 2, 'and two messages posted');
select is((select body ->> 'content' from private.fake_calls where path = '/channels/999999999999999999/messages' order by id limit 1),
  E'Your roster review has aired. The Holotable Chaos crew covered your roster in Episode 5, "The "Big" \\*Review\\*".\n\nListen here: https://holotablechaos.com/podcast/episodes/episode-5\n\nYou''re getting this because you turned on Discord notifications. You can turn them off any time on the Alerts tab of your account: <https://holotablechaos.com/account/#alerts>',
  'the message text is exact (the title is escaped)');
select is((select body -> 'allowed_mentions' from private.fake_calls where path = '/channels/999999999999999999/messages' order by id limit 1), '{"parse": []}'::jsonb, 'and it pings no one');
select ok((select string_agg(body::text, ' ') from private.fake_calls) !~ 'Fictional goals|111222333|fictional-bot-token', 'no request text, ally code or token is in any call');
select is((select count(*)::int from private.discord_notify_log where kind = 'roster_dm' and outcome = 'done'), 2, 'the outcomes are logged');

-- idempotent: marking it aired again never sends again
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select public.admin_set_roster_status(id, 'aired', 5) from public.roster_requests where user_id = :'a_id';
select public.admin_set_roster_status(id, 'reviewed') from public.roster_requests where user_id = :'a_id';
select public.admin_set_roster_status(id, 'aired', 5) from public.roster_requests where user_id = :'a_id';
reset role;
update private.roster_aired_notices set dm_next_at = now();
select is(private.roster_dm_tick(), 0, 're-marking as aired sends nothing more');
select is((select count(*)::int from private.roster_aired_notices where user_id = :'a_id'), 1, 'and keeps one notice');

-- DMs closed, not in the server, Discord down
select pg_temp.new_user('f@example.test', 'discord', true, '666666666666666661') as f_id \gset
select pg_temp.new_user('g@example.test', 'discord', true, '666666666666666662') as g_id \gset
select pg_temp.new_user('h@example.test', 'discord', true, '666666666666666663') as h_id \gset
select set_config('request.jwt.claims', '', true);
insert into public.notification_prefs (user_id, discord_notifications) values (:'f_id', true), (:'g_id', true), (:'h_id', true);
insert into public.roster_requests (user_id, ally_code, goals, status, aired_episode) values
  (:'f_id', '111222340', 'Fictional F', 'received', null), (:'g_id', '111222341', 'Fictional G', 'received', null), (:'h_id', '111222342', 'Fictional H', 'received', null);
select private.roster_aired_record(id, user_id) from public.roster_requests where user_id in (:'f_id', :'g_id', :'h_id');
update public.roster_requests set status = 'aired', aired_episode = 5 where user_id in (:'f_id', :'g_id', :'h_id');
update private.fake_api set dm_message = 403, member = 200;
select is(private.roster_dm_send((select id from public.roster_requests where user_id = :'f_id')), 'dms_closed', 'closed DMs are skipped and recorded');
update private.fake_api set dm_channel = 403, member = 404;
select is(private.roster_dm_send((select id from public.roster_requests where user_id = :'g_id')), 'not_in_server', 'not in the server is skipped and recorded');
update private.fake_api set dm_channel = 500, member = 200;
select is(private.roster_dm_send((select id from public.roster_requests where user_id = :'h_id')), 'retry', 'Discord being down retries later');
select is((select dm_status from private.roster_aired_notices where user_id = :'h_id'), 'pending', 'and stays pending');
update private.roster_aired_notices set dm_attempts = 5 where user_id = :'h_id';
select is(private.roster_dm_send((select id from public.roster_requests where user_id = :'h_id')), 'error', 'after six tries it gives up and records the error');
update private.fake_api set dm_channel = 200, dm_message = 200, member = 200;

-- the banner: shown whatever the switch says
set local role authenticated;
select pg_temp.as_user(:'b_id');
select is((public.my_roster_notice() ->> 'number')::int, 5, 'B (switch off) still gets the banner');
select is(public.my_roster_notice() ->> 'title', 'The "Big" *Review*', 'with the episode title');
select ok(public.my_roster_notice()::text !~ 'Fictional goals|111222334|ally', 'and no request text');
select pg_temp.as_user(:'c_id');
select is((public.my_roster_notice() ->> 'number')::int, 5, 'C (no Discord) gets it too');
select pg_temp.as_user(:'banned_id');
select is(public.my_roster_notice(), null, 'a banned account gets no banner');
select throws_ok(format($$select public.dismiss_roster_notice(%L)$$, (select id from public.roster_requests where user_id = :'banned_id')), '42501', null, 'and cannot dismiss');
select pg_temp.as_user(:'b_id');
select throws_ok('select count(*) from private.roster_aired_notices', '42501', null, 'nobody reads the notice table directly');
select pg_temp.as_user(:'d_id');
select lives_ok(format($$select public.dismiss_roster_notice(%L)$$, (select id from public.roster_requests where user_id = :'b_id')), 'dismissing someone else''s does nothing');
select is((select count(*)::int from (select public.my_roster_notice() as n) x where n is not null), 1, 'D still has theirs');
select public.dismiss_roster_notice((select id from public.roster_requests where user_id = :'d_id'));
select is(public.my_roster_notice(), null, 'after dismissing, it is gone');
select public.dismiss_roster_notice((select id from public.roster_requests where user_id = :'d_id'));
select is(public.my_roster_notice(), null, 'and dismissing twice is harmless');
select pg_temp.as_user(:'b_id');
select is((public.my_roster_notice() ->> 'number')::int, 5, 'B''s banner is unaffected by D dismissing');
reset role;
-- a request that aired earlier (before this existed) never shows
select is((select count(*)::int from private.roster_aired_notices where dm_status = 'earlier'), 0, 'no "earlier" rows in a fresh database');

-- signed out
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok('select public.my_roster_notice()', '42501', null, 'signed-out visitors cannot read a banner');
select throws_ok('select public.dismiss_roster_notice(gen_random_uuid())', '42501', null, 'or dismiss one');
select throws_ok('select public.owner_alerts_overview()', '42501', null, 'or see the owner overview');
select throws_ok('select public.owner_send_test_message()', '42501', null, 'or send a test message');
select throws_ok('select public.owner_announce_now(5)', '42501', null, 'or announce');
select throws_ok('select count(*) from private.completionist_events', '42501', null, 'or read Completionist records');
reset role;

-- ---------------- Completionist ----------------
select pg_temp.new_user('i@example.test', 'discord', true, '777777777777777771') as i_id \gset
select pg_temp.new_user('j@example.test', 'discord', true, '777777777777777772') as j_id \gset
select pg_temp.new_user('k@example.test', 'discord', true, '777777777777777773') as k_id \gset
select pg_temp.new_user('l@example.test', 'discord', true, '777777777777777774') as l_id \gset
insert into public.profiles (id, display_name, display_name_key) values (:'i_id', 'Fictional *Star* <@&1>', 'fictional star 1') on conflict (id) do update set display_name = excluded.display_name;
insert into private.completionist_events (user_id) values (:'i_id'), (:'j_id'), (:'k_id'), (:'l_id');
insert into public.bans (user_id, reason) values (:'j_id', 'fictional ban');
insert into public.member_settings (user_id, show_badges) values (:'k_id', false) on conflict (user_id) do update set show_badges = false;
delete from private.fake_calls;
select is(private.completionist_tick() + private.completionist_tick(), 3, 'three are sent over two rounds (E, I and L), the other two are skipped');
select is((select announce_status from private.completionist_events where user_id = :'j_id'), 'skipped', 'a banned account is skipped');
select is((select announce_status from private.completionist_events where user_id = :'k_id'), 'skipped', 'and so is someone who hid their badges');
select is((select count(*)::int from private.completionist_events where announce_status = 'sent' and announced), 3, 'the others are marked sent and announced');
select is((select count(*)::int from private.fake_calls where path = '/channels/777777777777777777/messages'), 3, 'one post each, in the announcements channel by default');
select is((select body -> 'embeds' -> 0 ->> 'description' from private.fake_calls where path = '/channels/777777777777777777/messages' and body::text like '%Star%' limit 1),
  'A listener just earned a very rare achievement. Congratulations, Fictional \*Star\* \<\@&1\>!', 'the message is exact, with the name escaped');
select is((select body -> 'allowed_mentions' from private.fake_calls where path = '/channels/777777777777777777/messages' limit 1), '{"parse": []}'::jsonb, 'and it pings no one');
select ok((select string_agg(body::text, ' ') from private.fake_calls where path like '/channels/%') !~* 'archive|twice|listen to every|completionist|earned by', 'it never says how it is earned');
select is(private.completionist_tick(), 0, 'running again posts nothing (never twice)');
-- its own channel, retry and backoff
update private.site_settings set discord_completionist_channel_id = '999000999000999000';
insert into private.completionist_events (user_id) select :'d_id';
update private.fake_api set status = 500;
select is(private.announce_completionist(:'d_id'), 'retry', 'when Discord fails it retries later');
select is(private.announce_completionist(:'d_id'), 'skipped', 'and waits for the backoff');
update private.completionist_events set announce_next_at = now(), announce_attempts = 11 where user_id = :'d_id';
select is(private.announce_completionist(:'d_id'), 'failed', 'after twelve tries it stops');
update private.fake_api set status = 200;
insert into private.completionist_events (user_id) select :'f_id';
select is(private.announce_completionist(:'f_id'), 'sent', 'a configured Completionist channel is used');
select is((select count(*)::int from private.fake_calls where path = '/channels/999000999000999000/messages'), 3, 'the two failed tries and the good one went to it');
-- deleting the account removes the record
delete from auth.users where id = :'f_id';
select is((select count(*)::int from private.completionist_events where user_id = :'f_id'), 0, 'deleting an account removes its record');

-- ---------------- owner tools ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok('select public.owner_alerts_overview()', '42501', null, 'a listener cannot see the owner overview');
select throws_ok('select public.owner_send_test_message()', '42501', null, 'or send a test message');
select throws_ok('select public.owner_announce_now(5)', '42501', null, 'or announce');
select pg_temp.as_user(:'b_id');
select throws_ok('select public.owner_alerts_overview()', '42501', null, 'another listener cannot either');
select pg_temp.as_user(:'banned_id');
select throws_ok('select public.owner_send_test_message()', '42501', null, 'a banned account cannot');
select pg_temp.as_user(:'admin_id');
select throws_ok('select public.owner_alerts_overview()', '42501', null, 'an admin cannot see it');
select throws_ok('select public.owner_send_test_message()', '42501', null, 'or send a test message');
select throws_ok('select public.owner_announce_now(5)', '42501', null, 'or announce');
select pg_temp.as_user(:'owner_id');
select is((public.owner_alerts_overview() -> 'configured' ->> 'episode_alerts')::boolean, true, 'the owner sees it is configured');
select is((public.owner_alerts_overview() -> 'configured' ->> 'completionist_channel')::boolean, true, 'including the Completionist channel');
select ok(public.owner_alerts_overview()::text !~ 'fictional-bot-token|666666666666666666|777777777777777777|888888888888888888|999000999000999000', 'and never the token or any ID');
select ok((public.owner_alerts_overview() -> 'counts' -> 'roster_dm' ->> 'sent')::int = 2, 'counts show the messages sent');
select ok((public.owner_alerts_overview() -> 'counts' -> 'completionist' ->> 'sent')::int >= 4, 'and the Completionist posts');
select ok((public.owner_alerts_overview() -> 'counts' -> 'roster_dm' ->> 'failed')::int >= 1, 'and the failures');
select ok(public.owner_alerts_overview()::text !~ 'Congratulations|Fictional|roster review has aired', 'no message text in the overview');
select is((public.owner_alerts_overview() -> 'newest_episode' ->> 'number')::int, 5, 'it names the newest episode');
reset role;

-- the test message
delete from private.fake_calls;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_send_test_message() ->> 'result', 'sent', 'the test message is sent');
reset role;
select is((select count(*)::int from private.fake_calls), 1, 'with one call');
select is((select body -> 'allowed_mentions' from private.fake_calls limit 1), '{"parse": []}'::jsonb, 'that pings no one');
select ok((select body ->> 'content' from private.fake_calls limit 1) ~ '^Test message', 'and is clearly labelled');
select is((select count(*)::int from public.audit_log where action = 'discord_test_sent'), 1, 'it is audited');
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select public.owner_send_test_message() from generate_series(1, 4);
select throws_ok('select public.owner_send_test_message()', 'P0001', null, 'and rate limited to five an hour');
reset role;

-- announce now
update private.episode_announcements set status = 'skipped' where number = 5;
delete from private.fake_calls;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_announce_now(4) ->> 'result', 'changed', 'announcing an episode that is not the newest is refused');
select is(public.owner_announce_now(5) ->> 'result', 'sent', 'announce now posts the newest episode');
select is(public.owner_announce_now(5) ->> 'result', 'already', 'once only');
reset role;
select is((select count(*)::int from private.fake_calls where path = '/channels/777777777777777777/messages'), 1, 'one post in total');
select is((select body -> 'allowed_mentions' -> 'roles' ->> 0 from private.fake_calls where path = '/channels/777777777777777777/messages'), '666666666666666666', 'pinging the Episode Alerts role only');
select is((select count(*)::int from public.audit_log where action = 'discord_announce_now'), 1, 'the announcement is audited (refusals post nothing)');

-- ---------------- exports and deletion ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select ok(public.export_my_data() ? 'roster_review_notices', 'Download my data includes the roster notices');
select is(public.export_my_data() -> 'roster_review_notices' -> 0 ->> 'direct_message', 'sent', 'with the message outcome');
select ok(public.export_my_data() -> 'roster_review_notices' -> 0 ? 'banner_dismissed', 'and whether the banner was dismissed');
select ok(public.export_my_data()::text !~ 'milestone', 'and no milestones');
select pg_temp.as_user(:'owner_id');
select ok(public.admin_export_everything() ? 'roster_aired_notices', 'Export everything includes them');
select ok(public.admin_export_everything()::text !~* 'milestone|fictional-bot-token', 'no milestones and no token');
reset role;
delete from auth.users where id = :'a_id';
select is((select count(*)::int from private.roster_aired_notices where user_id = :'a_id'), 0, 'deleting an account removes its notices');

select * from finish();
rollback;
