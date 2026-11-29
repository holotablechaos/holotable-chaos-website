-- Phase 4, Part D: leaderboards (signed-in, non-banned listeners only), all-time.
--
-- Only people listed in the member list appear: never unlisted, admin-hidden, banned or deleted
-- accounts. Three boards: Question of the Week answers, longest answer streak, and upvotes received
-- (from other, non-banned listeners). Nothing self-reported (ally code, SWGOH.GG link) is ever used.
-- Ties share a rank, are marked as tied and listed alphabetically by display name.

create function public.leaderboard(p_kind text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_member_viewer();
begin
  if p_kind is null or p_kind not in ('answers', 'streak', 'upvotes') then
    raise exception 'Unknown leaderboard.' using errcode = 'P0001';
  end if;
  perform private.enforce_rate_limit('leaderboard', 120, interval '1 hour');
  return (
    with members as (
      select s.user_id from public.member_settings s
       where s.listed and private.is_listed_member(s.user_id)),
    scores as (
      select m.user_id,
             case p_kind
               when 'answers' then (select count(*) from public.qotw_answers a where a.user_id = m.user_id)
               when 'streak' then coalesce((private.qotw_stats_for(m.user_id) ->> 'best_streak')::bigint, 0)
               else (select count(*) from public.qotw_answers a join public.qotw_answer_votes v on v.answer_id = a.id
                      where a.user_id = m.user_id and v.user_id <> m.user_id and not private.is_banned_user(v.user_id))
             end as score
        from members m),
    ranked as (
      select user_id, score, rank() over (order by score desc) as place,
             count(*) over (partition by score) as same_score,
             lower(private.display_name_for(user_id)) as sort_name
        from scores where score > 0)
    select jsonb_build_object('kind', p_kind,
      'entries', coalesce((select jsonb_agg(jsonb_build_object('rank', r.place, 'score', r.score, 'tied', r.same_score > 1,
                                                               'member', private.member_list_card(r.user_id))
                                            order by r.place, r.sort_name, r.user_id)
                             from (select * from ranked order by place, sort_name, user_id limit 25) r), '[]'::jsonb)));
end;
$$;

revoke all on function public.leaderboard(text) from public, anon, authenticated;
grant execute on function public.leaderboard(text) to authenticated;
