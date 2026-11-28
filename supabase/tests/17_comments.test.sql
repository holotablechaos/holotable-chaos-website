-- Episode comments: one level of replies, likes, reports, moderation and account deletion.
-- Fictional data only; everything is rolled back, so no alert is sent.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir _helpers.psql
\ir _direct_text_writes.psql

create function pg_temp.as_user(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.queued() returns integer language sql as $$ select count(*)::int from net.http_request_queue $$;

insert into private.blocked_terms (term, match_type, category) values ('grobble', 'word', 'profanity');
insert into private.owner_claim (email) values ('owner@example.test');
select pg_temp.new_user('owner@example.test', 'google', true) as owner_id \gset
select pg_temp.new_user('admin@example.test', 'google', true) as admin_id \gset
select pg_temp.new_user('a@example.test', 'google', true) as a_id \gset
select pg_temp.new_user('b@example.test', 'discord', true) as b_id \gset
select pg_temp.new_user('c@example.test', 'google', true) as c_id \gset
select pg_temp.new_user('banned@example.test', 'google', true) as banned_id \gset
insert into public.user_roles (user_id, role) values (:'admin_id', 'admin');
insert into public.profiles (id, display_name) values (:'a_id', 'Fictional Ana'), (:'b_id', 'Fictional Ben'), (:'c_id', 'Fictional Cy');
insert into public.bans (user_id, reason) values (:'banned_id', 'fictional ban');
select vault.create_secret('https://discord.com/api/webhooks/1/fictional-token', 'discord_admin_webhook_url');

select is(
  (select array_agg(c.relname::text order by c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'private') and c.relkind = 'r' and not c.relrowsecurity),
  null, 'every table still has row-level security turned on');

-- ---------------- posting ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select lives_ok($$insert into public.comments (episode, user_id, body, created_at, hidden_at, edited_at)
                  values (23, auth.uid(), '  A fictional first comment  ', '2001-01-01', now(), now())$$, 'A posts a comment');
select id as top1 from public.comments where body = 'A fictional first comment' \gset
select throws_ok(format($$insert into public.comments (episode, user_id, body) values (23, %L, 'As B')$$, :'b_id'), '42501', null, 'A cannot post as B');
select throws_like($$insert into public.comments (episode, user_id, body) values (23, auth.uid(), 'a grobble comment')$$, '%isn''t allowed%', 'comments are filtered');
select throws_ok($$insert into public.comments (episode, user_id, body) values (23, auth.uid(), '   ')$$, '23514', null, 'empty comments are refused');
select throws_ok(format($$insert into public.comments (episode, user_id, body) values (23, auth.uid(), %L)$$, repeat('x', 1001)), '22001', null, 'comments over 1000 characters are refused');
select lives_ok(format($$insert into public.comments (episode, user_id, body) values (23, auth.uid(), %L)$$, repeat('y', 1000)), 'a 1000-character comment fits');
reset role;
select ok((select created_at > now() - interval '1 minute' and hidden_at is null and edited_at is null from public.comments where id = :'top1'),
  'the database sets the date and ignores hidden/edited from the client');

-- ---------------- replies: one level only ----------------
set local role authenticated;
select pg_temp.as_user(:'b_id');
select lives_ok(format($$insert into public.comments (episode, user_id, parent_id, body, reply_to_user) values (1, auth.uid(), %L, 'A fictional reply', %L)$$, :'top1', :'a_id'),
  'B replies to A''s comment');
select id as reply1 from public.comments where body = 'A fictional reply' \gset
reset role;
select is((select episode from public.comments where id = :'reply1'), 23, 'a reply always belongs to its parent''s episode');
select is((select reply_to_user from public.comments where id = :'reply1'), :'a_id'::uuid, '"replying to" can name someone in the thread');
set local role authenticated;
select pg_temp.as_user(:'c_id');
select throws_like(format($$insert into public.comments (episode, user_id, parent_id, body) values (23, auth.uid(), %L, 'Reply to a reply')$$, :'reply1'),
  '%one level deep%', 'a reply to a reply is refused by the database');
select lives_ok(format($$insert into public.comments (episode, user_id, parent_id, body, reply_to_user) values (23, auth.uid(), %L, 'C answers B in the thread', %L)$$, :'top1', :'b_id'),
  'C can answer B in the same thread, as a reply to the top-level comment');
select lives_ok(format($$insert into public.comments (episode, user_id, parent_id, body, reply_to_user) values (23, auth.uid(), %L, 'Naming an outsider', %L)$$, :'top1', :'owner_id'),
  'naming someone who is not in the thread is accepted');
reset role;
select is((select reply_to_user from public.comments where body = 'Naming an outsider'), null, 'but the name is dropped');
set local role authenticated;
select pg_temp.as_user(:'b_id');
select throws_ok(format($$update public.comments set parent_id = null where id = %L$$, :'reply1'), '42501', null,
  'listeners can only change the text of a comment (no other column)');
select throws_ok(format($$update public.comments set episode = 5 where id = %L$$, :'reply1'), '42501', null, 'not even its episode');
reset role;
select is((select parent_id from public.comments where id = :'reply1'), :'top1'::uuid, 'a listener cannot move a reply out of its thread');
select is((select episode from public.comments where id = :'reply1'), 23, 'or to another episode');

-- ---------------- reading, signed out and signed in ----------------
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select throws_ok('select count(*) from public.comments', '42501', null, 'signed-out visitors cannot read the comments table directly');
select throws_ok('select count(*) from public.comment_likes', '42501', null, 'or the likes table');
select throws_ok('select count(*) from public.comment_reports', '42501', null, 'or the reports table');
select throws_ok($$insert into public.comments (episode, user_id, body) values (23, null, 'anon')$$, '42501', null, 'signed-out visitors cannot post');
select is(jsonb_array_length(public.episode_comments(23) -> 'comments'), 2, 'but they can read comments through the read function');
select is((public.episode_comments(23) -> 'comments' -> 0 ->> 'body'), 'A fictional first comment', 'oldest first');
select is((public.episode_comments(23) -> 'comments' -> 0 -> 'author' ->> 'name'), 'Fictional Ana', 'with the author''s display name');
select is((public.episode_comments(23) -> 'comments' -> 0 ->> 'reply_count')::int, 3, 'and the reply count');
select is(jsonb_array_length(public.episode_comments(23) -> 'comments' -> 0 -> 'replies'), 3, 'and the first replies');
select is((public.episode_comments(23) -> 'comments' -> 0 -> 'replies' -> 0 ->> 'reply_to'), 'Fictional Ana', '"replying to" shows a name');
select is((public.episode_comments(23) -> 'comments' -> 0 -> 'replies' -> 0 ->> 'replyable')::boolean, false, 'replies cannot be replied to');
select is((public.episode_comments(23) -> 'comments' -> 0 ->> 'replyable')::boolean, true, 'top-level comments can');
select is((public.episode_comments(23) -> 'comments' -> 0 ->> 'mine')::boolean, false, 'nothing is "mine" when signed out');
select ok(public.episode_comments_snapshot() ? '23', 'the static snapshot covers episodes with comments');
select throws_ok('select public.admin_comments()', '42501', null, 'signed-out visitors cannot use the admin list');
select throws_ok('select public.admin_comment_reports()', '42501', null, 'or the report queue');
reset role;

-- Paging: 45 more top-level comments (maintenance inserts, so no rate limit), in a known order.
insert into public.comments (episode, user_id, body, created_at)
  select 7, :'c_id', 'Fictional page comment ' || n, now() - interval '1 day' + n * interval '1 minute' from generate_series(1, 45) n;
select is(jsonb_array_length(public.episode_comments(7) -> 'comments'), 20, 'the first page has the latest 20 top-level comments');
select is((public.episode_comments(7) -> 'comments' -> 19 ->> 'body'), 'Fictional page comment 45', 'with the newest at the bottom');
select is((public.episode_comments(7) -> 'comments' -> 0 ->> 'body'), 'Fictional page comment 26', 'and the oldest of the page at the top');
select is((public.episode_comments(7) ->> 'has_older')::boolean, true, 'and says there are older ones');
select (c ->> 'created_at') as cur_created, (c ->> 'id') as cur_id from (select public.episode_comments(7) -> 'comments' -> 0 as c) x \gset
select is((public.episode_comments(7, :'cur_created', :'cur_id') -> 'comments' -> 19 ->> 'body'), 'Fictional page comment 25', 'the cursor loads the 20 before them');
select is((public.episode_comments(7, :'cur_created', :'cur_id') -> 'comments' -> 0 ->> 'body'), 'Fictional page comment 6', 'down to comment 6');
select (c ->> 'created_at') as cur2_created, (c ->> 'id') as cur2_id from (select public.episode_comments(7, :'cur_created', :'cur_id') -> 'comments' -> 0 as c) x \gset
select is(jsonb_array_length(public.episode_comments(7, :'cur2_created', :'cur2_id') -> 'comments'), 5, 'the last page has the remaining 5');
select is((public.episode_comments(7, :'cur2_created', :'cur2_id') ->> 'has_older')::boolean, false, 'and no more after that');
select is(jsonb_array_length(public.episode_comments(7, null, null, 500) -> 'comments'), 50 - 5, 'a page never exceeds 50 (45 exist)');
-- Replies are capped per thread, with a cursor for more.
insert into public.comments (episode, user_id, parent_id, body, created_at)
  select 7, :'a_id', c.id, 'Fictional reply ' || n, now() - interval '1 hour' + n * interval '1 second'
    from public.comments c, generate_series(1, 12) n where c.body = 'Fictional page comment 45';
select is((public.episode_comments(7) -> 'comments' -> 19 ->> 'reply_count')::int, 12, 'reply counts are shown');
select is(jsonb_array_length(public.episode_comments(7) -> 'comments' -> 19 -> 'replies'), 3, 'only the first 3 replies load with the page');
select is((public.episode_comments(7) -> 'comments' -> 19 ->> 'has_more')::boolean, true, 'with a note that there are more');
select (c ->> 'id') as thread, (c -> 'replies' -> 2 ->> 'created_at') as r_created, (c -> 'replies' -> 2 ->> 'id') as r_id
  from (select public.episode_comments(7) -> 'comments' -> 19 as c) x \gset
select is((public.comment_replies(:'thread', :'r_created', :'r_id') -> 'replies' -> 0 ->> 'body'), 'Fictional reply 4', 'Show more replies continues in order');
select is(jsonb_array_length(public.comment_replies(:'thread', :'r_created', :'r_id') -> 'replies'), 9, 'and loads the rest');
select is((public.comment_replies(:'thread', :'r_created', :'r_id') ->> 'has_more')::boolean, false, 'with none left');
-- A new reply on an old thread stays in that thread and doesn't bump it.
insert into public.comments (episode, user_id, parent_id, body)
  select 7, :'b_id', c.id, 'A late fictional reply' from public.comments c where c.body = 'Fictional page comment 26';
select is((public.episode_comments(7) -> 'comments' -> 19 ->> 'body'), 'Fictional page comment 45', 'a new reply does not move its thread to the bottom');
select is((public.episode_comments(7) -> 'comments' -> 0 ->> 'reply_count')::int, 1, 'it stays under its parent');
select ok(exists (select 1 from pg_indexes where indexname = 'comments_top_level'), 'an index supports the top-level order');
select ok(exists (select 1 from pg_indexes where indexname = 'comments_replies'), 'an index supports the reply order');

-- ---------------- editing ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select lives_ok(format($$update public.comments set body = '  An edited fictional comment ' where id = %L$$, :'top1'), 'A edits their comment');
reset role;
select is((select body from public.comments where id = :'top1'), 'An edited fictional comment', 'the edit is saved and trimmed');
select ok((select edited_at is not null from public.comments where id = :'top1'), 'and marked as edited');
select is((public.comment_item(:'top1') ->> 'edited')::boolean, true, 'readers see the "edited" marker');
set local role authenticated;
select pg_temp.as_user(:'b_id');
update public.comments set body = 'B was here' where id = :'top1';
select throws_like(format($$update public.comments set body = 'grobble' where id = %L$$, :'reply1'), '%isn''t allowed%', 'edits are filtered');
select throws_ok(format('delete from public.comments where id = %L', :'reply1'), '42501', null, 'authors cannot delete comments');
reset role;
select is((select body from public.comments where id = :'top1'), 'An edited fictional comment', 'B could not edit A''s comment');

-- ---------------- likes ----------------
set local role authenticated;
select pg_temp.as_user(:'b_id');
select lives_ok(format($$insert into public.comment_likes (comment_id, user_id) values (%L, auth.uid())$$, :'top1'), 'B likes A''s comment');
select throws_ok(format($$insert into public.comment_likes (comment_id, user_id) values (%L, auth.uid())$$, :'top1'), '23505', null, 'one like per person');
select throws_like(format($$insert into public.comment_likes (comment_id, user_id) values (%L, auth.uid())$$, :'reply1'), '%own comment%', 'you cannot like your own comment');
select throws_ok(format($$insert into public.comment_likes (comment_id, user_id) values (%L, %L)$$, :'reply1', :'c_id'), '42501', null, 'B cannot like as C');
select is((public.comment_item(:'top1') ->> 'liked')::boolean, true, 'B sees their like');
select pg_temp.as_user(:'c_id');
select lives_ok(format($$insert into public.comment_likes (comment_id, user_id) values (%L, auth.uid())$$, :'reply1'), 'C likes a reply');
select is((public.comment_item(:'top1') ->> 'likes')::int, 1, 'like counts are shown');
select is((select count(*)::int from public.comment_likes), 1, 'C sees only their own like rows');
select pg_temp.as_user(:'b_id');
select lives_ok(format('delete from public.comment_likes where comment_id = %L', :'top1'), 'B removes their like');
select lives_ok(format('delete from public.comment_likes where comment_id = %L', :'reply1'), 'deleting someone else''s like does nothing');
reset role;
select is((select count(*)::int from public.comment_likes), 1, 'C''s like is still there');

-- ---------------- reports ----------------
set local role authenticated;
select pg_temp.as_user(:'c_id');
select lives_ok(format($$insert into public.comment_reports (comment_id, reporter_id, reason, status) values (%L, auth.uid(), '  A fictional reason  ', 'dismissed')$$, :'top1'),
  'C reports A''s comment with a reason');
select throws_ok(format($$insert into public.comment_reports (comment_id, reporter_id) values (%L, auth.uid())$$, :'top1'), '23505', null, 'one report per person per comment');
select throws_like(format($$insert into public.comment_reports (comment_id, reporter_id) values (%L, auth.uid())$$, (select id from public.comments where body = 'C answers B in the thread')),
  '%own comment%', 'you cannot report your own comment');
select throws_ok(format($$insert into public.comment_reports (comment_id, reporter_id, reason) values (%L, auth.uid(), %L)$$, :'reply1', repeat('r', 301)),
  '23514', null, 'reasons are capped at 300 characters');
select lives_ok(format($$insert into public.comment_reports (comment_id, reporter_id) values (%L, auth.uid())$$, :'reply1'), 'a reason is optional');
select throws_ok($$update public.comment_reports set status = 'dismissed'$$, '42501', null, 'reporters cannot change reports');
select is((public.comment_item(:'top1') ->> 'reported')::boolean, true, 'the reporter sees that they reported it');
select pg_temp.as_user(:'b_id');
select is((select count(*)::int from public.comment_reports), 0, 'other listeners cannot see reports');
reset role;
select is((select status from public.comment_reports where comment_id = :'top1'), 'open', 'new reports are always open');
select is((select reason from public.comment_reports where comment_id = :'top1'), 'A fictional reason', 'reasons are trimmed');
select is(pg_temp.queued(), 2, 'each report queues an admin alert');
select ok((select bool_and(convert_from(body, 'utf8') like '%New comment report from Fictional Cy%') from net.http_request_queue), 'naming the type and the reporter');
select ok((select bool_and(convert_from(body, 'utf8') !~ 'fictional comment|fictional reply|fictional reason') from net.http_request_queue), 'never the text');

-- ---------------- banned listener ----------------
set local role authenticated;
select pg_temp.as_user(:'banned_id');
select throws_ok($$insert into public.comments (episode, user_id, body) values (23, auth.uid(), 'Banned words')$$, '42501', null, 'a banned listener cannot post');
select throws_ok(format($$insert into public.comment_likes (comment_id, user_id) values (%L, auth.uid())$$, :'top1'), '42501', null, 'or like');
select throws_ok(format($$insert into public.comment_reports (comment_id, reporter_id) values (%L, auth.uid())$$, :'top1'), '42501', null, 'or report');
select is(jsonb_array_length(public.episode_comments(23) -> 'comments'), 2, 'but can still read');
reset role;

-- ---------------- admin moderation ----------------
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_like('select public.admin_comments()', '%Only admins%', 'listeners cannot use the admin comment list');
select throws_like('select public.admin_comment_reports()', '%Only admins%', 'or the report queue');
select throws_like(format('select public.admin_hide_comment(%L, true)', :'reply1'), '%Only admins%', 'or hide comments');
select throws_like(format('select public.admin_delete_comment(%L)', :'reply1'), '%Only admins%', 'or delete them');
select pg_temp.as_user(:'admin_id');
select is((select count(*)::int from public.admin_comment_reports('open')), 2, 'admins see the open reports');
select is((select r -> 'comment' ->> 'body' from public.admin_comment_reports('open') r where r ->> 'reason' = 'A fictional reason'), 'An edited fictional comment', 'with the comment text');
select is((select r -> 'reporter' ->> 'name' from public.admin_comment_reports('open') r where r ->> 'reason' = 'A fictional reason'), 'Fictional Cy', 'and who reported it');
select ok((select bool_and((c -> n ->> 'created_at')::timestamptz >= (c -> (n + 1) ->> 'created_at')::timestamptz)
             from (select public.admin_comments() -> 'comments' as c) x, generate_series(0, 48) n), 'the admin list is newest first');
select is(jsonb_array_length(public.admin_comments('reported') -> 'comments'), 2, 'and can show only reported comments');
select lives_ok(format('select public.admin_hide_comment(%L, true)', :'top1'), 'an admin hides a comment');
select is((select status from public.comment_reports where comment_id = :'top1'), 'actioned', 'hiding resolves its open reports');
select is((public.comment_item(:'top1') ->> 'body'), 'An edited fictional comment', 'admins still see hidden comments');
select is(jsonb_array_length(public.admin_comments('hidden') -> 'comments'), 1, 'and can list them');
reset role;
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select is((public.comment_item(:'top1') ->> 'state'), 'hidden', 'readers see the comment as removed by a moderator');
select is((public.comment_item(:'top1') -> 'body'), 'null'::jsonb, 'without its text');
select is((public.comment_item(:'top1') -> 'author'), 'null'::jsonb, 'or its author');
select is((public.episode_comments(23) -> 'comments' -> 0 ->> 'reply_count')::int, 3, 'its replies stay in the thread');
reset role;
set local role authenticated;
select pg_temp.as_user(:'a_id');
select throws_like(format($$update public.comments set body = 'Sneaky edit' where id = %L$$, :'top1'), '%can no longer be edited%', 'a hidden comment cannot be edited');
select pg_temp.as_user(:'c_id');
select throws_like(format($$insert into public.comments (episode, user_id, parent_id, body) values (23, auth.uid(), %L, 'Late reply')$$, :'top1'), '%can no longer be replied to%',
  'or replied to');
select throws_like(format($$insert into public.comment_likes (comment_id, user_id) values (%L, auth.uid())$$, :'top1'), '%can''t be liked%', 'or liked');
select pg_temp.as_user(:'admin_id');
select lives_ok(format('select public.admin_hide_comment(%L, false)', :'top1'), 'an admin restores it');
select is((public.comment_item(:'top1') ->> 'state'), 'visible', 'it is visible again');
select id as open_report from public.comment_reports where comment_id = :'reply1' \gset
select lives_ok(format('select public.admin_dismiss_report(%L)', :'open_report'), 'an admin dismisses a report');
select lives_ok(format('select public.admin_ban(%L, null, null)', :'b_id'), 'and can ban the author from the same screen');
select id as page_thread from public.comments where body = 'Fictional page comment 45' \gset
select lives_ok(format('select public.admin_delete_comment(%L)', :'page_thread'), 'an admin deletes a thread');
select is((public.admin_content_counts() ->> 'comment_reports_open')::int, 0, 'the overview counts open reports');
select ok((public.admin_content_counts() ->> 'comments')::int > 40, 'and comments');
reset role;
select is((select count(*)::int from public.comments where parent_id = :'page_thread'), 0, 'deleting a thread deletes its replies');
select is((select count(*)::int from public.audit_log where action in ('comment_hidden', 'comment_restored', 'comment_deleted', 'comment_report_dismissed')), 4,
  'every moderation action is audited');
select is((select (details ->> 'replies_deleted')::int from public.audit_log where action = 'comment_deleted'), 12, 'with the number of replies deleted');
select ok(not exists (select 1 from public.audit_log where details::text ~* 'fictional comment|fictional reply|fictional reason|page comment'), 'and never the comment text');

-- ---------------- exports ----------------
set local role authenticated;
select pg_temp.as_user(:'c_id');
select ok(jsonb_array_length(public.export_my_data() -> 'comments') >= 2, 'Download my data includes comments');
select is(jsonb_array_length(public.export_my_data() -> 'comment_likes'), 1, 'likes');
select is(jsonb_array_length(public.export_my_data() -> 'comment_reports'), 2, 'and reports');
select pg_temp.as_user(:'owner_id');
select ok(jsonb_array_length(public.admin_export_everything() -> 'comments') > 40, 'Export everything includes comments');
select ok(public.admin_export_everything() ? 'comment_reports', 'and reports');
select ok(not (public.admin_export_everything()::text ~* 'grobble'), 'and never the moderation lists');
reset role;

-- ---------------- account deletion ----------------
-- A: top-level comment with replies from others (top1) -> "[deleted]"; plus a 1000-character comment
-- without replies -> removed. B (banned above, so unban first): a reply -> removed, and B's likes go.
set local role authenticated;
select pg_temp.as_user(:'admin_id');
select public.admin_unban(:'b_id');
select pg_temp.as_user(:'a_id');
select lives_ok('select public.delete_my_account()', 'A deletes their account');
reset role;
select is((select deleted_at is not null and user_id is null and body = '' from public.comments where id = :'top1'), true,
  'A''s comment with replies becomes [deleted], with no text or author');
select is((select count(*)::int from public.comments where parent_id = :'top1'), 3, 'and keeps its replies');
select is((select count(*)::int from public.comments where body = repeat('y', 1000)), 0, 'A''s comment without replies is removed');
select is((select count(*)::int from public.comment_reports where comment_id = :'top1'), 0, 'reports about the removed text are removed');
set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select is((public.comment_item(:'top1') ->> 'state'), 'deleted', 'readers see "[deleted]"');
select is((public.comment_item(:'top1') -> 'body'), 'null'::jsonb, 'with no text');
reset role;
select is((select reply_to_user from public.comments where id = :'reply1'), null, '"replying to" A is cleared');
set local role authenticated;
select pg_temp.as_user(:'b_id');
select lives_ok('select public.delete_my_account()', 'B deletes their account');
reset role;
select is((select count(*)::int from public.comments where id = :'reply1'), 0, 'B''s reply is removed');
select is((select count(*)::int from public.comments where parent_id = :'top1'), 2, 'the other replies stay');
-- When the only replies were the person's own, the thread goes completely.
insert into public.comments (episode, user_id, body) values (9, :'c_id', 'A lonely fictional thread');
insert into public.comments (episode, user_id, parent_id, body) select 9, :'c_id', id, 'Talking to myself' from public.comments where body = 'A lonely fictional thread';
set local role authenticated;
select pg_temp.as_user(:'c_id');
select lives_ok('select public.delete_my_account()', 'C deletes their account');
reset role;
select is((select count(*)::int from public.comments where episode = 9), 0, 'a thread with only their own replies is removed entirely');
select is((select count(*)::int from public.comment_likes where user_id = :'c_id'), 0, 'their likes are removed');
select is((select count(*)::int from public.comment_reports where reporter_id = :'c_id'), 0, 'their reports are removed');
select is((select count(*)::int from public.comments where user_id = :'c_id'), 0, 'nothing of theirs remains');

select * from finish();
rollback;
