-- Discord messages, two fixes: the Alerts link has no preview card, and a roster review message/banner for an episode
-- that isn't in the database yet is held, sent with the title once it exists, and dropped after 14 days.
-- A FAKE Discord API only. Fictional IDs, token and people only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create table private.fake_calls (id serial, method text, path text, body jsonb);
create or replace function private.discord_call(p_method text, p_path text, p_body jsonb default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  insert into private.fake_calls (method, path, body) values (p_method, p_path, p_body);
  return jsonb_build_object('status', 200, 'body', jsonb_build_object('id', '999999999999999999'));
end;
$$;
alter table private.fake_calls enable row level security;

insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
select pg_temp.new_user('a@example.test', 'discord', true, '111111111111111111') as a_id \gset
select pg_temp.new_user('b@example.test', 'discord', true, '222222222222222222') as b_id \gset
select pg_temp.new_user('c@example.test', 'discord', true, '333333333333333333') as c_id \gset
select pg_temp.new_user('d@example.test', 'discord', true, '444444444444444444') as d_id \gset
insert into public.notification_prefs (user_id, discord_notifications) values (:'a_id', true), (:'b_id', true), (:'c_id', false), (:'d_id', true);
update private.site_settings set discord_guild_id = '888888888888888888', discord_alert_role_id = '666666666666666666',
  discord_announce_channel_id = '777777777777777777';
select vault.create_secret('fictional-bot-token-value', 'discord_bot_token');
select private.episodes_apply(jsonb_build_object('schema', 1, 'episodes', jsonb_build_array(
  jsonb_build_object('number', 7, 'title', 'Fictional Seven', 'published_at', to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'summary', 'Fictional.', 'has_question', false))));
insert into public.roster_requests (user_id, ally_code, goals) values
  (:'a_id', '111222333', 'Fictional goals A'), (:'b_id', '111222334', 'Fictional goals B'),
  (:'c_id', '111222335', 'Fictional goals C'), (:'d_id', '111222336', 'Fictional goals D');
delete from private.fake_calls;

-- ---------------- the preview card ----------------
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select public.admin_set_roster_status(id, 'aired', 7) from public.roster_requests where user_id = :'d_id';
reset role;
select is(private.roster_dm_tick(), 1, 'a normal message is sent');
select ok((select body ->> 'content' from private.fake_calls where path like '/channels/%/messages' limit 1)
  like '%Listen here: https://holotablechaos.com/podcast/episodes/episode-7' || E'\n\n' || '%', 'the episode link is left as it was, so it keeps its preview');
select ok((select body ->> 'content' from private.fake_calls where path like '/channels/%/messages' limit 1)
  like '%of your account: <https://holotablechaos.com/account/#alerts>', 'the Alerts link is wrapped in angle brackets, so it has no preview');
select is((select (body ->> 'content') ~ '(^|[^<])https://holotablechaos.com/account/' from private.fake_calls where path like '/channels/%/messages' limit 1), false,
  'and no bare Alerts link is left');

-- ---------------- an episode that is not there yet is held ----------------
delete from private.fake_calls;
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select public.admin_set_roster_status(id, 'aired', 99) from public.roster_requests where user_id = :'a_id';
reset role;
select is(private.roster_dm_tick(), 0, 'for a missing episode nothing is sent');
select is((select count(*)::int from private.fake_calls), 0, 'and Discord is not contacted');
select is((select dm_status from private.roster_aired_notices where user_id = :'a_id'), 'pending', 'the message is held');
select is((select dm_attempts from private.roster_aired_notices where user_id = :'a_id'), 0, 'without counting as a failed try');
select ok((select dm_next_at from private.roster_aired_notices where user_id = :'a_id') between now() + interval '50 seconds' and now() + interval '70 seconds', 'and looked at again in a minute');
select is(private.roster_dm_tick(), 0, 'running again before then does nothing');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.my_roster_notice(), null, 'the banner is held too');
reset role;

-- the episode appears
select private.episodes_apply(jsonb_build_object('schema', 1, 'episodes', jsonb_build_array(
  jsonb_build_object('number', 99, 'title', 'Fictional Late Arrival', 'published_at', to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'summary', 'Fictional.', 'has_question', false))));
update private.roster_aired_notices set dm_next_at = now() where user_id = :'a_id';
select is(private.roster_dm_tick(), 1, 'once the episode exists the message is sent');
select is((select body ->> 'content' from private.fake_calls where path like '/channels/%/messages' limit 1),
  E'Your roster review has aired. The Holotable Chaos crew covered your roster in Episode 99, "Fictional Late Arrival".\n\nListen here: https://holotablechaos.com/podcast/episodes/episode-99\n\nYou''re getting this because you turned on Discord notifications. You can turn them off any time on the Alerts tab of your account: <https://holotablechaos.com/account/#alerts>',
  'with the title and a link that exists');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.my_roster_notice() ->> 'title', 'Fictional Late Arrival', 'and the banner appears with the title');
reset role;
update private.roster_aired_notices set dm_next_at = now();
select is(private.roster_dm_tick(), 0, 'it is never sent a second time');
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select public.admin_set_roster_status(id, 'aired', 99) from public.roster_requests where user_id = :'a_id';
select public.admin_set_roster_status(id, 'reviewed') from public.roster_requests where user_id = :'a_id';
select public.admin_set_roster_status(id, 'aired', 99) from public.roster_requests where user_id = :'a_id';
reset role;
update private.roster_aired_notices set dm_next_at = now();
select is(private.roster_dm_tick(), 0, 'a request marked aired twice still sends once');
select is((select count(*)::int from private.fake_calls where path like '/channels/%/messages'), 1, 'exactly one message for A since the held section began, no duplicates');

-- ---------------- dropped after 14 days ----------------
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select public.admin_set_roster_status(id, 'aired', 98) from public.roster_requests where user_id = :'b_id';
select public.admin_set_roster_status(id, 'aired', 97) from public.roster_requests where user_id = :'c_id';   -- C: switch off
reset role;
select is(private.roster_dm_tick(), 0, 'B is held');
update private.roster_aired_notices set created_at = now() - interval '13 days 23 hours' where user_id = :'b_id';
select is(private.roster_dm_tick(), 0, 'still held just under 14 days');
select is((select dm_status from private.roster_aired_notices where user_id = :'b_id'), 'pending', 'and still pending');
update private.roster_aired_notices set created_at = now() - interval '15 days', dm_next_at = now() where user_id in (:'b_id', :'c_id');
delete from private.fake_calls;
select is(private.roster_dm_tick(), 0, 'after 14 days nothing is sent');
select is((select dm_status from private.roster_aired_notices where user_id = :'b_id'), 'no_episode', 'the message is dropped and the reason recorded');
select is((select dropped_reason from private.roster_aired_notices where user_id = :'b_id'), 'episode_missing', 'as "episode missing"');
select ok((select dismissed_at is not null from private.roster_aired_notices where user_id = :'b_id'), 'and the banner is dropped with it');
select is((select count(*)::int from private.discord_notify_log where kind = 'roster_dm' and outcome = 'skipped' and user_id = :'b_id'), 1, 'it is logged as skipped');
select is((select dropped_reason from private.roster_aired_notices where user_id = :'c_id'), 'episode_missing', 'a held banner is dropped the same way when the message was never going to send');
select is((select count(*)::int from private.fake_calls), 0, 'and Discord is never contacted for dropped ones');
select private.episodes_apply(jsonb_build_object('schema', 1, 'episodes', jsonb_build_array(
  jsonb_build_object('number', 98, 'title', 'Fictional Too Late', 'published_at', to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'summary', 'Fictional.', 'has_question', false))));
update private.roster_aired_notices set dm_next_at = now();
select is(private.roster_dm_tick(), 0, 'if the episode turns up later, a dropped message is not sent');
set local role authenticated;
select pg_temp.as_user(:'b_id');
select is(public.my_roster_notice(), null, 'and its banner does not appear');
reset role;

select * from finish();
rollback;
