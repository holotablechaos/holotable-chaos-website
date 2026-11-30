-- The hourly episode sync never replaces a known episode length with an empty one. Episodes 1-9, 15 and 16
-- now have their real lengths in the published list; if a later list ever leaves a length out, the stored
-- one stays, so a "listen" keeps needing real playback of at least half the episode.
create or replace function private.episodes_apply(p_feed jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item jsonb;
  v_count integer := 0;
begin
  if jsonb_typeof(p_feed -> 'episodes') <> 'array' or jsonb_array_length(p_feed -> 'episodes') > 5000 then
    raise exception 'The episode list is not in the expected format.';
  end if;
  for v_item in select * from jsonb_array_elements(p_feed -> 'episodes') loop
    continue when (v_item ->> 'number') !~ '^[0-9]{1,4}$' or (v_item ->> 'number')::integer < 1;
    insert into public.episodes as e (number, title, published_at, duration_seconds, updated_at)
    values ((v_item ->> 'number')::integer, left(v_item ->> 'title', 300),
            case when (v_item ->> 'published_at') ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}' then (v_item ->> 'published_at')::timestamptz end,
            case when (v_item ->> 'duration_seconds') ~ '^[0-9]{1,5}$' and (v_item ->> 'duration_seconds')::integer between 1 and 86400
                 then (v_item ->> 'duration_seconds')::integer end,
            now())
    on conflict (number) do update
      set title = excluded.title, published_at = excluded.published_at,
          duration_seconds = coalesce(excluded.duration_seconds, e.duration_seconds), updated_at = now()
      where (e.title, e.published_at, e.duration_seconds)
            is distinct from (excluded.title, excluded.published_at, coalesce(excluded.duration_seconds, e.duration_seconds));
    v_count := v_count + 1;
  end loop;
  return jsonb_build_object('episodes', v_count);
end;
$$;

revoke execute on function private.episodes_apply(jsonb) from public, anon, authenticated;
