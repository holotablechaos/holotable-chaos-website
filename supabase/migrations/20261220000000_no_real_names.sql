-- No real names by default. Someone without a display name now appears as "Listener · 1234" everywhere
-- (comments, replies, Question of the Week answers, search, the member list, leaderboards, reports and the
-- notes sent to the admin channel). The four digits are the same stable suffix the member list already uses.
-- The Discord or Google name is never shown to other people by default.
--
-- One exception, for moderation: the admin Accounts list keeps the old name ("<Discord or Google name> · 1234")
-- so admins can tell who an account belongs to. The suffix is the same, so a "Listener · 1234" seen elsewhere
-- can be matched in that list. Admins already saw these names there before this change.

-- Public name: the display name, or "Listener · 1234".
create or replace function private.display_name_for(p_user uuid) returns text
language sql stable security definer set search_path = '' as $$
  select coalesce((select display_name from public.profiles where id = p_user),
                  'Listener · ' || private.fallback_suffix(p_user));
$$;

-- The member list already used this rule; it now simply follows the public name.
create or replace function private.member_list_name(p_user uuid) returns text
language sql stable security definer set search_path = '' as $$
  select private.display_name_for(p_user);
$$;

-- Admin-only name for the Accounts list: the old fallback (Discord or Google name, then "Listener", plus the suffix).
create function private.admin_name_for(p_user uuid) returns text
language plpgsql stable security definer set search_path = '' as $$
declare
  v_name text;
begin
  select display_name into v_name from public.profiles where id = p_user;
  if v_name is not null then
    return v_name;
  end if;
  v_name := left(private.provider_name(p_user), 32);
  if not private.name_allowed(p_user, v_name) then
    v_name := 'Listener';
  end if;
  return v_name || ' · ' || private.fallback_suffix(p_user);
end;
$$;

create or replace function public.admin_list_accounts()
returns table (
  id uuid, display_name text, avatar_url text, email text, providers text[], created_at timestamptz,
  last_sign_in_at timestamptz, role text, banned boolean, has_profile boolean
)
language plpgsql stable security definer set search_path = '' as $$
declare
  v_owner boolean;
begin
  perform private.require_admin();
  v_owner := public.is_owner();
  return query
    select u.id, private.admin_name_for(u.id), private.avatar_url_for(u.id),
           case when v_owner then u.email::text end,
           coalesce((select array_agg(distinct i.provider order by i.provider)
                       from auth.identities i where i.user_id = u.id), '{}'),
           u.created_at, u.last_sign_in_at, r.role,
           exists (select 1 from public.bans b where b.user_id = u.id
                    and (b.expires_at is null or b.expires_at > now())),
           exists (select 1 from public.profiles p where p.id = u.id)
      from auth.users u
      left join public.user_roles r on r.user_id = u.id
     where u.deleted_at is null
     order by u.created_at desc
     limit 1000;
end;
$$;

-- The signed-in listener's own card: says what name others see without a display name (instead of the
-- provider name, which the account page no longer needs).
create or replace function public.my_member_card() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  return private.member_card(private.require_signed_in())
         || jsonb_build_object('member_since', (select created_at from auth.users where id = auth.uid()),
                               'fallback_name', 'Listener · ' || private.fallback_suffix(auth.uid()));
end;
$$;

revoke execute on function private.display_name_for(uuid), private.member_list_name(uuid), private.admin_name_for(uuid)
  from public, anon, authenticated;
revoke execute on function public.my_member_card(), public.admin_list_accounts() from public, anon;
grant execute on function public.my_member_card(), public.admin_list_accounts() to authenticated;
