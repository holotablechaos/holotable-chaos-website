-- Phase 4, Part F: searching public comments (episodes, QotW and Resources come from a static index
-- built at deploy time; people come from the existing rate-limited member_directory()).
--
-- search_comments() returns only what an episode page already shows to a signed-out visitor: visible
-- comments and replies (never hidden or deleted ones), with their current text, episode and author
-- card. Queries are 3 to 60 characters, results are paged by a cursor and capped, a trigram index
-- keeps the search cheap, and signed-in callers are rate limited (signed-out callers have no account
-- to count against, so they rely on the platform's own API limits and the small page size).

create extension if not exists pg_trgm with schema extensions;

create index comments_body_search on public.comments using gin (body extensions.gin_trgm_ops)
  where hidden_at is null and deleted_at is null and user_id is not null;

create function public.search_comments(p_query text, p_before_created timestamptz default null, p_before_id uuid default null,
                                       p_limit integer default 5)
returns jsonb language plpgsql security definer set search_path = '' as $$  -- volatile: it records rate-limit hits
declare
  v_query text := btrim(coalesce(p_query, ''));
  v_limit integer := least(greatest(coalesce(p_limit, 5), 1), 20);
  v_pattern text;
  v_viewer uuid := auth.uid();
begin
  if char_length(v_query) < 3 or char_length(v_query) > 60 then
    raise exception 'Search for 3 to 60 characters.' using errcode = 'P0001';
  end if;
  if v_viewer is not null then
    perform private.enforce_rate_limit('search', 300, interval '1 hour');
  end if;
  v_pattern := '%' || replace(replace(replace(v_query, '\', '\\'), '%', '\%'), '_', '\_') || '%';
  return (
    with hits as (
      select c.id, c.created_at from public.comments c
       where c.hidden_at is null and c.deleted_at is null and c.user_id is not null
         and c.body ilike v_pattern
         and (p_before_created is null or (c.created_at, c.id) < (p_before_created, p_before_id))
         -- A reply is shown only while its thread's top-level comment is still visible on the page.
         and (c.parent_id is null or exists (select 1 from public.comments p where p.id = c.parent_id))
       order by c.created_at desc, c.id desc
       limit v_limit + 1)
    select jsonb_build_object(
      'has_more', (select count(*) from hits) > v_limit,
      'comments', coalesce((select jsonb_agg(jsonb_build_object(
                     'id', c.id, 'episode', c.episode, 'parent_id', c.parent_id, 'created_at', c.created_at,
                     'body', c.body, 'author', private.member_card(c.user_id)) order by h.created_at desc, h.id desc)
                   from (select * from hits order by created_at desc, id desc limit v_limit) h join public.comments c on c.id = h.id), '[]'::jsonb)));
end;
$$;

revoke all on function public.search_comments(text, timestamptz, uuid, integer) from public, anon, authenticated;
grant execute on function public.search_comments(text, timestamptz, uuid, integer) to anon, authenticated;
