-- Admin delete for guest applications. Fictional data only; everything is rolled back.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.queued() returns integer language sql as $$ select count(*)::int from net.http_request_queue $$;

insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
select pg_temp.new_user('badmin@example.test', 'google', true) as badmin_id \gset
select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'google', true) as b_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin'), (:'badmin_id', 'admin');
insert into public.bans (user_id, reason) values (:'badmin_id', 'fictional ban');
select vault.create_secret('https://discord.com/api/webhooks/1/fictional-token', 'discord_admin_webhook_url');

-- Four applications, in different statuses, for different people (rows are inserted directly; the alert trigger is not under test here).
insert into private.guest_applications (user_id, name, topic, availability, link, admin_notes, status) values
  (:'a_id', 'Fictional Fran', 'Secret fictional topic', 'Fictional Saturdays', 'https://example.test/fran', 'Private fictional note', 'new'),
  (:'a_id', 'Fictional Fran', 'Old fictional topic', 'Fictional Saturdays', null, null, 'declined'),
  (:'b_id', 'Fictional Bo', 'Bo fictional topic', 'Fictional Sundays', null, null, 'recorded'),
  (:'b_id', 'Fictional Bo', 'Bo older topic', 'Fictional Sundays', null, null, 'withdrawn');
select id as app_new from private.guest_applications where status = 'new' \gset
select id as app_declined from private.guest_applications where status = 'declined' \gset
select id as app_recorded from private.guest_applications where status = 'recorded' \gset
select id as app_withdrawn from private.guest_applications where status = 'withdrawn' \gset
select pg_temp.queued() as q0 \gset

-- ---------------- refused ----------------
set local role anon;
select throws_ok(format($$select public.admin_delete_guest_application(%L)$$, :'app_new'), '42501', null, 'signed out: refused');
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_ok(format($$select public.admin_delete_guest_application(%L)$$, :'app_new'), '42501', null, 'the applicant cannot delete their own application');
select pg_temp.as_user(:'b_id');
select throws_ok(format($$select public.admin_delete_guest_application(%L)$$, :'app_new'), '42501', null, 'another listener cannot either');
select pg_temp.as_user(:'badmin_id');
select throws_ok(format($$select public.admin_delete_guest_application(%L)$$, :'app_new'), '42501', null, 'a banned admin cannot');
reset role;
select is((select count(*)::int from private.guest_applications), 4, 'nothing was deleted by any refused call');

-- ---------------- an admin deletes one row, whatever its status ----------------
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select is(public.admin_delete_guest_application(:'app_new'::uuid), 'OK', 'an admin deletes a new application and gets OK');
reset role;
select is((select count(*)::int from private.guest_applications), 3, 'exactly one row went');
select is((select count(*)::int from private.guest_applications where id = :'app_new'), 0, 'the right one');
set local role authenticated;
select pg_temp.as_user(:'owner_id');
select is(public.admin_delete_guest_application(:'app_recorded'::uuid), 'OK', 'the owner deletes a recorded application');
select is(public.admin_delete_guest_application(:'app_withdrawn'::uuid), 'OK', 'and a withdrawn one');
select throws_like(format($$select public.admin_delete_guest_application(%L)$$, :'app_new'), '%No application%', 'deleting it again says it is gone');
select throws_like($$select public.admin_delete_guest_application(null)$$, '%No application%', 'a null id deletes nothing');
select throws_like($$select public.admin_delete_guest_application('00000000-0000-0000-0000-000000000000')$$, '%No application%', 'an unknown id deletes nothing');
reset role;
select is((select array_agg(id) from private.guest_applications), array[:'app_declined'::uuid], 'only the declined one is left, untouched by the misses');
select is((select count(*)::int from public.user_roles where role = 'admin'), 2, 'nothing else changed');

-- ---------------- the audit holds no applicant content ----------------
select is((select count(*)::int from public.audit_log where action = 'guest_application_deleted'), 3, 'one audit entry per deletion');
select is((select details from public.audit_log where action = 'guest_application_deleted' and details ->> 'application_id' = :'app_new'),
  jsonb_build_object('application_id', :'app_new'::uuid, 'status', 'new'), 'it holds only the ID and the status');
select is((select actor_id from public.audit_log where action = 'guest_application_deleted' and details ->> 'application_id' = :'app_new'), :'admin_id'::uuid, 'and the admin');
select ok((select bool_and(target_id is null and created_at is not null) from public.audit_log where action = 'guest_application_deleted'), 'no applicant account is attached, and the time is kept');
select ok((select string_agg(l::text, ' ') from public.audit_log l where l.action = 'guest_application_deleted') !~ 'Fran|Bo fictional|Secret|Saturdays|Sundays|example.test|Private fictional', 'no name, topic, availability, link or note anywhere in the entries');
select is(pg_temp.queued(), :q0, 'no Discord alert was sent for the deletions');

-- ---------------- the rate limit: 30 an hour per admin ----------------
insert into private.guest_applications (user_id, name, topic, availability, status)
  select :'b_id', 'Fictional Bulk', 'Bulk topic', 'Bulk availability', 'declined' from generate_series(1, 40);
create temp table bulk_ids as select id, row_number() over (order by id) as n from private.guest_applications where name = 'Fictional Bulk';
grant select on bulk_ids to authenticated;
set local role authenticated;
select pg_temp.as_user(:'admin_id');
-- the admin already used 1; 29 more are allowed
select lives_ok($$select public.admin_delete_guest_application(id) from (select id from bulk_ids where n <= 29) s$$, 'an admin can delete up to 30 an hour');
select throws_like($$select public.admin_delete_guest_application((select id from bulk_ids where n = 30))$$, '%Too many changes%', 'the 31st is refused');
select pg_temp.as_user(:'owner_id');
select lives_ok($$select public.admin_delete_guest_application((select id from bulk_ids where n = 30))$$, 'the limit is per admin');
reset role;

-- ---------------- the rest of the system copes with the row gone ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select is((select count(*)::int from public.my_guest_applications() j where j ->> 'status' in ('new', 'contacted', 'scheduled')), 0, 'the applicant has no open application (the normal blank form)');
select throws_ok(format($$select public.update_guest_application(%L, '{}'::jsonb)$$, :'app_new'), '42501', null, 'editing the deleted application is refused cleanly, not a crash');
select throws_ok(format($$select public.withdraw_guest_application(%L)$$, :'app_new'), '42501', null, 'so is withdrawing it');
select lives_ok($$select public.export_my_data()$$, 'Download my data still works');
select ok(not (public.export_my_data() -> 'guest_applications') @> '[{"topic": "Secret fictional topic"}]'::jsonb, 'and no longer contains it');
reset role;
select lives_ok($$select private.guest_purge()$$, 'the daily purge still runs');
delete from auth.users where id = :'b_id';
select is((select count(*)::int from private.guest_applications where user_id = :'b_id'), 0, 'deleting an account removes what is left of its applications');
select is((select count(*)::int from private.guest_applications where id = :'app_declined'), 1, 'and only those');

select * from finish();
rollback;
