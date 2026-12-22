-- ONPOINT 익명 집계 통계 RPC (읽기 전용 · 비밀 키 SHA-256 검증)
-- 개인정보(이름·이메일·일지 본문·UUID)는 반환하지 않고 숫자 집계와 익명 팀 표기만 반환합니다.
begin;

create or replace function public.onpoint_stats(p_key text, p_days int default 0)
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  expected_hash constant text := '6a5eba3a5529b1c485613080d37ee9314416bcf38e70e8e495eb961f97aa23b5';
  today_kst date := (now() at time zone 'Asia/Seoul')::date;
  min_day date;
  win_start date;
  win_days int;
  v_teams int;
  v_coaches int;
  v_players int;
  v_joined_today int;
  v_entries int;
  v_feedback int;
  v_period_new_players int;
  v_period_new_coaches int;
  v_period_entries int;
  v_period_active_players int;
  v_period_feedback int;
  v_period_feedback_coaches int;
  v_daily_signups json;
  v_daily_entries json;
  v_teams_list json;
begin
  if encode(sha256(convert_to(coalesce(p_key, ''), 'UTF8')), 'hex') <> expected_hash then
    raise exception 'invalid stats key' using errcode = '42501';
  end if;

  if p_days is null or p_days not in (0, 7, 30) then
    win_days := 0;
  else
    win_days := p_days;
  end if;

  select count(*) into v_teams from public.coaches;
  select count(*) into v_coaches from public.coach_members where status <> 'removed';
  select count(*) into v_players from public.players;
  select count(*) into v_entries from public.entries;
  select count(*) into v_feedback from public.feedback;

  select
    (select count(*) from public.coach_members where status <> 'removed' and (created_at at time zone 'Asia/Seoul')::date = today_kst)
    + (select count(*) from public.players where (created_at at time zone 'Asia/Seoul')::date = today_kst)
  into v_joined_today;

  select least(
    coalesce((select min((created_at at time zone 'Asia/Seoul')::date) from public.coach_members where status <> 'removed'), today_kst),
    coalesce((select min((created_at at time zone 'Asia/Seoul')::date) from public.players), today_kst),
    coalesce((select min(entry_date) from public.entries), today_kst)
  ) into min_day;

  if win_days = 0 then
    win_start := least(min_day, today_kst - 6);
  else
    win_start := today_kst - (win_days - 1);
  end if;

  -- 기간 내 신규 가입
  select count(*) into v_period_new_players
  from public.players
  where (created_at at time zone 'Asia/Seoul')::date between win_start and today_kst;

  select count(*) into v_period_new_coaches
  from public.coach_members
  where status <> 'removed'
    and (created_at at time zone 'Asia/Seoul')::date between win_start and today_kst;

  -- 기간 내 일지/피드백
  select
    count(*),
    count(distinct player_id)
  into v_period_entries, v_period_active_players
  from public.entries
  where entry_date between win_start and today_kst;

  select
    count(*),
    count(distinct coalesce(coach_user::text, nullif(trim(coach_name), ''), coach_code))
  into v_period_feedback, v_period_feedback_coaches
  from public.feedback f
  where (f.created_at at time zone 'Asia/Seoul')::date between win_start and today_kst;

  -- 일별 누적/신규 가입
  with days as (
    select generate_series(win_start, today_kst, interval '1 day')::date as d
  ),
  all_signups as (
    select (created_at at time zone 'Asia/Seoul')::date as d from public.coach_members where status <> 'removed'
    union all
    select (created_at at time zone 'Asia/Seoul')::date as d from public.players
  ),
  daily as (
    select d.d, count(s.d)::int as n
    from days d
    left join all_signups s on s.d = d.d
    group by d.d
    order by d.d
  ),
  base as (
    select count(*)::int as c from all_signups where d < win_start
  )
  select coalesce(json_agg(json_build_object(
    'day', to_char(x.d, 'YYYY-MM-DD'),
    'new_total', x.n,
    'cum_total', (select c from base) + x.running_n
  ) order by x.d), '[]'::json)
  into v_daily_signups
  from (
    select d, n, sum(n) over (order by d)::int as running_n from daily
  ) x;

  -- 일별 작성 일지
  with days as (
    select generate_series(win_start, today_kst, interval '1 day')::date as d
  ),
  daily as (
    select d.d, count(e.id)::int as n
    from days d
    left join public.entries e on e.entry_date = d.d
    group by d.d
    order by d.d
  )
  select coalesce(json_agg(json_build_object(
    'day', to_char(d, 'YYYY-MM-DD'),
    'entries', n
  ) order by d), '[]'::json)
  into v_daily_entries
  from daily;

  -- 팀별 익명 통계
  with team_rows as (
    select
      c.invite_code,
      case
        when char_length(trim(c.name)) <= 1 then '○ 코치 팀'
        else left(trim(c.name), 1) || repeat('○', least(greatest(char_length(trim(c.name)) - 1, 1), 3)) || ' 코치 팀'
      end as label,
      (select count(*)::int from public.players p where p.coach_code = c.invite_code) as total_players,
      (select count(distinct e.player_id)::int from public.entries e where e.coach_code = c.invite_code and e.entry_date between win_start and today_kst) as active_players,
      (select count(*)::int from public.entries e where e.coach_code = c.invite_code and e.entry_date between win_start and today_kst) as entries,
      (select count(*)::int from public.feedback f where f.coach_code = c.invite_code and (f.created_at at time zone 'Asia/Seoul')::date between win_start and today_kst) as feedback,
      (select max(e.entry_date) from public.entries e where e.coach_code = c.invite_code and e.entry_date between win_start and today_kst) as last_day
    from public.coaches c
  )
  select coalesce(json_agg(json_build_object(
    'label', label,
    'last_day', case when last_day is null then null else to_char(last_day, 'YYYY-MM-DD') end,
    'total_players', total_players,
    'active_players', active_players,
    'entries', entries,
    'feedback', feedback
  ) order by entries desc, total_players desc, label asc), '[]'::json)
  into v_teams_list
  from team_rows;

  return json_build_object(
    'generated_at', now(),
    'today', to_char(today_kst, 'YYYY-MM-DD'),
    'days', win_days,
    'totals', json_build_object(
      'teams', v_teams,
      'coaches', v_coaches,
      'players', v_players,
      'users', v_coaches + v_players,
      'joined_today', v_joined_today,
      'entries', v_entries,
      'feedback', v_feedback,
      'avg_entries_per_player', case when v_players > 0 then round(v_entries::numeric / v_players, 1) else 0 end
    ),
    'period', json_build_object(
      'new_players', v_period_new_players,
      'new_coaches', v_period_new_coaches,
      'new_users', v_period_new_players + v_period_new_coaches,
      'entries', v_period_entries,
      'active_players', v_period_active_players,
      'total_players', v_players,
      'feedback', v_period_feedback,
      'feedback_coaches', v_period_feedback_coaches
    ),
    'daily_signups', v_daily_signups,
    'daily_entries', v_daily_entries,
    'teams', v_teams_list
  );
end $$;

revoke all on function public.onpoint_stats(text, int) from public;
grant execute on function public.onpoint_stats(text, int) to anon, authenticated;

commit;
