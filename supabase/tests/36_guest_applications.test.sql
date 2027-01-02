-- "Be a guest on the show" applications. Fictional data only; everything is rolled back, so no alert is really sent.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.queued() returns integer language sql as $$ select count(*)::int from net.http_request_queue $$;
-- A filled-in application, with optional overrides.
create function pg_temp.app(p_over jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('name', 'Fictional Fran', 'in_game_name', 'FranFiction', 'topic', 'Fictional fleet talk',
    'background', 'Played for a fictional six years', 'availability', 'Weekends, fictional time zone', 'recording_setup', 'mic_quiet_room',
    'link', 'https://example.test/fran', 'extra', 'Nothing else') || p_over;
$$;
-- Check the text (as the page does), then save.
create function pg_temp.ck(p jsonb) returns jsonb language sql as $$
  select public.check_text('guest_application',
    array(select p ->> k from unnest(array['topic', 'background', 'availability', 'extra']) k where p ->> k is not null),
    array(select p ->> k from unnest(array['name', 'in_game_name']) k where p ->> k is not null));
$$;

insert into private.blocked_terms (term, match_type, category) values ('grobble', 'word', 'profanity');
insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'google', true) as b_id \gset
select pg_temp.new_user('c@example.test', 'google', true) as c_id \gset
select pg_temp.new_user('d@example.test', 'google', true) as d_id \gset
select pg_temp.new_user('banned@example.test', 'google', true) as banned_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');
select vault.create_secret('https://discord.com/api/webhooks/1/fictional-token', 'discord_admin_webhook_url');

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table has row-level security turned on');
select is((select count(*)::int from cron.job where jobname = 'guest-purge'), 1, 'the daily purge is scheduled');

-- ---------------- signed out, and no direct table access ----------------
set local role anon;
select throws_ok($$select public.submit_guest_application('{}'::jsonb)$$, '42501', null, 'signed out: cannot apply');
select throws_ok('select public.my_guest_applications()', '42501', null, 'cannot list');
select throws_ok('select public.admin_guest_applications()', '42501', null, 'cannot use the admin list');
select throws_ok('select count(*) from private.guest_applications', '42501', null, 'cannot read the table');
reset role;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok('select count(*) from private.guest_applications', '42501', null, 'a listener cannot read the table directly');
select throws_ok($$insert into private.guest_applications (user_id, name, topic, availability) values (auth.uid(), 'x', 'y', 'z')$$, '42501', null, 'or write to it');

-- ---------------- saving ----------------
select throws_like($$select public.submit_guest_application(pg_temp.app())$$, '%try saving again%', 'text that was never checked is refused');
select is(pg_temp.ck(pg_temp.app()) ->> 'ok', 'true', 'the text check passes');
select throws_like($$select public.submit_guest_application(pg_temp.app('{"name": ""}'))$$, '%required fields%', 'the name is required');
select throws_like($$select public.submit_guest_application(pg_temp.app('{"topic": "  "}'))$$, '%required fields%', 'so is the topic');
select throws_like($$select public.submit_guest_application(pg_temp.app('{"availability": ""}'))$$, '%required fields%', 'and availability');
select throws_like($$select public.submit_guest_application(pg_temp.app('{"link": "http://example.test/x"}'))$$, '%https://%', 'a link must be https');
select throws_like($$select public.submit_guest_application(pg_temp.app('{"link": "javascript:alert(1)"}'))$$, '%https://%', 'a script link is refused');
select throws_like($$select public.submit_guest_application(pg_temp.app('{"link": "https://example.test/a b"}'))$$, '%https://%', 'a link with spaces is refused');
select throws_like($$select public.submit_guest_application(pg_temp.app('{"recording_setup": "studio"}'))$$, '%recording setups%', 'the setup must be one of the choices');
select throws_like(format($$select public.submit_guest_application(pg_temp.app(jsonb_build_object('topic', %L)))$$, repeat('t', 1001)), '%too long%', 'over 1000 characters is refused');
select is(pg_temp.ck(pg_temp.app('{"topic": "a grobble topic"}')) ->> 'ok', 'false', 'the filter refuses blocked words');
select throws_like($$select public.submit_guest_application(pg_temp.app('{"topic": "a grobble topic"}'))$$, '%try saving again%', 'and the refused text cannot be saved');
select is(public.submit_guest_application(pg_temp.app()) ->> 'status', 'new', 'a checked application is saved as new');
select is(pg_temp.ck(pg_temp.app()) ->> 'ok', 'true', 'checking again');
select throws_like($$select public.submit_guest_application(pg_temp.app())$$, '%already have an open%', 'one open application per account');
select is((select count(*)::int from public.my_guest_applications()), 1, 'the listener sees their application');
select ok(not ((select public.my_guest_applications() limit 1) ? 'admin_notes') and not ((select public.my_guest_applications() limit 1) ? 'user_id'), 'without admin notes or the account ID');
reset role;
select is((select count(*)::int from private.guest_applications where user_id = :'a_id'), 1, 'one row');
select id as app_a from private.guest_applications where user_id = :'a_id' \gset
select is((select link from private.guest_applications where user_id = :'a_id'), 'https://example.test/fran', 'with the link');

-- The alert: name and topic only, no contact details.
select is(pg_temp.queued(), 1, 'one admin alert is queued');
select ok((select convert_from(body, 'utf8') from net.http_request_queue limit 1) like '%New guest application from Fictional Fran about: Fictional fleet talk%', 'it names the applicant and the topic');
select ok((select convert_from(body, 'utf8') from net.http_request_queue limit 1) !~ 'example.test|six years|Weekends|FranFiction|mic_quiet', 'and nothing else from the application');
select ok((select convert_from(body, 'utf8')::jsonb -> 'allowed_mentions' -> 'parse' from net.http_request_queue limit 1) = '[]'::jsonb, 'and pings no one');

-- ---------------- other people, banned accounts ----------------
set local role authenticated;
select pg_temp.as_user(:'b_id');
select is((select count(*)::int from public.my_guest_applications()), 0, 'another listener sees nothing');
select throws_ok(format($$select public.update_guest_application(%L, pg_temp.app())$$, :'app_a'), '42501', null, 'and cannot edit it');
select throws_ok(format($$select public.withdraw_guest_application(%L)$$, :'app_a'), '42501', null, 'or withdraw it');
select pg_temp.as_user(:'banned_id');
select throws_ok($$select public.check_text('guest_application', array['x'], '{}')$$, '42501', null, 'a banned account cannot check text');
select throws_ok($$select public.submit_guest_application(pg_temp.app())$$, '42501', null, 'and cannot apply');
select pg_temp.as_user(:'a_id');

-- ---------------- editing is only possible while "new" ----------------
select is(pg_temp.ck(pg_temp.app('{"topic": "A different fictional topic"}')) ->> 'ok', 'true', 'the changed text passes the check');
select is(public.update_guest_application(:'app_a'::uuid, pg_temp.app('{"topic": "A different fictional topic"}')) ->> 'topic',
  'A different fictional topic', 'while it is new, the listener edits it');
select throws_like(format($$select public.update_guest_application(%L, pg_temp.app('{"topic": "Another unchecked topic"}'))$$, :'app_a'), '%try saving again%', 'changed text needs a fresh check');
reset role;
select is((select topic from private.guest_applications where user_id = :'a_id'), 'A different fictional topic', 'the edit was saved');
select is((select extra from private.guest_applications where user_id = :'a_id'), 'Nothing else', 'and nothing else changed');

-- ---------------- the admin ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok('select public.admin_guest_applications()', '42501', null, 'a listener cannot use the admin list');
select throws_ok(format($$select public.admin_set_guest_status(%L, 'contacted')$$, :'app_a'), '42501', null, 'or change a status');
select throws_ok(format($$select public.admin_set_guest_notes(%L, 'x')$$, :'app_a'), '42501', null, 'or write notes');
select pg_temp.as_user(:'owner_id');
select is((select count(*)::int from public.admin_guest_applications()), 1, 'the owner can list them');
select pg_temp.as_user(:'admin_id');
select is((select count(*)::int from public.admin_guest_applications('open')), 1, 'an admin lists open applications');
select is((select (public.admin_content_counts() ->> 'guests_new')::int), 1, 'and the count of new ones');
select lives_ok(format($$select public.admin_set_guest_notes(%L, 'A private fictional note')$$, :'app_a'), 'an admin writes a private note');
select is((select j ->> 'admin_notes' from public.admin_guest_applications() j), 'A private fictional note', 'and sees it');
select ok((select j -> 'author' is not null and j ? 'link' and j ? 'background' from public.admin_guest_applications() j), 'with the application''s fields');
select lives_ok(format($$select public.admin_set_guest_status(%L, 'contacted')$$, :'app_a'), 'an admin sets the status');
select throws_like(format($$select public.admin_set_guest_status(%L, 'bogus')$$, :'app_a'), '%Unknown status%', 'unknown statuses are refused');
select is((select (public.admin_content_counts() ->> 'guests_new')::int), 0, 'the new count drops');
select pg_temp.as_user(:'a_id');
select is((select j ->> 'status' from public.my_guest_applications() j), 'contacted', 'the listener sees the new status');
select throws_like(format($$select public.update_guest_application(%L, pg_temp.app())$$, :'app_a'), '%can no longer be changed%', 'once contacted it cannot be edited');
reset role;
select is((select count(*)::int from public.audit_log where action = 'guest_status_changed' and target_id = :'a_id'), 1, 'the status change is audited');
select is((select count(*)::int from public.audit_log where action = 'guest_notes_changed' and target_id = :'a_id'), 1, 'so are notes');
select ok(not exists (select 1 from public.audit_log where details::text like '%private fictional note%'), 'without the note''s text');

-- ---------------- withdrawing ----------------
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select public.admin_set_guest_status(:'app_a', 'scheduled');
select pg_temp.as_user(:'a_id');
select is(public.withdraw_guest_application(:'app_a'::uuid) ->> 'status', 'withdrawn', 'it can be withdrawn while scheduled');
select throws_like(format($$select public.withdraw_guest_application(%L)$$, :'app_a'), '%can no longer be withdrawn%', 'and not twice');
reset role;
-- recorded applications cannot be withdrawn
insert into private.guest_applications (user_id, name, topic, availability, status) values (:'d_id', 'Fictional Dee', 'Fictional topic', 'Anytime', 'recorded');
select id as app_d from private.guest_applications where user_id = :'d_id' \gset
set local role authenticated;
select pg_temp.as_user(:'d_id');
select throws_like(format($$select public.withdraw_guest_application(%L)$$, :'app_d'), '%can no longer be withdrawn%', 'a recorded application cannot be withdrawn');
select pg_temp.as_user(:'a_id');
select is(pg_temp.ck(pg_temp.app()) ->> 'ok', 'true', 'after withdrawing, the listener can apply again');
select is(public.submit_guest_application(pg_temp.app()) ->> 'status', 'new', 'and does');
reset role;

-- ---------------- the rate limit: 3 submissions a day ----------------
set local role authenticated;
select pg_temp.as_user(:'c_id');
select pg_temp.ck(pg_temp.app());
select public.submit_guest_application(pg_temp.app());
select public.withdraw_guest_application((select (j ->> 'id')::uuid from public.my_guest_applications() j where j ->> 'status' = 'new'));
select pg_temp.ck(pg_temp.app());
select public.submit_guest_application(pg_temp.app());
select public.withdraw_guest_application((select (j ->> 'id')::uuid from public.my_guest_applications() j where j ->> 'status' = 'new'));
select pg_temp.ck(pg_temp.app());
select public.submit_guest_application(pg_temp.app());
select public.withdraw_guest_application((select (j ->> 'id')::uuid from public.my_guest_applications() j where j ->> 'status' = 'new'));
select pg_temp.ck(pg_temp.app());
select throws_ok($$select public.submit_guest_application(pg_temp.app())$$, 'P0001', null, 'a fourth submission in a day is refused');
reset role;

-- ---------------- the 12-month clean-up ----------------
insert into private.guest_applications (user_id, name, topic, availability, status, status_changed_at) values
  (:'b_id', 'Old declined', 'T', 'A', 'declined', now() - interval '13 months'),
  (:'owner_id', 'Old recorded', 'T', 'A', 'recorded', now() - interval '13 months');
update private.guest_applications set status_changed_at = now() - interval '13 months' where user_id = :'c_id' and status = 'withdrawn';
update private.guest_applications set status_changed_at = now() - interval '11 months' where user_id = :'a_id' and status = 'withdrawn';
select is(private.guest_purge(), 4, 'the purge removes declined and withdrawn applications older than 12 months');
select is((select count(*)::int from private.guest_applications where user_id = :'a_id'), 2, 'but not a younger withdrawn one, nor an open one');
select is((select count(*)::int from private.guest_applications where name = 'Old recorded'), 1, 'and never a recorded one');

-- ---------------- download, export, deletion ----------------
select is((select count(*)::int from private.guest_applications where user_id = :'a_id'), 2, 'A has two rows');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is(jsonb_array_length(public.export_my_data() -> 'guest_applications'), 2, 'Download my data includes the applications');
select ok(not (public.export_my_data()::text like '%private fictional note%') and not (public.export_my_data() -> 'guest_applications' -> 0 ? 'admin_notes'), 'without the admin notes');
select ok(not (public.export_my_data() -> 'guest_applications' -> 0 ? 'user_id'), 'or the account ID');
select pg_temp.as_user(:'owner_id');
select ok(public.admin_export_everything() -> 'guest_applications' is not null and public.admin_export_everything()::text like '%private fictional note%', 'Export everything includes them, with the notes');
select pg_temp.as_user(:'d_id');
select public.delete_my_account();
reset role;
select is((select count(*)::int from private.guest_applications where user_id = :'d_id'), 0, 'deleting an account deletes its applications');

-- No "null" or "undefined" text in what a listener is shown.
select ok(not exists (select 1 from private.guest_applications g where private.guest_view(g)::text ~* '"null"|undefined'), 'no null or undefined text in the listener''s view');

select * from finish();
rollback;
