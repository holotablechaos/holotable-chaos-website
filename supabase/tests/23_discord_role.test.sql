-- Discord "Site Member" role plumbing, with a FAKE Discord API only: private.discord_request() is
-- replaced for this transaction by a function that records calls and returns canned statuses.
-- Nothing here contacts Discord. Fictional IDs and a fictional token only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
-- The fake Discord API.
create table private.fake_discord_calls (method text, path text, at timestamptz default clock_timestamp());
create table private.fake_discord_status (status integer);
insert into private.fake_discord_status values (204);
create or replace function private.discord_request(p_method text, p_path text) returns integer
language plpgsql security definer set search_path = '' as $$
begin
  insert into private.fake_discord_calls (method, path) values (p_method, p_path);
  return (select status from private.fake_discord_status limit 1);
end;
$$;
alter table private.fake_discord_calls enable row level security;
alter table private.fake_discord_status enable row level security;

insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('a@example.test', 'discord', true, '111111111111111111') as a_id \gset
select pg_temp.new_user('b@example.test', 'google', true) as b_id \gset
select pg_temp.new_user('banned@example.test', 'discord', true, '222222222222222222') as banned_id \gset
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table still has row-level security turned on');

-- ---------------- not set up: everything skips quietly ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok('select public.sync_my_discord_role()', '42501', null, 'signed-out visitors cannot sync a role');
select throws_ok('select public.discord_role_status()', '42501', null, 'or read the status');
reset role;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok('select count(*) from private.discord_role_syncs', '42501', null, 'listeners cannot read the sync log');
select throws_ok('select count(*) from private.site_settings', '42501', null, 'or the settings');
select is((public.discord_role_status() ->> 'configured')::boolean, false, 'before setup the account page is told it isn''t switched on');
select is(public.sync_my_discord_role() ->> 'result', 'not_set_up', 'Sync my role says it isn''t set up yet');
reset role;
select is(private.discord_resync_tick(), 0, 'the scheduled re-sync does nothing');
select is((select count(*)::int from private.fake_discord_calls), 0, 'and no request is ever made');

-- Half set up (IDs but no token) is still "not set up".
update private.site_settings set discord_guild_id = '333333333333333333', discord_role_id = '444444444444444444';
select is(private.discord_configured(), false, 'IDs without a token are not enough');
select throws_ok($$update private.site_settings set discord_guild_id = 'not-an-id'$$, '23514', null, 'IDs must be Discord snowflakes');

-- ---------------- set up (fictional token in Vault) ----------------
select vault.create_secret('fictional-bot-token-value', 'discord_bot_token');
select is(private.discord_configured(), true, 'with the token and both IDs it is switched on');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((public.discord_role_status() ->> 'has_discord')::boolean, true, 'A has Discord connected');
select is(public.sync_my_discord_role() ->> 'result', 'done', 'Sync my role adds the role');
reset role;
select is((select method || ' ' || path from private.fake_discord_calls order by at desc limit 1),
  'PUT /guilds/333333333333333333/members/111111111111111111/roles/444444444444444444', 'with the right Discord call');
update private.fake_discord_status set status = 404;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.sync_my_discord_role() ->> 'result', 'not_in_server', 'a person who isn''t in the server is told so');
reset role;
update private.fake_discord_status set status = 500;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.sync_my_discord_role() ->> 'result', 'error', 'a Discord error is reported as an error');
select pg_temp.as_user(:'b_id');
select is(public.sync_my_discord_role() ->> 'result', 'no_discord', 'someone without Discord is told to connect it');
select pg_temp.as_user(:'banned_id');
select throws_ok('select public.sync_my_discord_role()', '42501', null, 'a banned listener cannot sync');
reset role;
-- Rate limit: 5 an hour (A has used 3).
set local role authenticated;
select pg_temp.as_user(:'a_id');
select lives_ok('select public.sync_my_discord_role()', 'a fourth sync');
select lives_ok('select public.sync_my_discord_role()', 'a fifth sync');
select throws_like('select public.sync_my_discord_role()', '%Too many changes%', 'the sixth in an hour is rate limited');
reset role;

-- ---------------- the token never leaks ----------------
select ok(not exists (select 1 from private.discord_role_syncs where row_to_json(discord_role_syncs)::text ~ 'fictional-bot-token'), 'the sync log never holds the token');
select ok(not exists (select 1 from private.fake_discord_calls where path ~ 'fictional-bot-token'), 'the token is never part of a path');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select ok(public.discord_role_status()::text !~ 'fictional-bot-token|333333333333333333|444444444444444444', 'status responses never include the token or IDs');
select ok(public.export_my_data()::text !~ 'fictional-bot-token', 'neither does Download my data');
reset role;

-- ---------------- disconnecting, deleting and the scheduled re-sync ----------------
update private.fake_discord_status set status = 204;
delete from private.fake_discord_calls;
delete from auth.identities where user_id = :'a_id' and provider = 'discord';
select is((select method || ' ' || path from private.fake_discord_calls order by at desc limit 1),
  'DELETE /guilds/333333333333333333/members/111111111111111111/roles/444444444444444444', 'disconnecting Discord removes the role');
select pg_temp.new_user('c@example.test', 'discord', true, '555555555555555555') as c_id \gset
select pg_temp.new_user('d@example.test', 'discord', true, '666666666666666666') as d_id \gset
delete from private.fake_discord_calls;
set local role authenticated;
select pg_temp.as_user(:'c_id');
select lives_ok('select public.delete_my_account()', 'C deletes their account');
reset role;
select is((select method || ' ' || path from private.fake_discord_calls order by at desc limit 1),
  'DELETE /guilds/333333333333333333/members/555555555555555555/roles/444444444444444444', 'account deletion removes the role first');
delete from private.fake_discord_calls;
select is(private.discord_resync_tick(), 1, 'the scheduled re-sync adds the role for people not synced recently (D), skipping the banned');
select is(private.discord_resync_tick(), 0, 'and nobody twice in a day');
update private.fake_discord_status set status = 0;
select pg_temp.new_user('e@example.test', 'discord', true, '777777777777777777') as e_id \gset
set local role authenticated;
select pg_temp.as_user(:'e_id');
select is(public.sync_my_discord_role() ->> 'result', 'error', 'if Discord can''t be reached, the result is an error and nothing breaks');
select lives_ok('select public.delete_my_account()', 'and account deletion still works');
reset role;

select * from finish();
rollback;
