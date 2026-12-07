-- Featured badge: each person picks ONE earned badge to show beside their name (or "none"; never chosen =
-- their top badge in catalog order). Beside a name everywhere: that one badge (if "Show my badges" is on,
-- or the viewer is an admin), plus the always-public hidden achievement once earned, whatever the switch
-- says. The profile's full Badges section is unchanged. Stored in a private table, written only through
-- set_featured_badge(), which accepts only badges the person has earned (never the always-public one).

create table private.featured_badges (
  user_id uuid primary key references auth.users (id) on delete cascade,
  badge_key text,                                   -- null = "No featured badge"
  updated_at timestamptz not null default now()
);
alter table private.featured_badges enable row level security;
revoke all on private.featured_badges from public, anon, authenticated;

-- Whether p_user may feature p_key: an earned badge (not a milestone), not the always-public one.
create function private.can_feature(p_user uuid, p_key text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                  where e.user_id = p_user and e.badge_key = p_key and c.kind = 'badge' and not c.always_public);
$$;

-- The badge featured beside p_user's name (before the switch is applied): the chosen one while it is
-- still valid, nothing if they chose "none", otherwise their top badge in catalog order.
create function private.featured_badge_key(p_user uuid) returns text
language sql stable security definer set search_path = '' as $$
  select case
           when f.user_id is not null and f.badge_key is null then null
           when f.badge_key is not null and private.can_feature(p_user, f.badge_key) then f.badge_key
           else (select c.key from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                  where e.user_id = p_user and c.kind = 'badge' and not c.always_public order by c.sort limit 1)
         end
    from (select 1) one left join private.featured_badges f on f.user_id = p_user;
$$;

-- Badges of p_user that the current viewer may see. Beside a name (p_limit of 3 or less, as the member
-- card uses): the featured badge, then the always-public achievement if earned. With a larger limit (the
-- profile's Badges section): every earned badge in catalog order, as before. Banned people show none.
create or replace function private.visible_badges(p_user uuid, p_limit integer default 3) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_allowed boolean;
begin
  if private.is_banned_user(p_user) then
    return '[]'::jsonb;
  end if;
  v_allowed := public.is_admin() or coalesce((select s.show_badges from public.member_settings s where s.user_id = p_user), true);
  if coalesce(p_limit, 3) > 3 then
    return coalesce((select jsonb_agg(jsonb_build_object('key', b.key, 'name', b.name, 'always_public', b.always_public) order by b.sort)
      from (select c.key, c.name, c.always_public, c.sort
              from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
             where e.user_id = p_user and c.kind = 'badge' and (c.always_public or v_allowed)
             order by c.sort limit p_limit) b), '[]'::jsonb);
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('key', x.key, 'name', x.name, 'always_public', x.always_public) order by x.n, x.sort)
    from (select c.key, c.name, c.always_public, c.sort, 0 as n from private.badge_catalog c
           where v_allowed and c.key = private.featured_badge_key(p_user)
          union all
          select c.key, c.name, c.always_public, c.sort, 1 from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
           where e.user_id = p_user and c.kind = 'badge' and c.always_public) x), '[]'::jsonb);
end;
$$;

-- Save my featured badge: 'default' (my top badge), 'none', or an earned badge's key.
create function public.set_featured_badge(p_choice text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  perform private.enforce_rate_limit('settings', 60, interval '1 hour');
  if p_choice is null or btrim(p_choice) = '' then
    raise exception 'Choose a badge.' using errcode = 'P0001';
  elsif p_choice = 'default' then
    delete from private.featured_badges where user_id = v_uid;
    return;
  elsif p_choice <> 'none' and not private.can_feature(v_uid, p_choice) then
    -- One message for unknown, unearned, hidden and always-public keys, so nothing is revealed.
    raise exception 'You can only feature a badge you''ve earned.' using errcode = 'P0001';
  end if;
  insert into private.featured_badges (user_id, badge_key, updated_at) values (v_uid, nullif(p_choice, 'none'), now())
  on conflict (user_id) do update set badge_key = excluded.badge_key, updated_at = now();
end;
$$;

create or replace function public.my_badges() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  perform private.evaluate_badges_quietly(v_uid);
  -- A saved featured badge that is no longer valid quietly falls back to the default.
  delete from private.featured_badges f
   where f.user_id = v_uid and f.badge_key is not null and not private.can_feature(v_uid, f.badge_key);
  return jsonb_build_object(
    -- 'default' (never chosen), 'none', or the chosen badge key; and the badge actually shown beside my name.
    'featured_choice', coalesce((select coalesce(f.badge_key, 'none') from private.featured_badges f where f.user_id = v_uid), 'default'),
    'featured_key', private.featured_badge_key(v_uid),
    'show_badges', coalesce((select show_badges from public.member_settings where user_id = v_uid), true),
    'badges_notice', coalesce((select badges_notice_pending from public.member_settings where user_id = v_uid), false),
    'earned', coalesce((select jsonb_agg(jsonb_build_object('key', c.key, 'name', c.name, 'description', c.description, 'group', c.badge_group,
                                 'earned_at', e.earned_at, 'always_public', c.always_public) order by c.sort)
                          from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                         where e.user_id = v_uid and c.kind = 'badge'), '[]'::jsonb),
    -- Visible badges not yet earned, with their rules.
    'locked', coalesce((select jsonb_agg(jsonb_build_object('name', c.name, 'description', c.description, 'group', c.badge_group) order by c.sort)
                          from private.badge_catalog c
                         where c.kind = 'badge' and not c.hidden
                           and not exists (select 1 from private.earned_badges e where e.user_id = v_uid and e.badge_key = c.key)), '[]'::jsonb),
    -- Hidden badges not yet earned: a count only (shown as "???" slots). No name, key, group or rule.
    'hidden_locked', (select count(*) from private.badge_catalog c
                       where c.kind = 'badge' and c.hidden
                         and not exists (select 1 from private.earned_badges e where e.user_id = v_uid and e.badge_key = c.key)),
    'milestones', coalesce((select jsonb_agg(jsonb_build_object('name', c.name, 'earned_at', e.earned_at) order by c.sort)
                              from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                             where e.user_id = v_uid and c.kind = 'milestone'), '[]'::jsonb),
    'celebrate', exists (select 1 from private.earned_badges e
                          where e.user_id = v_uid and e.badge_key = 'completionist' and e.seen_at is null));
end;
$$;


create or replace function public.export_my_data()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  return jsonb_build_object(
    'exported_at', now(),
    'account', (select jsonb_build_object('id', u.id, 'email', u.email, 'created_at', u.created_at, 'last_sign_in_at', u.last_sign_in_at)
                  from auth.users u where u.id = v_uid),
    'sign_in_methods', coalesce((select jsonb_agg(jsonb_build_object('provider', i.provider, 'email', i.identity_data ->> 'email',
                                       'linked_at', i.created_at) order by i.created_at) from auth.identities i where i.user_id = v_uid), '[]'::jsonb),
    'profile', (select to_jsonb(p) - 'display_name_key' from public.profiles p where p.id = v_uid),
    'notification_switches', (select to_jsonb(n) from public.notification_prefs n where n.user_id = v_uid),
    'role', (select r.role from public.user_roles r where r.user_id = v_uid),
    'reserved_name_exception', exists (select 1 from private.name_exceptions e where e.user_id = v_uid),
    'ban', (select to_jsonb(b) - 'banned_by' from public.bans b where b.user_id = v_uid),
    'qotw_answers', coalesce((select jsonb_agg(jsonb_build_object('episode', a.episode, 'answer', a.body, 'created_at', a.created_at,
                                     'updated_at', a.updated_at, 'featured', a.featured_at is not null) order by a.episode)
                                from public.qotw_answers a where a.user_id = v_uid), '[]'::jsonb),
    'qotw_votes', coalesce((select jsonb_agg(jsonb_build_object('answer_id', v.answer_id, 'created_at', v.created_at))
                              from public.qotw_answer_votes v where v.user_id = v_uid), '[]'::jsonb),
    'roster_requests', coalesce((select jsonb_agg(to_jsonb(r) - 'user_id' order by r.created_at)
                                   from public.roster_requests r where r.user_id = v_uid), '[]'::jsonb),
    'feedback', coalesce((select jsonb_agg(to_jsonb(f) - 'user_id' order by f.created_at)
                            from public.feedback f where f.user_id = v_uid), '[]'::jsonb),
    'playback_progress', coalesce((select jsonb_agg(to_jsonb(p) - 'user_id' order by p.episode)
                                     from public.episode_progress p where p.user_id = v_uid), '[]'::jsonb),
    'favorites', coalesce((select jsonb_agg(jsonb_build_object('episode', l.episode, 'added_at', l.created_at) order by l.created_at)
                             from public.episode_lists l where l.user_id = v_uid and l.list = 'favorite'), '[]'::jsonb),
    'listened', coalesce((select jsonb_agg(jsonb_build_object('episode', l.episode, 'marked_at', l.created_at, 'automatic', l.auto) order by l.created_at)
                            from public.episode_lists l where l.user_id = v_uid and l.list = 'listened'), '[]'::jsonb),
    'listen_later', coalesce((select jsonb_agg(jsonb_build_object('episode', l.episode, 'added_at', l.created_at) order by l.created_at)
                                from public.episode_lists l where l.user_id = v_uid and l.list = 'later'), '[]'::jsonb),
    'listening_activity', jsonb_build_object(
      'episodes', coalesce((select jsonb_agg(to_jsonb(l) - 'user_id' order by l.episode) from private.listening_episodes l where l.user_id = v_uid), '[]'::jsonb),
      'devices', coalesce((select jsonb_agg(to_jsonb(d) - 'user_id' order by d.episode, d.first_played_at) from private.listening_devices d where d.user_id = v_uid), '[]'::jsonb)),
    'comments', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'episode', c.episode, 'reply_to_comment', c.parent_id,
                                   'comment', c.body, 'created_at', c.created_at, 'edited_at', c.edited_at,
                                   'hidden_by_moderator', c.hidden_at is not null) order by c.created_at)
                            from public.comments c where c.user_id = v_uid), '[]'::jsonb),
    'comment_likes', coalesce((select jsonb_agg(jsonb_build_object('comment_id', l.comment_id, 'created_at', l.created_at) order by l.created_at)
                                 from public.comment_likes l where l.user_id = v_uid), '[]'::jsonb),
    'comment_reports', coalesce((select jsonb_agg(jsonb_build_object('comment_id', r.comment_id, 'reason', r.reason, 'status', r.status,
                                     'created_at', r.created_at) order by r.created_at)
                                   from public.comment_reports r where r.reporter_id = v_uid), '[]'::jsonb),
    'badges', coalesce((select jsonb_agg(jsonb_build_object('badge', c.name, 'earned_at', e.earned_at) order by c.sort)
                          from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                         where e.user_id = v_uid and c.kind = 'badge'), '[]'::jsonb),
    'milestones', coalesce((select jsonb_agg(jsonb_build_object('milestone', c.name, 'earned_at', e.earned_at) order by c.sort)
                              from private.earned_badges e join private.badge_catalog c on c.key = e.badge_key
                             where e.user_id = v_uid and c.kind = 'milestone'), '[]'::jsonb),
    'display_settings', (select to_jsonb(s) - 'user_id' from public.member_settings s where s.user_id = v_uid),
    'featured_badge', (select jsonb_build_object('choice', coalesce(c.name, 'No featured badge'), 'updated_at', f.updated_at)
                         from private.featured_badges f left join private.badge_catalog c on c.key = f.badge_key where f.user_id = v_uid),
    'topic_votes', coalesce((select jsonb_agg(jsonb_build_object('topic', t.title, 'topic_status', t.status, 'voted_at', v.created_at) order by v.created_at)
                               from public.topic_votes v join public.topics t on t.id = v.topic_id where v.user_id = v_uid), '[]'::jsonb),
    'discord_role_syncs', coalesce((select jsonb_agg(jsonb_build_object('action', s.action, 'outcome', s.outcome, 'at', s.created_at) order by s.created_at)
                                      from private.discord_role_syncs s where s.user_id = v_uid), '[]'::jsonb),
    'discord_role_state', (select jsonb_build_object('status', s.status, 'queued_at', s.queued_at, 'updated_at', s.updated_at)
                             from private.discord_role_state s where s.user_id = v_uid),
    'audit_entries_about_you', coalesce((select jsonb_agg(jsonb_build_object('at', a.created_at, 'action', a.action) order by a.created_at)
                                           from public.audit_log a where a.target_id = v_uid or a.actor_id = v_uid), '[]'::jsonb)
  );
end;
$$;


create or replace function public.admin_export_everything()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_result jsonb;
begin
  perform private.require_owner();
  v_result := jsonb_build_object(
    'exported_at', now(),
    'note', 'Everything the site stores, except the moderation lists, which are never exported.',
    'accounts', coalesce((select jsonb_agg(jsonb_build_object('id', u.id, 'email', u.email, 'created_at', u.created_at,
        'last_sign_in_at', u.last_sign_in_at,
        'sign_in_methods', (select coalesce(jsonb_agg(i.provider order by i.provider), '[]'::jsonb) from auth.identities i where i.user_id = u.id))
        order by u.created_at) from auth.users u where u.deleted_at is null), '[]'::jsonb),
    'profiles', coalesce((select jsonb_agg(to_jsonb(p) - 'display_name_key') from public.profiles p), '[]'::jsonb),
    'notification_switches', coalesce((select jsonb_agg(to_jsonb(n)) from public.notification_prefs n), '[]'::jsonb),
    'roles', coalesce((select jsonb_agg(to_jsonb(r)) from public.user_roles r), '[]'::jsonb),
    'bans', coalesce((select jsonb_agg(to_jsonb(b)) from public.bans b), '[]'::jsonb),
    'admin_invites', coalesce((select jsonb_agg(to_jsonb(i)) from public.admin_invites i), '[]'::jsonb),
    'reserved_name_exceptions', coalesce((select jsonb_agg(jsonb_build_object('user_id', e.user_id, 'note', e.note, 'created_at', e.created_at))
        from private.name_exceptions e), '[]'::jsonb),
    'qotw_questions', coalesce((select jsonb_agg(to_jsonb(q) order by q.episode) from public.qotw_questions q), '[]'::jsonb),
    'qotw_answers', coalesce((select jsonb_agg(to_jsonb(a) order by a.episode, a.created_at) from public.qotw_answers a), '[]'::jsonb),
    'qotw_votes', coalesce((select jsonb_agg(to_jsonb(v)) from public.qotw_answer_votes v), '[]'::jsonb),
    'roster_requests', coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at) from public.roster_requests r), '[]'::jsonb),
    'feedback', coalesce((select jsonb_agg(to_jsonb(f) order by f.created_at) from public.feedback f), '[]'::jsonb),
    'playback_progress', coalesce((select jsonb_agg(to_jsonb(p) order by p.user_id, p.episode) from public.episode_progress p), '[]'::jsonb),
    'episode_lists', coalesce((select jsonb_agg(to_jsonb(l) order by l.user_id, l.list, l.created_at) from public.episode_lists l), '[]'::jsonb),
    'listening_episodes', coalesce((select jsonb_agg(to_jsonb(l) order by l.user_id, l.episode) from private.listening_episodes l), '[]'::jsonb),
    'listening_devices', coalesce((select jsonb_agg(to_jsonb(d) order by d.user_id, d.episode) from private.listening_devices d), '[]'::jsonb),
    'comments', coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at) from public.comments c), '[]'::jsonb),
    'comment_likes', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.comment_likes l), '[]'::jsonb),
    'comment_reports', coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at) from public.comment_reports r), '[]'::jsonb),
    'earned_badges', coalesce((select jsonb_agg(to_jsonb(e) order by e.user_id, e.earned_at) from private.earned_badges e), '[]'::jsonb),
    'completionist_events', coalesce((select jsonb_agg(to_jsonb(c)) from private.completionist_events c), '[]'::jsonb),
    'member_settings', coalesce((select jsonb_agg(to_jsonb(s)) from public.member_settings s), '[]'::jsonb),
    'featured_badges', coalesce((select jsonb_agg(to_jsonb(f) order by f.updated_at) from private.featured_badges f), '[]'::jsonb),
    'site_settings', (select to_jsonb(s) from private.site_settings s where s.id),
    'topics', coalesce((select jsonb_agg(to_jsonb(t) order by t.created_at) from public.topics t), '[]'::jsonb),
    'topic_votes', coalesce((select jsonb_agg(to_jsonb(v) order by v.created_at) from public.topic_votes v), '[]'::jsonb),
    'discord_role_syncs', coalesce((select jsonb_agg(to_jsonb(s) order by s.created_at) from private.discord_role_syncs s), '[]'::jsonb),
    'discord_role_state', coalesce((select jsonb_agg(to_jsonb(s) order by s.updated_at) from private.discord_role_state s), '[]'::jsonb),
    'audit_log', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.audit_log l), '[]'::jsonb));
  perform private.audit('everything_exported', null);
  return jsonb_strip_nulls(v_result);
end;
$$;


revoke execute on all functions in schema private from public, anon, authenticated;
revoke all on function public.set_featured_badge(text), public.my_badges(), public.export_my_data(), public.admin_export_everything()
  from public, anon, authenticated;
grant execute on function public.set_featured_badge(text), public.my_badges(), public.export_my_data(), public.admin_export_everything()
  to authenticated;
