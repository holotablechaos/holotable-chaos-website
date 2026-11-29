-- Automatic Discord role sync, with a FAKE Discord API only (private.discord_request is replaced for this
-- transaction). Nothing here contacts Discord. Fictional IDs and a fictional token only.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create table private.fake_discord_calls (method text, path text, at timestamptz default clock_timestamp());
create table private.fake_discord_status (status integer);
alter table private.fake_discord_calls enable row level security;
alter table private.fake_discord_status enable row level security;
insert into private.fake_discord_status values (204);
create or replace function private.discord_request(p_method text, p_path text) returns integer
language plpgsql security definer set search_path = '' as $$
begin
  insert into private.fake_discord_calls (method, path) values (p_method, p_path);
  return (select status from private.fake_discord_status limit 1);
end;
$$;
create function pg_temp.state(p_user uuid) returns text language sql as $$
  select status from private.discord_role_state where user_id = p_user;
$$;
create function pg_temp.sign_in_again(p_user uuid) returns void language sql as $$
  update auth.identities set last_sign_in_at = clock_timestamp() where user_id = p_user and provider = 'discord';
$$;

-- ---------------- not set up: nothing is queued ----------------
select pg_temp.new_user('early@example.test', 'discord', true, '101010101010101010') as early_id \gset
select is(pg_temp.state(:'early_id'), null, 'before setup, connecting Discord queues nothing');
select is(private.discord_queue_tick(), 0, 'and the queue job does nothing');

update private.site_settings set discord_guild_id = '333333333333333333', discord_role_id = '444444444444444444';
select vault.create_secret('fictional-bot-token-value', 'discord_bot_token');

-- ---------------- connecting Discord queues one sync, without calling Discord ----------------
select pg_temp.new_user('a@example.test', 'discord', true, '111111111111111111') as a_id \gset
select is(pg_temp.state(:'a_id'), 'queued', 'signing up with Discord queues a role sync');
select is((select count(*)::int from private.fake_discord_calls), 0, 'without waiting on Discord');
select pg_temp.new_user('g@example.test', 'google', true) as g_id \gset
insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
values ('121212121212121212', :'g_id', '{"sub": "121212121212121212"}', 'discord', now(), now(), now());
select is(pg_temp.state(:'g_id'), 'queued', 'linking Discord to an existing account queues one too');
select is((select count(*)::int from private.discord_role_state where user_id = :'g_id'), 1, 'exactly one');
select pg_temp.new_user('plain@example.test', 'google', true) as plain_id \gset
update auth.identities set last_sign_in_at = clock_timestamp() where user_id = :'plain_id';
select is(pg_temp.state(:'plain_id'), null, 'non-Discord accounts are skipped');
select pg_temp.new_user('banned@example.test', 'google', true) as banned_id \gset
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');
insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
values ('131313131313131313', :'banned_id', '{"sub": "131313131313131313"}', 'discord', now(), now(), now());
select is(pg_temp.state(:'banned_id'), null, 'banned accounts are skipped');

set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.discord_role_status() ->> 'state', 'queued', 'the account page sees "queued"');
select ok(public.discord_role_status() ->> 'queued_at' is not null, 'with when it was queued');
reset role;

-- Signing in again within a day doesn't queue again.
select queued_at as first_queued from private.discord_role_state where user_id = :'a_id' \gset
select pg_temp.sign_in_again(:'a_id');
select is((select queued_at from private.discord_role_state where user_id = :'a_id'), :'first_queued'::timestamptz, 'signing in again the same day doesn''t repeat it');

-- ---------------- the queue job: done ----------------
select is(private.discord_queue_tick(), 2, 'the queue job handles both queued people');
select is((select count(*)::int from private.fake_discord_calls where path ~ '/members/111111111111111111/'), 1, 'one call for A');
select is(pg_temp.state(:'a_id'), 'done', 'A now has the role');
select is(private.discord_queue_tick(), 0, 'nobody is synced twice');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.discord_role_status() ->> 'state', 'done', 'the account page sees "done"');
reset role;

-- ---------------- not in the server, and errors ----------------
update private.discord_role_state set queued_at = now() - interval '25 hours' where user_id = :'a_id';
update private.fake_discord_status set status = 404;
select pg_temp.sign_in_again(:'a_id');
select is(pg_temp.state(:'a_id'), 'queued', 'a day later, signing in queues again');
select private.discord_queue_tick();
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.discord_role_status() ->> 'state', 'not_in_server', 'someone not in the server sees "not_in_server"');
reset role;
update private.discord_role_state set queued_at = now() - interval '25 hours' where user_id = :'a_id';
update private.fake_discord_status set status = 500;
select pg_temp.sign_in_again(:'a_id');
select private.discord_queue_tick();
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.discord_role_status() ->> 'state', 'error', 'a Discord error shows as "error"');
reset role;
-- Sync my role still works and updates the same status.
update private.fake_discord_status set status = 204;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(public.sync_my_discord_role() ->> 'result', 'done', 'Sync my role still works');
select is(public.discord_role_status() ->> 'state', 'done', 'and updates the status');
reset role;

-- ---------------- a failing Discord call never affects sign-in or linking ----------------
create or replace function private.discord_request(p_method text, p_path text) returns integer
language plpgsql security definer set search_path = '' as $$ begin raise exception 'fictional Discord outage'; end; $$;
select lives_ok($$select pg_temp.new_user('b@example.test', 'discord', true, '141414141414141414')$$, 'signing up with Discord works while Discord is failing');
select lives_ok('select private.discord_queue_tick()', 'the queue job survives the failure');
select is((select status from private.discord_role_state s join auth.users u on u.id = s.user_id where u.email = 'b@example.test'), 'error', 'and records it as an error');
create or replace function private.queue_discord_role_sync(p_user uuid) returns boolean
language plpgsql security definer set search_path = '' as $$ begin raise exception 'fictional queue failure'; end; $$;
select lives_ok($$select pg_temp.new_user('c@example.test', 'discord', true, '151515151515151515')$$, 'even if queueing itself fails, sign-up still works');
select lives_ok(format('select pg_temp.sign_in_again(%L)', :'a_id'), 'and so does signing in');

-- ---------------- privacy ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok('select public.discord_role_status()', '42501', null, 'signed-out visitors cannot read the status');
reset role;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok('select count(*) from private.discord_role_state', '42501', null, 'listeners cannot read the status table');
select throws_ok('select private.queue_discord_role_sync(auth.uid())', '42501', null, 'or call the queue directly');
select ok(public.discord_role_status()::text !~ 'fictional-bot-token|333333333333333333|444444444444444444|http_status|204|body', 'the status never includes the token, IDs or a Discord response');
select is((select array_agg(k order by k) from jsonb_object_keys(public.discord_role_status()) k),
  array['configured', 'has_discord', 'last_outcome', 'queued_at', 'state'], 'only the fields needed to show the state');
select is(public.export_my_data() -> 'discord_role_state' ->> 'status', 'done', 'Download my data includes the status');
select ok(public.export_my_data()::text !~ 'fictional-bot-token', 'but never the token');
select lives_ok('select public.delete_my_account()', 'A deletes their account');
reset role;
select is(pg_temp.state(:'a_id'), null, 'and their status is gone');
select ok(not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                       where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity), 'every table has row-level security');

select * from finish();
rollback;
