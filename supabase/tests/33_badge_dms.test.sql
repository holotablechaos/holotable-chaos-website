-- Discord notifications, item 13: a direct message when someone earns a new badge. A FAKE Discord API only:
-- private.discord_call() is replaced for this transaction. Fictional IDs, token and people only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create table private.fake_calls (id serial, method text, path text, body jsonb);
create table private.fake_api (dm_channel integer, dm_message integer, member integer, boom boolean);
insert into private.fake_api values (200, 200, 200, false);
create or replace function private.discord_call(p_method text, p_path text, p_body jsonb default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare f private.fake_api%rowtype;
begin
  select * into f from private.fake_api limit 1;
  if f.boom then raise exception 'fake Discord is down'; end if;
  insert into private.fake_calls (method, path, body) values (p_method, p_path, p_body);
  return jsonb_build_object('status', case when p_path = '/users/@me/channels' then f.dm_channel
                                           when p_path like '/channels/999999999999999999/messages' then f.dm_message
                                           when p_method = 'GET' then f.member else 200 end,
                            'body', jsonb_build_object('id', '999999999999999999'));
end;
$$;
alter table private.fake_calls enable row level security;
alter table private.fake_api enable row level security;

-- A badge the way the evaluator gives one (the marker), at a chosen time, so the order is known.
create function pg_temp.grant_badge(p_user uuid, p_key text, p_minutes integer default 0) returns void language plpgsql as $$
begin
  perform set_config('app.badge_evaluator', 'on', true);
  insert into private.earned_badges (user_id, badge_key, earned_at) values (p_user, p_key, now() - make_interval(mins => 100 - p_minutes));
  perform set_config('app.badge_evaluator', 'off', true);
end;
$$;
create function pg_temp.switch(p_user uuid, p_on boolean) returns void language plpgsql as $$
begin
  perform pg_temp.as_user(p_user);
  set local role authenticated;
  perform public.set_discord_notifications(p_on);
  reset role;
  perform set_config('request.jwt.claims', '', true);
end;
$$;

insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('a@example.test', 'discord', true, '111111111111111111') as a_id \gset
select pg_temp.new_user('b@example.test', 'discord', true, '222222222222222222') as b_id \gset
select pg_temp.new_user('c@example.test', 'google', true) as c_id \gset
select pg_temp.new_user('banned@example.test', 'discord', true, '333333333333333333') as banned_id \gset
select pg_temp.new_user('d@example.test', 'discord', true, '444444444444444444') as d_id \gset
select pg_temp.new_user('e@example.test', 'discord', true, '555555555555555551') as e_id \gset
select pg_temp.new_user('f@example.test', 'discord', true, '555555555555555552') as f_id \gset
select pg_temp.new_user('g@example.test', 'discord', true, '555555555555555553') as g_id \gset
select pg_temp.new_user('i@example.test', 'discord', true, '555555555555555554') as i_id \gset
update private.site_settings set founding_member_cutoff = '2001-01-01T05:00:00Z';

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table has row-level security turned on');
select is((select count(*)::int from private.badge_catalog where kind = 'milestone'), 0, 'no milestone rows exist');
select is((select count(*)::int from cron.job where jobname = 'badges-catch-up'), 1, 'the existing hourly badge job is the only schedule (no new one)');
select is((select count(*)::int from cron.job where command like '%badge_dm%'), 0, 'and nothing schedules the messages faster');

-- ---------------- not set up: nothing happens ----------------
select pg_temp.switch(:'a_id', true);
select pg_temp.grant_badge(:'a_id', 'first_listen');
select is(private.badge_dm_tick(), 0, 'not set up: nothing is sent');
select is((select count(*)::int from private.fake_calls), 0, 'and nothing is contacted');
update private.earned_badges set dm_notified_at = now();   -- what the migration does at launch
select pg_temp.switch(:'a_id', false);
select pg_temp.switch(:'a_id', true);
update private.site_settings set discord_guild_id = '888888888888888888', discord_alert_role_id = '666666666666666666',
  discord_announce_channel_id = '777777777777777777';
select vault.create_secret('fictional-bot-token-value', 'discord_bot_token');
delete from private.fake_calls;

-- ---------------- no backfill ----------------
select is(private.badge_dm_tick(), 0, 'after shipping, badges already earned send nothing');
select is((select count(*)::int from private.fake_calls), 0, 'and contact nobody');
select pg_temp.grant_badge(:'b_id', 'first_listen');          -- earned while b's switch is off
select pg_temp.switch(:'b_id', true);                          -- then b turns it on
select is(private.badge_dm_tick(), 0, 'turning the switch on sends nothing for what was earned before');
select is((select count(*)::int from private.earned_badges where user_id = :'b_id' and dm_notified_at is null), 0, 'it is all marked notified');
select pg_temp.switch(:'b_id', false);
select pg_temp.grant_badge(:'b_id', 'tuned_in');
select is((select dm_notified_at is not null from private.earned_badges where user_id = :'b_id' and badge_key = 'tuned_in'), true, 'a badge earned while the switch is off is marked at once');
insert into private.earned_badges (user_id, badge_key) values (:'a_id', 'rookie');   -- added by hand, not by the evaluator
select is((select dm_notified_at is not null from private.earned_badges where user_id = :'a_id' and badge_key = 'rookie'), true, 'and so is one granted by hand');
select is(private.badge_dm_tick(), 0, 'none of these send anything');
select pg_temp.switch(:'b_id', true);

-- ---------------- one new badge: one DM, exact format ----------------
select pg_temp.grant_badge(:'a_id', 'first_word');
select is(private.badge_dm_tick(), 1, 'a new badge sends one message');
select is((select body ->> 'content' from private.fake_calls where path = '/channels/999999999999999999/messages' order by id limit 1),
  E'You earned a new badge on Holotable Chaos:\nFirst Word: Post your first comment.\n\nSee all your badges: https://holotablechaos.com/account/#activity\n\nYou''re getting this because you turned on Discord notifications. You can turn them off any time on the Alerts tab of your account: <https://holotablechaos.com/account/#alerts>',
  'the text for one badge is exact');
select is((select body ->> 'recipient_id' from private.fake_calls where path = '/users/@me/channels' limit 1), '111111111111111111', 'it goes to their own Discord ID');
select is((select body -> 'allowed_mentions' from private.fake_calls where path like '/channels/%/messages' limit 1), '{"parse": []}'::jsonb, 'and pings no one');
select is((select body ->> 'content' from private.fake_calls where path like '/channels/%/messages' limit 1) ~ '[^\x00-\x7F]', false, 'no emoji or other non-plain characters');
select is((select count(*)::int from private.earned_badges where user_id = :'a_id' and dm_notified_at is null), 0, 'the badge is marked notified (never sent twice)');
select is(private.badge_dm_tick(), 0, 'running again sends nothing');

-- ---------------- the 24-hour cap ----------------
select pg_temp.grant_badge(:'a_id', 'tuned_in');
select is(private.badge_dm_tick(), 0, 'a second badge within 24 hours waits');
select is((select count(*)::int from private.earned_badges where user_id = :'a_id' and dm_notified_at is null), 1, 'and stays unsent');
update private.badge_dm_state set last_sent_at = now() - interval '25 hours' where user_id = :'a_id';
select is(private.badge_dm_tick(), 1, 'after 24 hours it is sent');

-- ---------------- several badges in one, the limit of 5 ----------------
select pg_temp.grant_badge(:'f_id', 'first_listen', 1);
select pg_temp.switch(:'f_id', true);       -- f turns it on only now, so the line above is marked; earn new ones
select pg_temp.grant_badge(:'f_id', 'tuned_in', 2);
select pg_temp.grant_badge(:'f_id', 'binge_listener', 3);
delete from private.fake_calls;
select is(private.badge_dm_send(:'f_id'), 'sent', 'two new badges go in one message');
select is((select body ->> 'content' from private.fake_calls where path like '/channels/%/messages' limit 1),
  E'You earned new badges on Holotable Chaos:\nTuned In: Listen to 10 episodes.\nBinge Listener: Listen to 25 episodes.\n\nSee all your badges: https://holotablechaos.com/account/#activity\n\nYou''re getting this because you turned on Discord notifications. You can turn them off any time on the Alerts tab of your account: <https://holotablechaos.com/account/#alerts>',
  'the text for several is exact');
select pg_temp.grant_badge(:'g_id', 'first_listen', 1);
select pg_temp.switch(:'g_id', true);
select pg_temp.grant_badge(:'g_id', 'tuned_in', 2);
select pg_temp.grant_badge(:'g_id', 'binge_listener', 3);
select pg_temp.grant_badge(:'g_id', 'rookie', 4);
select pg_temp.grant_badge(:'g_id', 'first_word', 5);
select pg_temp.grant_badge(:'g_id', 'regular', 6);
select pg_temp.grant_badge(:'g_id', 'veteran', 7);
delete from private.fake_calls;
select is(private.badge_dm_send(:'g_id'), 'sent', 'seven new badges still send one message');
select is((select body ->> 'content' from private.fake_calls where path like '/channels/%/messages' limit 1),
  E'You earned new badges on Holotable Chaos:\nTuned In: Listen to 10 episodes.\nBinge Listener: Listen to 25 episodes.\nRookie: Answer a Question of the Week.\nFirst Word: Post your first comment.\nRegular: Answer 5 Questions of the Week.\nand 1 more\n\nSee all your badges: https://holotablechaos.com/account/#activity\n\nYou''re getting this because you turned on Discord notifications. You can turn them off any time on the Alerts tab of your account: <https://holotablechaos.com/account/#alerts>',
  'five are listed, then "and 1 more"');
select is((select count(*)::int from private.earned_badges where user_id = :'g_id' and dm_notified_at is null), 0, 'the one beyond the list is marked notified too');
update private.badge_dm_state set last_sent_at = now() - interval '25 hours' where user_id = :'g_id';
select is(private.badge_dm_tick(), 0, 'so nothing is sent twice');

-- ---------------- not eligible ----------------
delete from private.fake_calls;
select pg_temp.grant_badge(:'c_id', 'first_listen');               -- switch off: marked at once
select pg_temp.switch(:'c_id', true);                              -- on, but Discord is not linked
select pg_temp.grant_badge(:'c_id', 'tuned_in');
select is(private.badge_dm_send(:'c_id'), 'no_discord', 'Discord not linked: skipped');
select is((select count(*)::int from private.earned_badges where user_id = :'c_id' and dm_notified_at is null), 0, 'and not sent later either');
select is((select count(*)::int from private.fake_calls), 0, 'with no contact');
insert into public.notification_prefs (user_id, discord_notifications) values (:'banned_id', true);
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');
delete from private.fake_calls;
select pg_temp.grant_badge(:'banned_id', 'first_listen');
select is(private.badge_dm_tick(), 0, 'a banned account is skipped');
select is((select dm_notified_at is not null from private.earned_badges where user_id = :'banned_id'), true, 'and marked');
select pg_temp.grant_badge(:'d_id', 'first_listen');               -- d: switch never on
insert into public.notification_prefs (user_id, discord_notifications) values (:'d_id', true);
select pg_temp.grant_badge(:'d_id', 'tuned_in');
update auth.users set deleted_at = now() where id = :'d_id';
select is(private.badge_dm_tick(), 0, 'a deleted account is skipped');
select is((select count(*)::int from private.fake_calls), 0, 'with no contact at all');
select pg_temp.switch(:'b_id', false);
update private.earned_badges set dm_notified_at = null where user_id = :'b_id' and badge_key = 'tuned_in';
select is(private.badge_dm_send(:'b_id'), 'off', 'switch off: nothing is sent');
update private.earned_badges set dm_notified_at = now() where user_id = :'b_id';

-- ---------------- closed DMs and the 3-failure stop ----------------
select pg_temp.grant_badge(:'e_id', 'first_listen', 1);
select pg_temp.switch(:'e_id', true);
select pg_temp.grant_badge(:'e_id', 'tuned_in', 2);
update private.fake_api set dm_message = 403, member = 200;
select is(private.badge_dm_send(:'e_id'), 'dms_closed', 'closed DMs: skipped and recorded');
select is((select failures from private.badge_dm_state where user_id = :'e_id'), 1, 'one failure counted');
select is(private.badge_dm_send(:'e_id'), 'wait', 'it backs off before trying again');
update private.badge_dm_state set next_attempt_at = now() where user_id = :'e_id';
update private.fake_api set dm_channel = 403, member = 404;
select is(private.badge_dm_send(:'e_id'), 'not_in_server', 'not in the server: skipped and recorded');
update private.badge_dm_state set next_attempt_at = now() where user_id = :'e_id';
select is(private.badge_dm_send(:'e_id'), 'not_in_server', 'a third failure');
update private.badge_dm_state set next_attempt_at = now() where user_id = :'e_id';
delete from private.fake_calls;
update private.fake_api set dm_channel = 200, dm_message = 200, member = 200;
select is(private.badge_dm_send(:'e_id'), 'stopped', 'after three failures it stops trying');
select pg_temp.grant_badge(:'e_id', 'rookie');
select is(private.badge_dm_tick(), 0, 'even for new badges, and the job skips them');
select is((select count(*)::int from private.fake_calls), 0, 'with no contact');
select is((select count(*)::int from private.discord_notify_log where kind = 'badge_dm' and user_id = :'e_id' and outcome <> 'done'), 3, 'each failure was recorded');
select pg_temp.switch(:'e_id', false);
select pg_temp.switch(:'e_id', true);
select is((select failures from private.badge_dm_state where user_id = :'e_id'), 0, 'turning the switch off and on starts it again');
select pg_temp.grant_badge(:'e_id', 'first_word');
select is(private.badge_dm_tick(), 1, 'and a new badge is sent');

-- ---------------- a badge earned just after the launch marking ----------------
update private.earned_badges set dm_notified_at = now();           -- the launch marking
select pg_temp.switch(:'i_id', true);
update private.site_settings set founding_member_cutoff = now() + interval '1 day';
select private.evaluate_badges(:'i_id');
update private.site_settings set founding_member_cutoff = '2001-01-01T05:00:00Z';                           -- Founding Member is backdated to the account's creation
select is((select dm_notified_at is null from private.earned_badges where user_id = :'i_id' and badge_key = 'founding_member'), true,
  'a badge earned just after the marking (even with an earlier earned date) is eligible');
delete from private.fake_calls;
select is(private.badge_dm_tick(), 1, 'and gets its message');
select ok((select body ->> 'content' from private.fake_calls where path like '/channels/%/messages' limit 1) like E'You earned a new badge on Holotable Chaos:\nFounding Member: %', 'naming that badge');

-- ---------------- a failure never blocks the evaluator ----------------
update private.fake_api set boom = true;
insert into private.listening_episodes (user_id, episode, completions) values (:'i_id', 1, 1);
select private.episodes_apply(jsonb_build_object('schema', 1, 'episodes', jsonb_build_array(
  jsonb_build_object('number', 1, 'title', 'Fictional', 'published_at', to_char(now() - interval '30 days', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'summary', 'Fictional.', 'has_question', false))));
update private.badge_dm_state set last_sent_at = null, next_attempt_at = now() where user_id = :'i_id';
select lives_ok('select private.evaluate_all_badges()', 'the badge job completes even when Discord is down');
select ok(exists (select 1 from private.earned_badges where user_id = :'i_id' and badge_key = 'first_listen'), 'and the new badge was still earned');
update private.fake_api set boom = false;

-- ---------------- overall rate limit ----------------
insert into private.discord_notify_log (kind, outcome) select 'badge_dm', 'done' from generate_series(1, 60);
update private.badge_dm_state set last_sent_at = null, next_attempt_at = now();
select is(private.badge_dm_tick(), 0, 'an overall limit of 60 an hour stops the job');
delete from private.discord_notify_log where kind = 'badge_dm' and user_id is null;

-- ---------------- access, exports, deletion ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok('select count(*) from private.badge_dm_state', '42501', null, 'signed-out visitors cannot read the state');
select throws_ok('select private.badge_dm_tick()', '42501', null, 'or run the job');
reset role;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok('select count(*) from private.badge_dm_state', '42501', null, 'a listener cannot read the state table');
select throws_ok('select private.badge_dm_send(gen_random_uuid())', '42501', null, 'or send a message');
select throws_ok('select count(*) from private.earned_badges', '42501', null, 'or read earned badges directly');
select ok(public.export_my_data() ? 'badge_direct_messages', 'Download my data includes the badge message state');
select ok(public.export_my_data() -> 'badge_direct_messages' ? 'last_message_at', 'with the last message time');
select ok(public.export_my_data() ->> 'exported_at' is not null and public.export_my_data()::text !~ 'You earned|See all your badges|fictional-bot-token', 'but no message text or token');
select pg_temp.as_user(:'b_id');
select is((select count(*)::int from public.notification_prefs), 1, 'another listener sees only their own switch');
select pg_temp.as_user(:'banned_id');
select throws_ok('select public.set_discord_notifications(true)', '42501', null, 'a banned account cannot change the switch');
select pg_temp.as_user(:'owner_id');
select ok(public.admin_export_everything() ? 'badge_dm_state', 'Export everything includes the state');
select ok(public.admin_export_everything()::text !~ 'You earned|fictional-bot-token', 'and no message text');
reset role;
delete from auth.users where id = :'a_id';
select is((select count(*)::int from private.badge_dm_state where user_id = :'a_id'), 0, 'deleting an account removes its state');
select ok(pg_get_functiondef('private.badge_dm_send(uuid)'::regprocedure) !~* 'milestone', 'the sender never mentions milestones');

select * from finish();
rollback;
