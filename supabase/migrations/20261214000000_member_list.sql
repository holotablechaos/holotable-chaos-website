-- Phase 4, Part C: opt-in member list, member profiles and the first-time privacy setup.
--
-- Everything is private by default, including every existing account. A listener appears in the
-- member list only after switching on "List me in the member list", and each extra field (in-game
-- name, bio, ally code, SWGOH.GG link, role badge) has its own switch, all off by default. The ally
-- code never appears in the list, only on the profile page and only to other listed members.
-- The list and profiles are for signed-in, non-banned listeners only; signed-out visitors and search
-- engines never see them. There is no messaging, no bulk export and no endpoint that returns the
-- whole list: it is paged (capped page size), rate limited, with a rate-limited name search.
-- Unlisted, hidden, banned, deleted and nonexistent people all look the same: "not found".

alter table public.member_settings
  add column listed boolean not null default false,
  add column show_in_game_name boolean not null default false,
  add column show_bio boolean not null default false,
  add column show_ally_code boolean not null default false,
  add column show_swgoh_gg boolean not null default false,
  add column show_role boolean not null default false,
  add column privacy_choices_at timestamptz,
  add column privacy_setup_pending boolean not null default true,
  add column privacy_banner_pending boolean not null default false,
  add column hidden_by_admin_at timestamptz,
  add column hidden_by uuid references auth.users (id) on delete set null;

-- Existing accounts get a one-time banner linking to the setup instead of the card.
update public.member_settings set privacy_setup_pending = false, privacy_banner_pending = true;
insert into public.member_settings (user_id, privacy_setup_pending, privacy_banner_pending)
  select id, false, true from auth.users on conflict (user_id) do nothing;

create index member_settings_listed on public.member_settings (user_id) where listed and hidden_by_admin_at is null;

-- ---------------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------------
create function public.my_privacy() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
  v_row public.member_settings%rowtype;
begin
  select * into v_row from public.member_settings where user_id = v_uid;
  return jsonb_build_object(
    'show_badges', coalesce(v_row.show_badges, true),
    'listed', coalesce(v_row.listed, false),
    'show_in_game_name', coalesce(v_row.show_in_game_name, false),
    'show_bio', coalesce(v_row.show_bio, false),
    'show_ally_code', coalesce(v_row.show_ally_code, false),
    'show_swgoh_gg', coalesce(v_row.show_swgoh_gg, false),
    'show_role', coalesce(v_row.show_role, false),
    'choices_saved_at', v_row.privacy_choices_at,
    'show_setup', coalesce(v_row.privacy_setup_pending, true) and v_row.privacy_choices_at is null,
    'show_banner', coalesce(v_row.privacy_banner_pending, false) and v_row.privacy_choices_at is null,
    'hidden_by_admin', v_row.hidden_by_admin_at is not null);
end;
$$;

-- "Save my choices": stores every switch at once and closes the setup card and the banner for good.
create function public.save_privacy_choices(p_show_badges boolean, p_listed boolean, p_show_in_game_name boolean, p_show_bio boolean,
                                            p_show_ally_code boolean, p_show_swgoh_gg boolean, p_show_role boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  if p_show_badges is null or p_listed is null or p_show_in_game_name is null or p_show_bio is null
     or p_show_ally_code is null or p_show_swgoh_gg is null or p_show_role is null then
    raise exception 'Choose on or off for every setting.' using errcode = 'P0001';
  end if;
  perform private.enforce_rate_limit('settings', 60, interval '1 hour');
  insert into public.member_settings as s (user_id, show_badges, listed, show_in_game_name, show_bio, show_ally_code, show_swgoh_gg, show_role,
                                           privacy_choices_at, privacy_setup_pending, privacy_banner_pending, badges_notice_pending, updated_at)
  values (v_uid, p_show_badges, p_listed, p_show_in_game_name, p_show_bio, p_show_ally_code, p_show_swgoh_gg, p_show_role,
          now(), false, false, false, now())
  on conflict (user_id) do update
    set show_badges = excluded.show_badges, listed = excluded.listed, show_in_game_name = excluded.show_in_game_name,
        show_bio = excluded.show_bio, show_ally_code = excluded.show_ally_code, show_swgoh_gg = excluded.show_swgoh_gg,
        show_role = excluded.show_role, privacy_choices_at = now(), privacy_setup_pending = false, privacy_banner_pending = false,
        badges_notice_pending = false, updated_at = now();
end;
$$;

-- "Skip for now": keeps the defaults, stores nothing else, and the card doesn't come back.
create function public.skip_privacy_setup() returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  insert into public.member_settings (user_id, privacy_setup_pending, privacy_banner_pending) values (v_uid, false, false)
  on conflict (user_id) do update set privacy_setup_pending = false, privacy_banner_pending = false, updated_at = now();
end;
$$;

create function public.dismiss_privacy_banner() returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  update public.member_settings set privacy_banner_pending = false, updated_at = now() where user_id = v_uid;
end;
$$;

-- ---------------------------------------------------------------------------
-- The member list and profiles
-- ---------------------------------------------------------------------------
-- Is p_user someone others may see in the list: listed, not hidden by an admin, not banned, exists.
create function private.is_listed_member(p_user uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.member_settings s join auth.users u on u.id = s.user_id
                  where s.user_id = p_user and s.listed and s.hidden_by_admin_at is null and u.deleted_at is null)
     and not private.is_banned_user(p_user);
$$;

-- Who may look: signed-in, non-banned listeners.
create function private.require_member_viewer() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_signed_in();
begin
  if public.is_banned() then
    raise exception 'permission denied' using errcode = '42501';
  end if;
  return v_uid;
end;
$$;

-- A person as the list shows them: display name and picture always; in-game name and role badge only
-- if they chose to show them; badges by their badge switch (plus an earned always-public badge).
-- Never an ally code, bio, link or email.
create function private.member_list_card(p_user uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', p_user,
    'name', private.display_name_for(p_user),
    'avatar_url', private.avatar_url_for(p_user),
    'role', case when s.show_role then (select role from public.user_roles where user_id = p_user) end,
    'in_game_name', case when s.show_in_game_name then p.in_game_name end,
    'badges', private.visible_badges(p_user, 3))
  from public.member_settings s left join public.profiles p on p.id = s.user_id
  where s.user_id = p_user;
$$;

-- One page of the list, by display name, after a cursor. At most 50 a page; rate limited.
create function public.member_directory(p_search text default null, p_after_name text default null, p_after_id uuid default null,
                                        p_limit integer default 20)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_member_viewer();
  v_limit integer := least(greatest(coalesce(p_limit, 20), 1), 50);
  v_search text := nullif(btrim(coalesce(p_search, '')), '');
begin
  if v_search is not null then
    if char_length(v_search) < 2 or char_length(v_search) > 40 then
      raise exception 'Search for 2 to 40 characters.' using errcode = 'P0001';
    end if;
    perform private.enforce_rate_limit('member_search', 120, interval '1 hour');
  else
    perform private.enforce_rate_limit('member_list', 120, interval '1 hour');
  end if;
  return (
    with people as (
      select s.user_id, lower(private.display_name_for(s.user_id)) as sort_name
        from public.member_settings s join auth.users u on u.id = s.user_id
        left join public.profiles p on p.id = s.user_id
       where s.listed and s.hidden_by_admin_at is null and u.deleted_at is null
         and not private.is_banned_user(s.user_id)
         and (v_search is null
              or private.display_name_for(s.user_id) ilike '%' || replace(replace(replace(v_search, '\', '\\'), '%', '\%'), '_', '\_') || '%'
              or (s.show_in_game_name and p.in_game_name ilike '%' || replace(replace(replace(v_search, '\', '\\'), '%', '\%'), '_', '\_') || '%'))),
    page as (
      select * from people
       where p_after_name is null or (sort_name, user_id) > (lower(p_after_name), p_after_id)
       order by sort_name, user_id
       limit v_limit + 1)
    select jsonb_build_object(
      'has_more', (select count(*) from page) > v_limit,
      'members', coalesce((select jsonb_agg(private.member_list_card(x.user_id) || jsonb_build_object('sort_name', x.sort_name) order by x.sort_name, x.user_id)
                             from (select * from page order by sort_name, user_id limit v_limit) x), '[]'::jsonb)));
end;
$$;

-- A listed member's profile, showing only what they chose. Returns null for anyone who is unlisted,
-- hidden, banned, deleted or doesn't exist, so the page shows the same "Member not found" for all.
create function public.member_profile(p_member uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_member_viewer();
  v_settings public.member_settings%rowtype;
  v_profile public.profiles%rowtype;
begin
  perform private.enforce_rate_limit('member_profile', 300, interval '1 hour');
  if p_member is null or not private.is_listed_member(p_member) then
    return null;
  end if;
  select * into v_settings from public.member_settings where user_id = p_member;
  select * into v_profile from public.profiles where id = p_member;
  return jsonb_strip_nulls(jsonb_build_object(
    'id', p_member,
    'name', private.display_name_for(p_member),
    'avatar_url', private.avatar_url_for(p_member),
    'role', case when v_settings.show_role then (select role from public.user_roles where user_id = p_member) end,
    'in_game_name', case when v_settings.show_in_game_name then v_profile.in_game_name end,
    'bio', case when v_settings.show_bio then v_profile.bio end,
    -- The ally code is shown only to other listed members.
    'ally_code', case when v_settings.show_ally_code and private.is_listed_member(v_uid) then v_profile.ally_code end,
    'swgoh_gg_url', case when v_settings.show_swgoh_gg then v_profile.swgoh_gg_url end,
    'badges', private.visible_badges(p_member, 100)));
end;
$$;

-- ---------------------------------------------------------------------------
-- Admin: hide or show a profile in the list (audited)
-- ---------------------------------------------------------------------------
create function public.admin_member_list(p_after_name text default null, p_after_id uuid default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.require_admin();
  return (
    with people as (
      select s.user_id, lower(private.display_name_for(s.user_id)) as sort_name, s.hidden_by_admin_at
        from public.member_settings s join auth.users u on u.id = s.user_id
       where (s.listed or s.hidden_by_admin_at is not null) and u.deleted_at is null),
    page as (
      select * from people where p_after_name is null or (sort_name, user_id) > (lower(p_after_name), p_after_id)
       order by sort_name, user_id limit 51)
    select jsonb_build_object('has_more', (select count(*) from page) > 50,
      'members', coalesce((select jsonb_agg(private.member_card(x.user_id) || jsonb_build_object('sort_name', x.sort_name,
                     'hidden', x.hidden_by_admin_at is not null, 'banned', private.is_banned_user(x.user_id)) order by x.sort_name, x.user_id)
                   from (select * from page order by sort_name, user_id limit 50) x), '[]'::jsonb)));
end;
$$;

create function public.admin_set_member_hidden(p_user uuid, p_hidden boolean) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform private.require_admin();
  if p_hidden is null then
    raise exception 'Choose hide or show.' using errcode = 'P0001';
  end if;
  update public.member_settings
     set hidden_by_admin_at = case when p_hidden then coalesce(hidden_by_admin_at, now()) end,
         hidden_by = case when p_hidden then auth.uid() end, updated_at = now()
   where user_id = p_user;
  if not found then
    raise exception 'No member with that id.' using errcode = 'P0001';
  end if;
  perform private.audit(case when p_hidden then 'member_hidden' else 'member_unhidden' end, p_user);
end;
$$;

-- New accounts start with the setup card pending (the column default) and everything private.

-- ---------------------------------------------------------------------------
-- Permissions: signed-in callers only; each function checks the rest itself.
-- ---------------------------------------------------------------------------
revoke execute on all functions in schema private from public, anon, authenticated;
revoke all on function public.my_privacy(), public.save_privacy_choices(boolean, boolean, boolean, boolean, boolean, boolean, boolean),
  public.skip_privacy_setup(), public.dismiss_privacy_banner(), public.member_directory(text, text, uuid, integer), public.member_profile(uuid),
  public.admin_member_list(text, uuid), public.admin_set_member_hidden(uuid, boolean) from public, anon, authenticated;
grant execute on function public.my_privacy(), public.save_privacy_choices(boolean, boolean, boolean, boolean, boolean, boolean, boolean),
  public.skip_privacy_setup(), public.dismiss_privacy_banner(), public.member_directory(text, text, uuid, integer), public.member_profile(uuid),
  public.admin_member_list(text, uuid), public.admin_set_member_hidden(uuid, boolean) to authenticated;
