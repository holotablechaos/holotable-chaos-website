-- Welcome messages for new Discord members. A FAKE Discord API only: private.discord_call() and private.notify_admins()
-- are replaced for this transaction. Fictional IDs, token, names and people only. Nothing here calls Discord.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
-- A fictional member ID (18 digits, all starting 9977).
create function pg_temp.mem(n integer) returns text language sql as $$ select '9977' || lpad(n::text, 14, '0'); $$;

-- The fake server: members in a table (returned in user-ID order, 1000 per page at most), one status per kind of call.
create table private.fake_members (id text primary key, joined timestamptz, bot boolean default false, nick text, username text);
create table private.fake_calls (id serial, method text, path text, body jsonb);
create table private.fake_alerts (id serial, message text);
create table private.fake_cfg (members integer, guild integer, post integer, channel integer, member_count integer, crash_at timestamptz);
insert into private.fake_cfg values (200, 200, 200, 200, 25, null);
create sequence private.fake_post_seq;   -- a sequence is not rolled back, so it counts posts even if a "crash" undoes the rest
create or replace function private.discord_call(p_method text, p_path text, p_body jsonb default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  f private.fake_cfg%rowtype;
  v_after numeric;
  v_limit integer;
  v_arr jsonb;
begin
  insert into private.fake_calls (method, path, body) values (p_method, p_path, p_body);
  select * into f from private.fake_cfg;
  if p_method = 'GET' and p_path like '/guilds/%/members?%' then
    if f.members <> 200 then
      return jsonb_build_object('status', f.members, 'body', jsonb_build_object('message', 'fictional error', 'code', 50001));
    end if;
    v_limit := substring(p_path from 'limit=([0-9]+)')::integer;
    v_after := coalesce(substring(p_path from 'after=([0-9]+)')::numeric, 0);
    select coalesce(jsonb_agg(jsonb_build_object('user', jsonb_build_object('id', m.id, 'bot', m.bot, 'username', m.username),
                                                 'nick', m.nick, 'joined_at', m.joined) order by m.id::numeric), '[]'::jsonb)
      into v_arr from (select * from private.fake_members where id::numeric > v_after order by id::numeric limit v_limit) m;
    return jsonb_build_object('status', 200, 'body', v_arr);
  elsif p_method = 'GET' and p_path like '/guilds/%?with_counts=true' then
    return jsonb_build_object('status', f.guild, 'body', jsonb_build_object('approximate_member_count', f.member_count));
  elsif p_method = 'GET' and p_path like '/guilds/%' then
    return jsonb_build_object('status', f.guild, 'body', jsonb_build_object('id', 'x'));
  elsif p_method = 'GET' and p_path like '/channels/%' then
    return jsonb_build_object('status', f.channel, 'body', jsonb_build_object('id', 'x'));
  elsif p_method = 'POST' and p_path like '/channels/%/messages' then
    if f.post in (200, 201) then
      perform nextval('private.fake_post_seq');
    end if;
    return jsonb_build_object('status', f.post, 'body', case when f.post = 429 then jsonb_build_object('retry_after', 0, 'global', false) else jsonb_build_object('id', 'x') end);
  end if;
  return jsonb_build_object('status', 404);
end;
$$;
create or replace function private.notify_admins(p_message text) returns void
language sql security definer set search_path = '' as $$ insert into private.fake_alerts (message) values (p_message); $$;
alter table private.fake_members enable row level security;
alter table private.fake_calls enable row level security;
alter table private.fake_alerts enable row level security;
alter table private.fake_cfg enable row level security;

-- Test only: makes the checkpoint update fail (a "crash" right after a post) for one join time.
create function private.fake_crash() returns trigger language plpgsql as $$
begin
  if new.welcome_checkpoint is distinct from old.welcome_checkpoint and new.welcome_checkpoint = (select crash_at from private.fake_cfg) then
    raise exception 'fictional crash';
  end if;
  return new;
end;
$$;
create trigger fake_crash before update on private.site_settings for each row execute function private.fake_crash();

-- One scheduled run, as cron does it: reset the flag, then ten steps.
create function pg_temp.run() returns text[] language plpgsql as $$
declare r text[] := '{}';
begin
  perform set_config('hc.welcome_run', '0', false);
  for i in 1..10 loop r := r || private.welcome_step(); end loop;
  return r;
end;
$$;
create function pg_temp.try_step() returns text language plpgsql as $$
begin
  return private.welcome_step();
exception when others then
  return 'crashed';
end;
$$;
create function pg_temp.posts() returns integer language sql as $$
  select count(*)::integer from private.fake_calls where method = 'POST' and path like '/channels/%/messages';
$$;
create function pg_temp.scans() returns integer language sql as $$
  select count(*)::integer from private.fake_calls where method = 'GET' and path like '/guilds/%/members?%';
$$;

insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'discord', true, '121212121212121212') as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
select pg_temp.new_user('a@example.test', 'discord', true, '111111111111111111') as a_id \gset
select pg_temp.new_user('b@example.test', 'discord', true, '222222222222222222') as b_id \gset
select pg_temp.new_user('banned@example.test', 'discord', true, '333333333333333333') as banned_id \gset
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table has row-level security turned on');
select is((select count(*)::int from cron.job where jobname = 'discord-welcome' and schedule = '*/5 * * * *'), 1, 'the job is scheduled every five minutes');
select is((select (length(command) - length(replace(command, 'commit;', ''))) / 7 from cron.job where jobname = 'discord-welcome'), 10, 'it commits after each of ten steps');
select is((select welcome_enabled from private.site_settings), false, 'welcomes are off by default');
select is((select welcome_second_line from private.site_settings), true, 'the second line is on by default');
select is((select welcome_no_ping from private.site_settings), false, 'pinging is the default');

-- ---------------- the text ----------------
select is(private.welcome_text('<@123456789012345678>', true),
  E'Welcome to the Holotable Chaos Discord, <@123456789012345678>! Glad you''re here.\nWant a ping for each new episode? Switch on Discord notifications here: <https://holotablechaos.com/account/#alerts>',
  'the exact text with the second line');
select is(private.welcome_text('<@123456789012345678>', false),
  'Welcome to the Holotable Chaos Discord, <@123456789012345678>! Glad you''re here.', 'and without it');

-- Members who are already here (joined before the switch).
insert into private.fake_members (id, joined, username) values
  (pg_temp.mem(1), now() - interval '1 day', 'existing_one'), (pg_temp.mem(2), now() - interval '7 hours', 'existing_two');

-- ---------------- not set up: everything skips quietly ----------------
update private.site_settings set welcome_enabled = true, welcome_checkpoint = now() - interval '6 hours';
select is(pg_temp.run(), array_fill('idle'::text, array[1]) || array_fill('stopped'::text, array[9]), 'no token, server or channel: the job does nothing');
select is((select count(*)::int from private.fake_calls), 0, 'and makes no request');
select is((select count(*)::int from private.fake_alerts), 0, 'and raises no alert');
update private.site_settings set welcome_enabled = false, welcome_checkpoint = null;
select vault.create_secret('fictional-bot-token-value', 'discord_bot_token');
update private.site_settings set discord_guild_id = '888888888888888888';
select throws_ok($$update private.site_settings set discord_welcome_channel_id = 'nope'$$, '23514', null, 'the channel ID must be a Discord snowflake');
select is((pg_temp.run())[1], 'idle', 'off: the job does nothing');
update private.site_settings set discord_welcome_channel_id = '333333333333333333';

-- ---------------- the owner switches it on: nobody already here is welcomed ----------------
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_set_welcome(true) ->> 'result', 'on', 'the owner switches it on');
reset role;
select is((select welcome_checkpoint from private.site_settings), now(), 'the checkpoint is the moment of switching');
select is(pg_temp.run(), array_fill('none'::text, array[1]) || array_fill('stopped'::text, array[9]), 'people already in the server are not welcomed');
select is(pg_temp.posts(), 0, 'nothing was posted');
select is(pg_temp.scans(), 1, 'an idle run reads the member list once');
update private.site_settings set welcome_checkpoint = now() - interval '6 hours';   -- test only: so the new members below can have joined "in the past"

-- ---------------- a new member is welcomed once, the mention pings only them ----------------
delete from private.fake_calls;
insert into private.fake_members (id, joined, nick, username) values (pg_temp.mem(3), now() - interval '5 hours' + interval '1 minute', 'Fictional Newcomer', 'newcomer');
select is(pg_temp.run(), array['sent', 'none'] || array_fill('stopped'::text, array[8]), 'a new member is welcomed');
select is((select path from private.fake_calls where method = 'POST'), '/channels/333333333333333333/messages', 'in the welcome channel');
select is((select body ->> 'content' from private.fake_calls where method = 'POST'),
  'Welcome to the Holotable Chaos Discord, <@' || pg_temp.mem(3) || E'>! Glad you''re here.\nWant a ping for each new episode? Switch on Discord notifications here: <https://holotablechaos.com/account/#alerts>',
  'with the exact text');
select is((select body -> 'allowed_mentions' from private.fake_calls where method = 'POST'), jsonb_build_object('parse', '[]'::jsonb, 'users', jsonb_build_array(pg_temp.mem(3))),
  'it pings only that user: no @everyone, @here or roles');
select ok((select body ->> 'content' from private.fake_calls where method = 'POST') !~ '@everyone|@here|<@&', 'and the text has none of those');
select is((select welcome_checkpoint from private.site_settings), now() - interval '5 hours' + interval '1 minute', 'the checkpoint moved to that member''s join time');
select is((pg_temp.run())[1], 'none', 'the next run welcomes nobody');
select is(pg_temp.posts(), 1, 'so it was welcomed once');

-- ---------------- bots ----------------
insert into private.fake_members (id, joined, bot, username) values (pg_temp.mem(4), now() - interval '5 hours' + interval '2 minutes', true, 'fictionalbot');
select is((pg_temp.run())[1], 'none', 'a bot is skipped');
select is(pg_temp.posts(), 1, 'and nothing is posted for it');

-- ---------------- the second line off ----------------
update private.site_settings set welcome_second_line = false;
insert into private.fake_members (id, joined, username) values (pg_temp.mem(5), now() - interval '5 hours' + interval '3 minutes', 'plainjoin');
select is((pg_temp.run())[1], 'sent', 'welcomed with the second line off');
select is((select body ->> 'content' from private.fake_calls where method = 'POST' order by id desc limit 1),
  'Welcome to the Holotable Chaos Discord, <@' || pg_temp.mem(5) || E'>! Glad you''re here.', 'only the first line');
update private.site_settings set welcome_second_line = true;

-- ---------------- no ping: the display name in bold, nobody mentioned ----------------
update private.site_settings set welcome_no_ping = true;
insert into private.fake_members (id, joined, nick, username) values (pg_temp.mem(6), now() - interval '5 hours' + interval '4 minutes', '**Bold** @everyone _x_', 'pinger');
select is((pg_temp.run())[1], 'sent', 'welcomed with no ping');
select is((select body -> 'allowed_mentions' from private.fake_calls where method = 'POST' order by id desc limit 1), '{"parse": []}'::jsonb, 'nobody can be pinged');
select is((select body ->> 'content' from private.fake_calls where method = 'POST' order by id desc limit 1),
  private.welcome_text('**' || private.discord_plain('**Bold** @everyone _x_') || '**', true), 'the name is bold and escaped');
select ok((select body ->> 'content' from private.fake_calls where method = 'POST' order by id desc limit 1) !~ '<@[0-9]', 'and there is no mention in the text');
update private.site_settings set welcome_no_ping = false;
insert into private.fake_members (id, joined, nick, username) values (pg_temp.mem(7), now() - interval '4 hours 50 minutes', repeat('*', 300), 'longname');
select is((pg_temp.run())[1], 'sent', 'welcomed');
select ok((select char_length(body ->> 'content') from private.fake_calls where method = 'POST' order by id desc limit 1) < 1000, 'a message stays well under 2000 characters');
update private.site_settings set welcome_no_ping = true;
insert into private.fake_members (id, joined, nick, username) values (pg_temp.mem(8), now() - interval '4 hours 40 minutes', repeat('*', 300), 'longname2');
select pg_temp.run();
select ok((select char_length(body ->> 'content') from private.fake_calls where method = 'POST' order by id desc limit 1) < 1000, 'even a very long name in bold stays well under 2000');
update private.site_settings set welcome_no_ping = false;

-- ---------------- a rejoin with a later join time is welcomed again ----------------
update private.fake_members set joined = now() - interval '4 hours' where id = pg_temp.mem(3);
select is((pg_temp.run())[1], 'sent', 'a person who left and rejoined is welcomed again');
select is((select count(*)::int from private.fake_calls where method = 'POST' and body ->> 'content' like '%<@' || pg_temp.mem(3) || '>%'), 2, 'the same person has two welcomes, one per join');

-- ---------------- oldest first, and at most 10 per run ----------------
-- IDs ascend while join times descend, so the oldest member has the HIGHEST ID.
insert into private.fake_members (id, joined, username)
  select pg_temp.mem(100 + k), now() - interval '3 hours' - make_interval(secs => k), 'batch' || k from generate_series(0, 11) k;
delete from private.fake_calls;
select is(pg_temp.run(), array_fill('sent'::text, array[10]), 'a run sends at most 10 welcomes');
select is(pg_temp.posts(), 10, 'ten posts');
select is((select substring(body ->> 'content' from '<@([0-9]+)>') from private.fake_calls where method = 'POST' order by id limit 1), pg_temp.mem(111), 'the oldest join goes first, whatever its ID');
select is((select welcome_checkpoint from private.site_settings), now() - interval '3 hours' - make_interval(secs => 2), 'the checkpoint is the 10th oldest join');
select is(pg_temp.run(), array['sent', 'sent', 'none'] || array_fill('stopped'::text, array[7]), 'the next run sends the other two');
select is(pg_temp.posts(), 12, 'twelve in all, each once');

-- ---------------- failures: the checkpoint never moves on a failed post; the third failure skips, with one alert ----------------
insert into private.fake_members (id, joined, username) values (pg_temp.mem(200), now() - interval '2 hours', 'failing');
update private.fake_cfg set post = 500;
select is((select welcome_checkpoint from private.site_settings), (select now() - interval '3 hours' - make_interval(secs => 0)), 'before: the checkpoint is at the last welcome');
select is(pg_temp.run(), array['retry'] || array_fill('stopped'::text, array[9]), 'a failed post is retried in the next run, not over and over in this one');
select is((select welcome_checkpoint from private.site_settings), now() - interval '3 hours' - make_interval(secs => 0), 'the checkpoint did not move');
select is((pg_temp.run())[1], 'retry', 'the second failure');
select is((select welcome_checkpoint from private.site_settings), now() - interval '3 hours' - make_interval(secs => 0), 'still did not move');
select is((select count(*)::int from private.fake_alerts), 0, 'no alert yet');
select is(pg_temp.run(), array['skipped', 'none'] || array_fill('stopped'::text, array[8]), 'the third failure skips that member');
select is((select welcome_checkpoint from private.site_settings), now() - interval '2 hours', 'and moves past them');
select is((select count(*)::int from private.fake_alerts), 1, 'with one alert');
select ok((select message from private.fake_alerts) !~ '[0-9]{17}', 'that holds no ID');
update private.fake_cfg set post = 200;

-- A busy Discord is not the member's fault.
insert into private.fake_members (id, joined, username) values (pg_temp.mem(210), now() - interval '110 minutes', 'limited');
update private.fake_cfg set post = 429;
select is((pg_temp.run())[1], 'limited', 'rate limited: waits and gives up for this run');
select is((select welcome_fail_count from private.site_settings), 0, 'without counting a failure against the member');
select is((select welcome_checkpoint from private.site_settings), now() - interval '2 hours', 'or moving the checkpoint');
update private.fake_cfg set post = 200;
select is((pg_temp.run())[1], 'sent', 'welcomed on the next run');

-- A Discord problem with listing members: a temporary error changes nothing.
update private.fake_cfg set members = 500;
select is((pg_temp.run())[1], 'error', 'a temporary Discord error only counts as a failed attempt');
select is((select welcome_paused from private.site_settings), false, 'and does not pause');
update private.fake_cfg set members = 200;

-- ---------------- permission problems pause the job and alert once ----------------
delete from private.fake_alerts;
insert into private.fake_members (id, joined, username) values (pg_temp.mem(220), now() - interval '100 minutes', 'blocked');
update private.fake_cfg set members = 403, guild = 200;
select is(pg_temp.run(), array['paused'] || array_fill('stopped'::text, array[9]), 'a missing Server Members intent pauses the job');
select is((select welcome_pause_reason from private.site_settings), 'no_intent', 'with the reason recorded');
select is((select count(*)::int from private.fake_alerts), 1, 'and one alert');
delete from private.fake_calls;
select is((pg_temp.run())[1], 'idle', 'while paused nothing runs');
select is((select count(*)::int from private.fake_calls), 0, 'and no request is made');
select is((select count(*)::int from private.fake_alerts), 1, 'and no second alert');
select is(pg_temp.posts(), 0, 'nothing posted');

set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_check_welcome_connection() ->> 'result', 'no_intent', 'Check connection says the intent is missing');
reset role;
select is((select welcome_paused from private.site_settings), true, 'and does not clear the pause');
update private.fake_cfg set guild = 403;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_check_welcome_connection() ->> 'result', 'no_access', 'no access to the server is told apart from the intent');
reset role;
update private.fake_cfg set members = 404;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_check_welcome_connection() ->> 'result', 'wrong_server', 'a wrong server ID is told apart');
reset role;
update private.fake_cfg set members = 401;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_check_welcome_connection() ->> 'result', 'bad_token', 'a rejected token is told apart');
reset role;
update private.fake_cfg set members = 200, guild = 200, member_count = 10001;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_check_welcome_connection() ->> 'result', 'too_many', 'too many members is told apart');
reset role;
update private.fake_cfg set member_count = 25, channel = 403;
-- Check connection has now been used 5 times this hour: reset the allowance for the rest of the test.
delete from private.rate_limit_hits where action = 'welcome_check';
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_check_welcome_connection() ->> 'result', 'channel', 'a channel the bot cannot see is told apart');
reset role;
select is((select welcome_paused from private.site_settings), true, 'the pause is still there');
update private.fake_cfg set channel = 200;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_check_welcome_connection() ->> 'result', 'ok', 'when everything is fine it says OK');
reset role;
select is((select welcome_paused from private.site_settings), false, 'and clears the pause');
select is((select welcome_pause_reason from private.site_settings), null, 'and the reason');
select is((pg_temp.run())[1], 'sent', 'the waiting member is welcomed');

-- A 403 when posting also pauses, and alerts once.
delete from private.fake_alerts;
insert into private.fake_members (id, joined, username) values (pg_temp.mem(230), now() - interval '90 minutes', 'nochannel');
update private.fake_cfg set post = 403;
select is((pg_temp.run())[1], 'paused', 'a 403 when posting pauses the job');
select is((select welcome_pause_reason from private.site_settings), 'channel', 'as a channel problem');
select is((select count(*)::int from private.fake_alerts), 1, 'with one alert');
select is((pg_temp.run())[1], 'idle', 'and then waits');
select is((select count(*)::int from private.fake_alerts), 1, 'quietly');
update private.fake_cfg set post = 200;
update private.site_settings set welcome_paused = false, welcome_pause_reason = null;
select is((pg_temp.run())[1], 'sent', 'welcomed once it is fixed');

-- ---------------- a crash between a post and its checkpoint update repeats at most one welcome ----------------
insert into private.fake_members (id, joined, username) values
  (pg_temp.mem(400), now() - interval '50 minutes', 'crash_a'), (pg_temp.mem(401), now() - interval '49 minutes', 'crash_b'),
  (pg_temp.mem(402), now() - interval '48 minutes', 'crash_c');
select last_value as seq_before from private.fake_post_seq \gset
update private.fake_cfg set crash_at = now() - interval '49 minutes';
select set_config('hc.welcome_run', '0', false);
select is(pg_temp.try_step(), 'sent', 'the first welcome commits');
select is(pg_temp.try_step(), 'crashed', 'the second is posted, then the run dies before its checkpoint');
update private.fake_cfg set crash_at = null;
select is((select welcome_checkpoint from private.site_settings), now() - interval '50 minutes', 'the first welcome stays committed');
select pg_temp.run();
select is((select last_value from private.fake_post_seq) - :seq_before, 4::bigint, 'three members, four posts: exactly one repeat');
select is((select welcome_checkpoint from private.site_settings), now() - interval '48 minutes', 'and everyone is caught up');

-- ---------------- the daily cap (100), with one alert ----------------
delete from private.fake_alerts;
update private.site_settings set welcome_daily = jsonb_build_object(to_char(now() at time zone 'utc', 'YYYY-MM-DD'), jsonb_build_object('sent', 99));
insert into private.fake_members (id, joined, username) values
  (pg_temp.mem(300), now() - interval '30 minutes', 'cap_a'), (pg_temp.mem(301), now() - interval '29 minutes', 'cap_b'), (pg_temp.mem(302), now() - interval '28 minutes', 'cap_c');
select is(pg_temp.run(), array['sent', 'capped'] || array_fill('stopped'::text, array[8]), 'the 100th is sent, then the daily cap stops welcoming');
select ok((select welcome_checkpoint from private.site_settings) > now() - interval '1 minute', 'the checkpoint moves to now');
select is((select (welcome_daily -> to_char(now() at time zone 'utc', 'YYYY-MM-DD') ->> 'capped')::int from private.site_settings), 2, 'the rest are counted as skipped (cap)');
select is((select count(*)::int from private.fake_alerts), 1, 'with one alert');
insert into private.fake_members (id, joined, username) values (pg_temp.mem(303), now() + interval '1 hour', 'cap_d');
select is((pg_temp.run())[1], 'capped', 'a later join the same day is skipped too');
select is((select count(*)::int from private.fake_alerts), 1, 'without a second alert');
select is(pg_temp.posts(), (select count(*)::int from private.fake_calls where method = 'POST'), 'posts are counted from the fake');

-- ---------------- size: paging, and the 10,000 safety limit ----------------
update private.site_settings set welcome_daily = '{}'::jsonb;
delete from private.fake_members where id >= pg_temp.mem(100);
delete from private.fake_members where id = any (array[pg_temp.mem(3), pg_temp.mem(4), pg_temp.mem(5), pg_temp.mem(6), pg_temp.mem(7), pg_temp.mem(8)]);
update private.site_settings set welcome_checkpoint = now() - interval '10 minutes';
delete from private.fake_members where id <> pg_temp.mem(1) and id <> pg_temp.mem(2);
insert into private.fake_members (id, joined, username) select pg_temp.mem(1000 + k), now() - interval '2 days', 'bulk' || k from generate_series(1, 998) k;
delete from private.fake_calls;
select is((pg_temp.run())[1], 'none', '1000 members, none new');
select is(pg_temp.scans(), 2, 'exactly one full page costs two requests (the second is empty)');
insert into private.fake_members (id, joined, username) select pg_temp.mem(3000 + k), now() - interval '2 days', 'bulk' || k from generate_series(1, 1500) k;
-- a new member whose ID is on the last page
insert into private.fake_members (id, joined, username) values (pg_temp.mem(9000), now() - interval '5 minutes', 'lastpage');
delete from private.fake_calls;
select is((pg_temp.run())[1], 'sent', 'a new member on the third page is found');
select is((select count(*)::int from private.fake_calls where method = 'GET' and path like '/guilds/%/members?%'), 6, '2,500 members cost three pages a scan, and a welcome is followed by one more scan');
select is((select substring(body ->> 'content' from '<@([0-9]+)>') from private.fake_calls where method = 'POST'), pg_temp.mem(9000), 'and it is the right one');
select is((select count(*)::int from private.fake_calls where path like '%after=0' ), 2, 'paging starts from zero');
select ok(exists (select 1 from private.fake_calls where path like '%limit=1000&after=' || pg_temp.mem(1000 + 998)), 'and continues from the last ID of a page');
insert into private.fake_members (id, joined, username)
  select pg_temp.mem(20000 + k), now() - interval '2 days', 'bulk' || k from generate_series(1, 10000 - (select count(*)::int from private.fake_members)) k;
select is((select count(*)::int from private.fake_members), 10000, 'exactly 10,000 members');
delete from private.fake_calls;
select is((pg_temp.run())[1], 'none', 'is within the limit');
select is(pg_temp.scans(), 11, 'at the cost of 11 requests');
insert into private.fake_members (id, joined, username) values (pg_temp.mem(40000), now() - interval '2 days', 'onetoomany');
delete from private.fake_alerts;
select is(pg_temp.run(), array['paused'] || array_fill('stopped'::text, array[9]), 'more than 10,000 pauses the job');
select is((select welcome_pause_reason from private.site_settings), 'too_many', 'as too many members');
select is((select count(*)::int from private.fake_alerts), 1, 'with one alert');
delete from private.fake_members where id >= pg_temp.mem(20000);
update private.site_settings set welcome_paused = false, welcome_pause_reason = null;

-- ---------------- the owner's switch, tools and limits ----------------
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_set_welcome(true) ->> 'result', 'already', 'switching on again changes nothing');
reset role;
select is((select welcome_checkpoint from private.site_settings), now() - interval '5 minutes', 'the checkpoint did not move');
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_set_welcome(false) ->> 'result', 'off', 'the owner switches it off');
reset role;
select is((pg_temp.run())[1], 'idle', 'and the job does nothing');
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_set_welcome(true) ->> 'result', 'on', 'switching on again');
reset role;
select is((select welcome_checkpoint from private.site_settings), now(), 'sets the checkpoint to now');
select is((select count(*)::int from public.audit_log where action = 'welcome_switched_on'), 2, 'each switch is audited');
select is((select count(*)::int from public.audit_log where action = 'welcome_switched_off'), 1, 'both ways');
update private.site_settings set discord_welcome_channel_id = null;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_set_welcome(true) ->> 'result', 'not_set_up', 'it cannot be switched on before the channel is set');
select throws_ok('select public.owner_set_welcome(true)', 'P0001', null, 'the switch is limited to five an hour');
reset role;
update private.site_settings set discord_welcome_channel_id = '333333333333333333';

-- The test welcome: pings only the admin role.
select throws_ok($$update private.site_settings set discord_welcome_test_role_id = 'nope'$$, '23514', null, 'the admin role ID must be a Discord snowflake');
update private.site_settings set discord_welcome_test_role_id = '454545454545454545';
delete from private.fake_calls;
select welcome_checkpoint as cp_before, welcome_daily::text as daily_before from private.site_settings \gset
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_send_welcome_test() ->> 'result', 'sent', 'the test welcome is sent');
reset role;
select is((select body -> 'allowed_mentions' from private.fake_calls where method = 'POST'), jsonb_build_object('parse', '[]'::jsonb, 'roles', jsonb_build_array('454545454545454545')),
  'it pings only the admin role: no users, @everyone, @here or other roles');
select is((select body ->> 'content' from private.fake_calls where method = 'POST'),
  E'TEST (not a real member): Welcome to the Holotable Chaos Discord, <@&454545454545454545>! Glad you''re here.\nWant a ping for each new episode? Switch on Discord notifications here: <https://holotablechaos.com/account/#alerts>',
  'and is clearly labelled a test, with the second line');
update private.site_settings set welcome_second_line = false;
delete from private.fake_calls;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select public.owner_send_welcome_test();
reset role;
select is((select body ->> 'content' from private.fake_calls where method = 'POST'),
  'TEST (not a real member): Welcome to the Holotable Chaos Discord, <@&454545454545454545>! Glad you''re here.', 'without it when that is off');
update private.site_settings set welcome_second_line = true;
select is((select welcome_checkpoint from private.site_settings), :'cp_before'::timestamptz, 'the checkpoint is untouched');
select is((select welcome_daily::text from private.site_settings), :'daily_before', 'and so are the counts');
update private.site_settings set discord_welcome_test_role_id = null;
delete from private.fake_calls;
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.owner_send_welcome_test() ->> 'result', 'sent_no_ping', 'without an admin role ID it sends with no ping and says so');
reset role;
select is((select body -> 'allowed_mentions' from private.fake_calls where method = 'POST'), '{"parse": []}'::jsonb, 'nobody is pinged');
select ok((select body ->> 'content' from private.fake_calls where method = 'POST') ~ '^TEST \(not a real member\): ' and (select body ->> 'content' from private.fake_calls where method = 'POST') !~ '<@', 'still labelled, with no mention');
select is((select count(*)::int from public.audit_log where action = 'welcome_test_sent'), 3, 'each test is audited');
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select throws_ok('select public.owner_send_welcome_test()', 'P0001', null, 'the test is limited to three an hour');
reset role;
select is((select count(*)::int from public.audit_log where action = 'welcome_connection_checked'), 7, 'every connection check was audited');
select (select (sum((v.value ->> 'sent')::int))::text from private.site_settings s, jsonb_each(s.welcome_daily) v) as sent_total \gset
delete from private.rate_limit_hits where action = 'welcome_check';
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select public.owner_check_welcome_connection() from generate_series(1, 5);
select throws_ok('select public.owner_check_welcome_connection()', 'P0001', null, 'the check is limited to five an hour');
select is(public.owner_welcome_overview() #>> '{days7,sent}', :'sent_total', 'the overview shows the counts');
select ok(public.owner_welcome_overview() ? 'days7' and public.owner_welcome_overview() #>> '{configured,channel}' = 'true', 'and what is set up');
reset role;

-- ---------------- the access matrix ----------------
set local role anon;
select throws_ok('select public.owner_welcome_overview()', '42501', null, 'signed out: no overview');
select throws_ok('select public.owner_set_welcome(true)', '42501', null, 'no switch');
select throws_ok('select public.owner_check_welcome_connection()', '42501', null, 'no connection check');
select throws_ok('select public.owner_send_welcome_test()', '42501', null, 'no test welcome');
select throws_ok('select private.welcome_step()', '42501', null, 'and no running the job');
select throws_ok('select count(*) from private.site_settings', '42501', null, 'or reading the settings');
reset role;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok('select public.owner_welcome_overview()', '42501', null, 'a listener: no overview');
select throws_ok('select public.owner_set_welcome(true)', '42501', null, 'no switch');
select throws_ok('select public.owner_check_welcome_connection()', '42501', null, 'no connection check');
select throws_ok('select public.owner_send_welcome_test()', '42501', null, 'no test welcome');
select throws_ok('select private.welcome_step()', '42501', null, 'and no running the job');
select throws_ok('select count(*) from private.site_settings', '42501', null, 'or reading the settings');
select pg_temp.as_user(:'b_id');
select throws_ok('select public.owner_welcome_overview()', '42501', null, 'another listener: no overview');
select throws_ok('select public.owner_set_welcome(false)', '42501', null, 'no switch');
select throws_ok('select public.owner_check_welcome_connection()', '42501', null, 'no connection check');
select throws_ok('select public.owner_send_welcome_test()', '42501', null, 'no test welcome');
select pg_temp.as_user(:'banned_id');
select throws_ok('select public.owner_welcome_overview()', '42501', null, 'a banned account: no overview');
select throws_ok('select public.owner_set_welcome(true)', '42501', null, 'no switch');
select throws_ok('select public.owner_check_welcome_connection()', '42501', null, 'no connection check');
select throws_ok('select public.owner_send_welcome_test()', '42501', null, 'no test welcome');
select pg_temp.as_user(:'admin_id');
select throws_ok('select public.owner_welcome_overview()', '42501', null, 'an admin: no overview');
select throws_ok('select public.owner_set_welcome(true)', '42501', null, 'no switch');
select throws_ok('select public.owner_check_welcome_connection()', '42501', null, 'no connection check');
select throws_ok('select public.owner_send_welcome_test()', '42501', null, 'no test welcome');
reset role;
select is((select welcome_enabled from private.site_settings), true, 'none of that changed the switch');

-- ---------------- nothing about any person is stored or logged ----------------
create function pg_temp.hits(p_pattern text) returns text language plpgsql as $$
declare r record; n bigint; found text := '';
begin
  for r in select nsp.nspname, c.relname from pg_class c join pg_namespace nsp on nsp.oid = c.relnamespace
            where c.relkind = 'r' and nsp.nspname in ('public', 'private', 'cron', 'vault', 'auth') and c.relname not like 'fake\_%' loop
    execute format('select count(*) from %I.%I t where t::text ~ %L', r.nspname, r.relname, p_pattern) into n;
    if n > 0 then found := found || r.nspname || '.' || r.relname || ' '; end if;
  end loop;
  return found;
end;
$$;
select is(pg_temp.hits('9977[0-9]{14}'), '', 'no member ID is in any table (settings, audit log, counters, cron history)');
select is(pg_temp.hits('Fictional Newcomer|pinger|plainjoin|longname|existing_one|cap_a'), '', 'and no member name');
select ok(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                      where n.nspname in ('public', 'private') and p.proname like '%welcome%' and pg_get_functiondef(p.oid) ~* 'raise (notice|log|warning|info|debug)'),
  'no welcome function writes to the server log');
select ok(not exists (select 1 from private.fake_calls where method = 'POST' and (body ->> 'content') ~* 'null|undefined'), 'no message says null or undefined');
select is((select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname in ('public', 'private') and c.relkind = 'r' and c.relname ~* 'welcome|member_seen'), 0, 'there is no table of people');

select * from finish();
rollback;
