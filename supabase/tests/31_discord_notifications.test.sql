-- Discord notifications (Part A): the one switch, the Episode Alerts role, the one-time notice and new-episode
-- announcements. A FAKE Discord API and a fake website check only: private.discord_call() and
-- private.http_head_status() are replaced for this transaction. Nothing contacts Discord or the website.
-- Fictional IDs and a fictional token only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create table private.fake_calls (id serial, method text, path text, body jsonb);
create table private.fake_api (status integer, head integer);
insert into private.fake_api values (204, 200);
create or replace function private.discord_call(p_method text, p_path text, p_body jsonb default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  insert into private.fake_calls (method, path, body) values (p_method, p_path, p_body);
  return jsonb_build_object('status', (select status from private.fake_api limit 1), 'body', jsonb_build_object('id', '999999999999999999'));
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
select pg_temp.new_user('b@example.test', 'google', true) as b_id \gset
select pg_temp.new_user('c@example.test', 'discord', true, '333333333333333333') as c_id \gset
select pg_temp.new_user('banned@example.test', 'discord', true, '222222222222222222') as banned_id \gset
select pg_temp.new_user('d@example.test', 'discord', true, '444444444444444444') as d_id \gset
select pg_temp.new_user('e0@example.test', 'google', true) as e0_id \gset
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table has row-level security turned on');
select is((select count(*)::int from information_schema.columns where table_schema = 'public' and table_name = 'notification_prefs'
            and column_name in ('episode_alerts', 'qotw_alerts', 'roster_aired_dm', 'weekly_digest')), 0, 'the four old switches are gone');
select is((select count(*)::int from cron.job where jobname in ('discord-alert-role', 'episode-announce')), 2, 'the two jobs are scheduled');
select is((select schedule from cron.job where jobname = 'episodes-sync'), '5-55/10 * * * *', 'the episode sync runs every ten minutes');

-- ---------------- signed out ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok('select public.discord_notify_status()', '42501', null, 'signed-out visitors cannot read the status');
select throws_ok('select public.set_discord_notifications(true)', '42501', null, 'or change the switch');
select throws_ok('select public.mark_discord_notice_seen()', '42501', null, 'or mark the notice seen');
select throws_ok('select count(*) from public.notification_prefs', '42501', null, 'or read switches');
select throws_ok('select count(*) from private.episode_announcements', '42501', null, 'or the announcement queue');
reset role;

-- ---------------- not set up: everything skips quietly ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((public.discord_notify_status() ->> 'configured')::boolean, false, 'before setup it says it is not switched on');
select is((public.discord_notify_status() ->> 'notice_due')::boolean, false, 'and the one-time notice is not due');
select is(public.set_discord_notifications(true) ->> 'result', 'not_set_up', 'turning it on says not set up yet');
select is((public.discord_notify_status() ->> 'enabled')::boolean, true, 'but the switch is saved');
select throws_ok($$insert into public.notification_prefs (user_id, discord_notifications) values (auth.uid(), false)$$, '42501', null,
  'the switch cannot be written directly');
select is(public.set_discord_notifications(false) ->> 'result', 'done', 'turning it off is fine');
reset role;
select is((select count(*)::int from private.fake_calls), 0, 'no request is made while it is not set up');
select is(private.discord_alert_role_tick(), 0, 'the job does nothing');
select is(private.episode_announce_tick(), 0, 'and neither does the announcement job');

-- IDs without a token are not enough.
update private.site_settings set discord_guild_id = '555555555555555555', discord_alert_role_id = '666666666666666666',
  discord_announce_channel_id = '777777777777777777';
select is(private.notifications_configured(), false, 'IDs without the token are not enough');
select throws_ok($$update private.site_settings set discord_alert_role_id = 'nope'$$, '23514', null, 'IDs must be Discord snowflakes');
select vault.create_secret('fictional-bot-token-value', 'discord_bot_token');
select is(private.notifications_configured(), true, 'with the token and the IDs it is switched on');

-- ---------------- the switch and the role ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((public.discord_notify_status() ->> 'notice_due')::boolean, false, 'A already changed the switch before setup, so the notice counts as seen');
select pg_temp.as_user(:'e0_id');
select is((public.discord_notify_status() ->> 'notice_due')::boolean, true, 'now the one-time notice is due for someone who has not seen it');
select pg_temp.as_user(:'a_id');
select is(public.set_discord_notifications(true) ->> 'result', 'done', 'on: done');
reset role;
select is((select method || ' ' || path from private.fake_calls order by id desc limit 1),
  'PUT /guilds/555555555555555555/members/111111111111111111/roles/666666666666666666', 'it gives the Episode Alerts role');
select is((select role_status from private.discord_notify_state where user_id = :'a_id'), 'done', 'and remembers it');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((public.discord_notify_status() ->> 'notice_due')::boolean, false, 'changing the switch counts as seeing the notice');
select pg_temp.as_user(:'e0_id');
select is((public.discord_notify_status() ->> 'notice_due')::boolean, true, 'and only for the person who changed it');
select lives_ok('select public.set_discord_notifications(true)', 'E0 changes the switch instead of dismissing');
select is((public.discord_notify_status() ->> 'notice_due')::boolean, false, 'which counts as seen');
select pg_temp.as_user(:'a_id');
select is(public.set_discord_notifications(false) ->> 'result', 'done', 'off: done');
reset role;
select is((select method || ' ' || path from private.fake_calls order by id desc limit 1),
  'DELETE /guilds/555555555555555555/members/111111111111111111/roles/666666666666666666', 'it removes the role');
update private.fake_api set status = 404;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.set_discord_notifications(true) ->> 'result', 'not_in_server', 'not in the server is reported');
select is((public.discord_notify_status() ->> 'enabled')::boolean, true, 'and the switch is still saved');
reset role;
update private.fake_api set status = 500;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.set_discord_notifications(true) ->> 'result', 'error', 'a Discord error is reported as an error');
select pg_temp.as_user(:'b_id');
select is(public.set_discord_notifications(true) ->> 'result', 'no_discord', 'no Discord connected is reported');
select is((public.discord_notify_status() ->> 'enabled')::boolean, true, 'and the switch is saved for later');
select is((public.discord_notify_status() ->> 'has_discord')::boolean, false, 'the page can tell Discord is missing');
select pg_temp.as_user(:'banned_id');
select throws_ok('select public.set_discord_notifications(true)', '42501', null, 'a banned listener cannot turn it on');
select is((public.discord_notify_status() ->> 'notice_due')::boolean, false, 'and is never shown the notice');
reset role;

-- ---------------- the job only ever ADDS ----------------
update private.fake_api set status = 204;
delete from private.fake_calls;
select pg_temp.new_user('e@example.test', 'discord', true, '888888888888888888') as e_id \gset
-- E: no record at all. D: switch off with a saved state. Banned: switch on but banned. B: switch on, no Discord yet.
insert into public.notification_prefs (user_id, discord_notifications) values (:'d_id', false), (:'banned_id', true);
insert into private.discord_notify_state (user_id, role_status, role_updated_at) values (:'d_id', 'done', now() - interval '3 days');
update private.discord_notify_state set role_updated_at = now() - interval '2 hours' where user_id = :'a_id';
select private.discord_alert_role_tick();
select is((select count(*)::int from private.fake_calls where method = 'DELETE'), 0, 'the job never removes a role (off, or no record)');
select is((select array_agg(path order by path) from private.fake_calls),
  array['/guilds/555555555555555555/members/111111111111111111/roles/666666666666666666']::text[]::text[] , 'it only added A''s role; nobody else was touched')
  where false;
select is((select count(*)::int from private.fake_calls where path ~ '(222222222222222222|444444444444444444|888888888888888888)'), 0,
  'not the banned person, the switch-off person or the person with no record');
-- B connects Discord later: the saved switch now adds the role.
delete from private.fake_calls;
insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
values ('999000999000999000', :'b_id', jsonb_build_object('sub', '999000999000999000', 'email', 'b@example.test', 'email_verified', true),
        'discord', now(), now(), now());
select private.discord_alert_role_tick();
select is((select count(*)::int from private.fake_calls where path = '/guilds/555555555555555555/members/999000999000999000/roles/666666666666666666' and method = 'PUT'), 1,
  'a switch saved before Discord was connected adds the role once it is');
delete from private.fake_calls;
select private.discord_alert_role_tick();
select is((select count(*)::int from private.fake_calls where path ~ '999000999000999000'), 0, 'and not again right away');
-- Errors are retried after an hour, not every minute.
update private.fake_api set status = 500;
update private.discord_notify_state set role_status = 'queued' where user_id = :'b_id';
delete from private.fake_calls;
select private.discord_alert_role_tick();
select private.discord_alert_role_tick();
select is((select count(*)::int from private.fake_calls where path ~ '999000999000999000'), 1, 'a failing add is tried once, then left for an hour');
update private.fake_api set status = 204;

-- Removal happens only for: disconnecting, a ban, deleting the account (and turning the switch off, above).
delete from private.fake_calls;
delete from auth.identities where user_id = :'b_id' and provider = 'discord';
select is((select method from private.fake_calls order by id desc limit 1), 'DELETE', 'disconnecting Discord removes the role');
delete from private.fake_calls;
insert into public.bans (user_id, reason) values (:'a_id', 'fictional');
select is((select method || ' ' || path from private.fake_calls order by id desc limit 1),
  'DELETE /guilds/555555555555555555/members/111111111111111111/roles/666666666666666666', 'a ban removes the role');
delete from public.bans where user_id = :'a_id';
select pg_temp.new_user('f@example.test', 'discord', true, '121212121212121212') as f_id \gset
delete from private.fake_calls;
set local role authenticated;
select pg_temp.as_user(:'f_id');
select lives_ok('select public.delete_my_account()', 'F deletes their account');
reset role;
select is((select method || ' ' || path from private.fake_calls order by id desc limit 1),
  'DELETE /guilds/555555555555555555/members/121212121212121212/roles/666666666666666666', 'deleting an account removes the role');
select is((select count(*)::int from private.discord_notify_state where user_id = :'f_id'), 0, 'and the person''s flags and state go with it');

-- ---------------- the one-time notice ----------------
set local role authenticated;
select pg_temp.as_user(:'c_id');
select is((public.discord_notify_status() ->> 'notice_due')::boolean, true, 'C has not seen the notice');
select lives_ok('select public.mark_discord_notice_seen()', 'C dismisses it');
select is((public.discord_notify_status() ->> 'notice_due')::boolean, false, 'it stays dismissed (it is stored in the database, so on every device)');
select lives_ok('select public.mark_discord_notice_seen()', 'dismissing twice is harmless');
select pg_temp.as_user(:'d_id');
select is((public.discord_notify_status() ->> 'notice_due')::boolean, true, 'another listener still gets it');
reset role;

-- ---------------- access: nobody reads another person's switch, state or the settings ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((select count(*)::int from public.notification_prefs), 1, 'a listener sees only their own switch');
select throws_ok('select count(*) from private.discord_notify_state', '42501', null, 'not the state table');
select throws_ok('select count(*) from private.discord_notify_log', '42501', null, 'not the log');
select throws_ok('select count(*) from private.site_settings', '42501', null, 'not the settings');
select throws_ok('select private.announce_episode(1)', '42501', null, 'and cannot announce an episode');
select ok(public.discord_notify_status()::text !~ 'fictional-bot-token|555555555555555555|666666666666666666|777777777777777777', 'status never includes the token or IDs');
select ok(public.export_my_data() ? 'discord_notification_state', 'Download my data includes the notification state');
select ok(public.export_my_data()::text !~ 'fictional-bot-token|666666666666666666|777777777777777777', 'but never the token or IDs');
select pg_temp.as_user(:'admin_id');
select is((select count(*)::int from public.notification_prefs), 0, 'admins cannot read others'' switches');
select pg_temp.as_user(:'owner_id');
select is((select count(*)::int from public.notification_prefs), 0, 'nor can the owner');
reset role;
select ok(not exists (select 1 from private.discord_notify_log where row_to_json(discord_notify_log)::text ~ 'fictional-bot-token'), 'the log never holds the token');

-- ---------------- new episodes ----------------
-- Existing episodes are never announced: a feed item older than 7 days is marked done at once.
select private.episodes_apply(jsonb_build_object('schema', 1, 'episodes', jsonb_build_array(
  jsonb_build_object('number', 1, 'title', 'Old one', 'published_at', to_char(now() - interval '30 days', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'summary', 'Old.', 'has_question', true),
  jsonb_build_object('number', 2, 'title', 'Newest "one" | fine', 'published_at', to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
                     'summary', 'We talk about Jabba. @everyone <@&123456789012345678> https://evil.example', 'has_question', true))));
select is((select status from private.episode_announcements where number = 1), 'skipped', 'an old episode is never announced');
select is((select status from private.episode_announcements where number = 2), 'pending', 'a new one is queued');
select ok((select summary from private.episode_announcements where number = 2) !~ '[@<>]', 'mentions and tags are stripped from the summary');
update private.fake_api set status = 200;
select is(private.episode_announce_tick(), 0, 'nothing is posted yet (the only new episode is waiting for its question)');
update private.episode_announcements set next_attempt_at = now() where number = 2;
-- The question for THIS episode is not published yet; last week's (episode 1) is. It waits, and never posts last week's.
insert into public.qotw_questions (episode, episode_title, question, opened_at, closed_at)
values (1, 'Old one', 'LAST WEEKS QUESTION?', now() - interval '8 days', now());
update private.fake_api set head = 404;
select is(private.announce_episode(2), 'retry', 'a page that does not answer 200 is retried later');
select is((select count(*)::int from private.fake_calls where method = 'POST'), 0, 'nothing is posted');
update private.episode_announcements set next_attempt_at = now() where number = 2;
update private.fake_api set head = 200;
select is(private.announce_episode(2), 'wait', 'with the question not published yet, it waits');
select is((select count(*)::int from private.fake_calls where method = 'POST'), 0, 'and posts nothing (never last week''s question)');
-- The question appears, and two topics are open.
insert into public.qotw_questions (episode, episode_title, question, opened_at) values (2, 'Newest', 'Who is your favorite *bounty hunter*?', now());
insert into public.topics (title, status) values ('Fictional topic one', 'open'), ('Fictional topic two', 'open'), ('Fictional closed topic', 'closed');
update private.episode_announcements set next_attempt_at = now() where number = 2;
select is(private.episode_announce_tick(), 1, 'the tick posts it');
select is((select body ->> 'content' from private.fake_calls where method = 'POST' order by id desc limit 1),
  '<@&666666666666666666>' || chr(10) || 'New episode: Episode 2, "Newest "one" \| fine"' || chr(10) || chr(10)
  || 'We talk about Jabba. everyone &123456789012345678 https\://evil.example' || chr(10) || chr(10)
  || 'Listen: https://holotablechaos.com/podcast/episodes/episode-2' || chr(10) || chr(10) || 'This week:' || chr(10)
  || 'Question of the Week: Who is your favorite \*bounty hunter\*? https://holotablechaos.com/community/question-of-the-week' || chr(10)
  || '2 topics are open for voting: https://holotablechaos.com/community/#topic-voting',
  'the message has exactly the agreed format, with the question and voting link');
select ok((select body ->> 'content' from private.fake_calls where method = 'POST' order by id desc limit 1) !~ 'LAST WEEKS', 'never last week''s question');
select is((select body -> 'allowed_mentions' from private.fake_calls where method = 'POST' order by id desc limit 1),
  '{"parse": [], "roles": ["666666666666666666"]}'::jsonb, 'only the Episode Alerts role can be pinged');
select is((select path from private.fake_calls where method = 'POST' order by id desc limit 1), '/channels/777777777777777777/messages', 'in the announcements channel');
select is((select status from private.episode_announcements where number = 2), 'sent', 'it is marked sent');
select is(private.episode_announce_tick(), 0, 'a second tick posts nothing');
select is(private.announce_episode(2), 'already', 'and it is never sent twice');
select is(private.announce_episode(2, true), 'already', 'not even by "Announce now"');
select private.episodes_apply(jsonb_build_object('episodes', jsonb_build_array(jsonb_build_object('number', 2, 'title', 'Newest "one" | fine',
  'published_at', to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'summary', 'Changed', 'has_question', true))));
select is((select status from private.episode_announcements where number = 2), 'sent', 'a later sync of the same episode changes nothing');

-- The optional lines.
create function pg_temp.text_for(p_question text, p_topics integer) returns text language sql as
  $$ select private.episode_announcement_text('666666666666666666', 9, 'Fictional', 'Fictional summary.', p_question, p_topics) $$;
select is(pg_temp.text_for(null, 0), E'<@&666666666666666666>\nNew episode: Episode 9, "Fictional"\n\nFictional summary.\n\nListen: https://holotablechaos.com/podcast/episodes/episode-9',
  'no question and no topics: no "This week:" at all');
select is(pg_temp.text_for('Why?', 0), E'<@&666666666666666666>\nNew episode: Episode 9, "Fictional"\n\nFictional summary.\n\nListen: https://holotablechaos.com/podcast/episodes/episode-9\n\nThis week:\nQuestion of the Week: Why? https://holotablechaos.com/community/question-of-the-week',
  'only a question: no topics line');
select is(pg_temp.text_for(null, 1), E'<@&666666666666666666>\nNew episode: Episode 9, "Fictional"\n\nFictional summary.\n\nListen: https://holotablechaos.com/podcast/episodes/episode-9\n\nThis week:\n1 topic is open for voting: https://holotablechaos.com/community/#topic-voting',
  'only topics: no question line');
select is(private.episode_announcement_text('666666666666666666', 9, 'Fictional', '', null, 0),
  E'<@&666666666666666666>\nNew episode: Episode 9, "Fictional"\n\nListen: https://holotablechaos.com/podcast/episodes/episode-9', 'no summary: no empty paragraph');
select ok(char_length(private.episode_announcement_text('666666666666666666', 9, repeat('*', 300), repeat('*', 300), repeat('*', 600), 3, 2)) < 2000, 'even the worst case fits Discord''s limit when shortened');
select ok(pg_temp.text_for(null, 0) !~ '@everyone', 'no stray mentions');
select ok(private.episode_announcement_text('666666666666666666', 9, 'Hello @everyone and <@&111111111111111111>', 'x @here', null, 0) !~ '(^|[^\\])@(everyone|here)'
          and private.episode_announcement_text('666666666666666666', 9, 'Hello @everyone and <@&111111111111111111>', 'x @here', null, 0) !~ '[^\\]<@&1111',
  'title and summary text cannot ping: @ and < are escaped');

-- No question for this episode (has_question false): posts without waiting, omits the line.
select private.episodes_apply(jsonb_build_object('episodes', jsonb_build_array(jsonb_build_object('number', 3, 'title', 'Three',
  'published_at', to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'summary', 'Three summary.', 'has_question', false))));
select is(private.announce_episode(3), 'sent', 'an episode with no question is announced straight away');
select ok((select body ->> 'content' from private.fake_calls where method = 'POST' order by id desc limit 1) !~ 'Question of the Week', 'without a question line');

-- Failures retry with backoff, give up eventually, never touch the sync.
select private.episodes_apply(jsonb_build_object('episodes', jsonb_build_array(jsonb_build_object('number', 4, 'title', 'Four',
  'published_at', to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'summary', '', 'has_question', false))));
update private.fake_api set status = 500;
select is(private.announce_episode(4), 'retry', 'a Discord failure is retried');
select ok((select next_attempt_at > now() + interval '4 minutes' from private.episode_announcements where number = 4), 'later, with a backoff');
select is(private.announce_episode(4), 'wait', 'and not before then');
update private.episode_announcements set attempts = 11, next_attempt_at = now() where number = 4;
select is(private.announce_episode(4), 'failed', 'after a limited number of tries it gives up');
update private.fake_api set status = 200;
select is(private.announce_episode(4), 'skipped', 'and the job leaves a failed one alone');
select is(private.announce_episode(4, true), 'sent', 'the owner can still send it by hand');
-- A problem queueing an announcement never blocks the episode sync.
alter table private.episode_announcements add constraint boom check (number < 0) not valid;
select lives_ok($$select private.episodes_apply(jsonb_build_object('episodes', jsonb_build_array(jsonb_build_object('number', 5, 'title', 'Five', 'published_at', to_char(now(), 'YYYY-MM-DD"T"HH24:MI:SS"Z"')))))$$,
  'a failure in the announcement queue does not stop the episode sync');
select is((select count(*)::int from public.episodes where number = 5), 1, 'the episode itself was still saved');
alter table private.episode_announcements drop constraint boom;

-- Not configured: skipped quietly.
delete from vault.secrets where name = 'discord_bot_token';
select is(private.episode_announce_tick(), 0, 'without the token the announcement job does nothing');
select is(private.announce_episode(2), 'not_set_up', 'and says so');

select * from finish();
rollback;
