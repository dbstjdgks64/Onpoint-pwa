-- ONPOINT 익명 집계 통계 RPC v3 (읽기 전용 · 비밀 키 SHA-256 검증)
-- 개인정보(이름·이메일·일지 본문·피드백 본문·UUID)는 반환하지 않고 숫자 집계와 익명 팀 표기만 반환합니다.
-- v2 응답 필드를 그대로 유지하면서 심화 운영 지표를 실시간 SELECT 집계로 추가합니다:
--   - 시간대별 활동(KST 0~23시) hourly
--   - 코치 피드백 응답 속도 분포 response_speed
--   - 일지 품질 & 컨디션 quality (top_tags 포함)
--   - 포지션 분포 및 활성화 positions
--   - 알림 × 접속환경 교차 env_push_cross
--   - 최근 24시간 푸시 로그 push_log_24h
--   - 팀별 퍼널 확장(개설일·알림 ON 선수·1인당 일지)
--   - 최근 7일 피드백 추이 daily_feedback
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
  cur_week text := to_char(now() at time zone 'Asia/Seoul', 'IYYY-"W"IW');
  min_day date;
  win_start date;
  win_days int;
  prev_start date;
  prev_end date;
  has_prev boolean := false;
  wk_start date := today_kst - 6;
  wk_prev_start date := today_kst - 13;
  wk_prev_end date := today_kst - 7;

  v_teams int;
  v_coaches int;
  v_players int;
  v_joined_today int;
  v_entries int;
  v_feedback int;

  -- 활성화 / 리텐션
  v_activated_players int;
  v_activation_rate numeric;
  v_wau_players int;
  v_wau_rate numeric;
  v_retained_2w int;

  -- 피드백 루프
  v_entries_with_feedback int;
  v_feedback_rate numeric;
  v_avg_response_hours numeric;
  v_pending_entries int;
  v_pending_over_48h int;
  v_feedback_received_players int;

  -- 기능 채택
  v_missions_total int;
  v_missions_done int;
  v_mission_rate numeric;
  v_reports_this_week int;
  v_report_week_rate numeric;
  v_push_users int;
  v_push_players int;
  v_push_coaches int;
  v_push_devices int;
  v_push_coverage_rate numeric;

  -- 기간 지표
  v_period_new_players int;
  v_period_new_coaches int;
  v_period_entries int;
  v_period_entries_with_fb int;
  v_period_active_players int;
  v_period_feedback int;
  v_period_feedback_coaches int;
  v_period_feedback_rate numeric;
  v_period_avg_response_hours numeric;

  -- 직전 동일 기간 지표
  v_prev_new_players int := 0;
  v_prev_new_coaches int := 0;
  v_prev_entries int := 0;
  v_prev_entries_with_fb int := 0;
  v_prev_active_players int := 0;
  v_prev_feedback int := 0;
  v_prev_feedback_rate numeric := 0;

  v_daily_signups json;
  v_daily_entries json;
  v_daily_feedback json;
  v_teams_list json;
  v_client_env json;

  -- 심화 지표
  v_hourly json;
  v_response_speed json;
  v_quality json;
  v_top_tags json;
  v_positions json;
  v_entries_per_active numeric;
  v_entries_hist json;
  v_mission_detail json;
  v_report_detail json;
  v_env_push json;
  v_push_log json;

  -- 응답 속도 임시 변수
  v_resp_n int;
  v_resp_min numeric;
  v_resp_p50 numeric;
  v_resp_avg numeric;
  v_resp_max numeric;
  v_resp_neg int;
  v_b1 int;
  v_b2 int;
  v_b3 int;
  v_b4 int;
  v_b5 int;
  v_resp_coaches int;
  v_resp_per_coach json;

  -- 접속환경 × 알림 교차 임시 변수
  v_env_total int := 0;
  v_env_coach int := 0;
  v_env_player int := 0;
  v_env_state json := '{}'::json;
  v_env_matrix json := '[]'::json;
  v_multi_device_users int := 0;
  v_active_players_with_push int := 0;

  -- 팀별 알림 ON 수 매핑 (coach_code -> n)
  v_team_push_players jsonb := '{}'::jsonb;
  v_team_push_coaches jsonb := '{}'::jsonb;

  -- 테스트/내부 팀 집계 제외: 지금 DB에 있는 해당 3개 팀의 고정 coach_code 목록만 사용합니다.
  -- (이름 문자열 비교는 하지 않으므로, 같은 이름으로 새로 가입한 팀은 새 코드를 받아 정상 집계됩니다)
  -- ONP041 = 윤○한(3자), ONP583 = 운○한, ONP977 = 운○
  excluded_codes constant text[] := array['ONP041', 'ONP583', 'ONP977'];
  excluded_user_ids uuid[];
  excluded_player_ids uuid[];
begin
  if encode(sha256(convert_to(coalesce(p_key, ''), 'UTF8')), 'hex') <> expected_hash then
    raise exception 'invalid stats key' using errcode = '42501';
  end if;

  -- 제외 팀에 현재 속한 코치·선수 계정(user_id)과 선수 ID 목록.
  -- 아래 모든 집계에서 이 목록과 excluded_codes 를 함께 제외합니다.
  select coalesce(array_agg(distinct u), array[]::uuid[]) into excluded_user_ids from (
    select user_id as u from public.coach_members where coach_code = any(excluded_codes)
    union
    select user_id as u from public.coaches where invite_code = any(excluded_codes)
    union
    select user_id as u from public.players where coach_code = any(excluded_codes)
  ) eu;
  select coalesce(array_agg(id), array[]::uuid[]) into excluded_player_ids
  from public.players where coach_code = any(excluded_codes);

  if p_days is null or p_days not in (0, 7, 30) then
    win_days := 0;
  else
    win_days := p_days;
  end if;

  select count(*) into v_teams from public.coaches where invite_code <> all(excluded_codes);
  select count(*) into v_coaches from public.coach_members where status <> 'removed' and coach_code <> all(excluded_codes);
  select count(*) into v_players from public.players where coach_code <> all(excluded_codes);
  select count(*) into v_entries from public.entries where coach_code <> all(excluded_codes) and player_id <> all(excluded_player_ids);
  select count(*) into v_feedback from public.feedback where coach_code <> all(excluded_codes) and player_id <> all(excluded_player_ids);

  select
    (select count(*) from public.coach_members where status <> 'removed' and coach_code <> all(excluded_codes) and (created_at at time zone 'Asia/Seoul')::date = today_kst)
    + (select count(*) from public.players where coach_code <> all(excluded_codes) and (created_at at time zone 'Asia/Seoul')::date = today_kst)
  into v_joined_today;

  select least(
    coalesce((select min((created_at at time zone 'Asia/Seoul')::date) from public.coach_members where status <> 'removed' and coach_code <> all(excluded_codes)), today_kst),
    coalesce((select min((created_at at time zone 'Asia/Seoul')::date) from public.players where coach_code <> all(excluded_codes)), today_kst),
    coalesce((select min(entry_date) from public.entries where coach_code <> all(excluded_codes) and player_id <> all(excluded_player_ids)), today_kst)
  ) into min_day;

  if win_days = 0 then
    win_start := least(min_day, today_kst - 6);
  else
    win_start := today_kst - (win_days - 1);
  end if;

  ---------------------------------------------------------------------------
  -- 전체 스냅샷 · 활성화 / 리텐션
  ---------------------------------------------------------------------------
  select count(distinct e.player_id) into v_activated_players
  from public.entries e
  where e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids);

  v_activation_rate := case when v_players > 0
    then round(100.0 * v_activated_players / v_players, 1) else 0 end;

  select count(distinct e.player_id) into v_wau_players
  from public.entries e
  where e.entry_date between wk_start and today_kst
    and e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids);

  v_wau_rate := case when v_players > 0
    then round(100.0 * v_wau_players / v_players, 1) else 0 end;

  select count(*) into v_retained_2w
  from (
    select e.player_id
    from public.entries e
    where e.entry_date between wk_prev_start and today_kst
      and e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
    group by e.player_id
    having bool_or(e.entry_date between wk_start and today_kst)
       and bool_or(e.entry_date between wk_prev_start and wk_prev_end)
  ) r;

  ---------------------------------------------------------------------------
  -- 피드백 루프 (전체 누적 / 현재 대기)
  ---------------------------------------------------------------------------
  select count(*) into v_entries_with_feedback
  from public.entries e
  where e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
    and exists (select 1 from public.feedback f where f.entry_id = e.id and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids));

  v_feedback_rate := case when v_entries > 0
    then round(100.0 * v_entries_with_feedback / v_entries, 1) else 0 end;

  select round(coalesce(avg(greatest(extract(epoch from (fb.first_at - e.created_at)) / 3600.0, 0)), 0)::numeric, 1)
  into v_avg_response_hours
  from public.entries e
  cross join lateral (
    select min(f.created_at) as first_at from public.feedback f where f.entry_id = e.id and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)
  ) fb
  where e.created_at is not null and fb.first_at is not null
    and e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids);

  select count(*) into v_pending_entries
  from public.entries e
  where e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
    and not exists (select 1 from public.feedback f where f.entry_id = e.id and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids));

  select count(*) into v_pending_over_48h
  from public.entries e
  where e.created_at < now() - interval '48 hours'
    and e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
    and not exists (select 1 from public.feedback f where f.entry_id = e.id and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids));

  select count(distinct e.player_id) into v_feedback_received_players
  from public.entries e
  where e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
    and exists (select 1 from public.feedback f where f.entry_id = e.id and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids));

  ---------------------------------------------------------------------------
  -- 기능 채택: 미션 · 주간 리포트 · 알림 구독
  ---------------------------------------------------------------------------
  select
    count(*),
    count(*) filter (where f.mission_done)
  into v_missions_total, v_missions_done
  from public.feedback f
  where char_length(trim(coalesce(f.mission, ''))) > 0
    and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids);

  v_mission_rate := case when v_missions_total > 0
    then round(100.0 * v_missions_done / v_missions_total, 1) else 0 end;

  select count(distinct rc.player_id) into v_reports_this_week
  from public.report_checks rc
  where rc.week_key = cur_week
    and rc.coach_code <> all(excluded_codes) and rc.player_id <> all(excluded_player_ids);

  v_report_week_rate := case when v_players > 0
    then round(100.0 * v_reports_this_week / v_players, 1) else 0 end;

  v_push_users := 0;
  v_push_players := 0;
  v_push_coaches := 0;
  v_push_devices := 0;
  if to_regclass('private.push_devices') is not null then
    execute 'select count(distinct d.user_id), count(*) from private.push_devices d where d.user_id <> all($1)'
      into v_push_users, v_push_devices using excluded_user_ids;
    execute 'select count(distinct p.id) from public.players p join private.push_devices d on d.user_id = p.user_id where p.coach_code <> all($1) and d.user_id <> all($2)'
      into v_push_players using excluded_codes, excluded_user_ids;
    execute 'select count(distinct m.user_id) from public.coach_members m join private.push_devices d on d.user_id = m.user_id where m.status <> ''removed'' and m.coach_code <> all($1) and d.user_id <> all($2)'
      into v_push_coaches using excluded_codes, excluded_user_ids;
    execute 'select count(*) from (select d.user_id from private.push_devices d where d.user_id <> all($1) group by d.user_id having count(*) > 1) x'
      into v_multi_device_users using excluded_user_ids;
    execute 'select count(distinct p.id) from public.entries e join public.players p on p.id = e.player_id join private.push_devices d on d.user_id = p.user_id
             where e.coach_code <> all($1) and e.player_id <> all($2) and e.entry_date between $3 and $4'
      into v_active_players_with_push using excluded_codes, excluded_player_ids, win_start, today_kst;
    execute 'select coalesce(jsonb_object_agg(coach_code, n), ''{}''::jsonb) from (
               select p.coach_code, count(distinct p.id)::int n from public.players p join private.push_devices d on d.user_id = p.user_id
               where p.coach_code <> all($1) and d.user_id <> all($2) group by p.coach_code) x'
      into v_team_push_players using excluded_codes, excluded_user_ids;
    execute 'select coalesce(jsonb_object_agg(coach_code, n), ''{}''::jsonb) from (
               select m.coach_code, count(distinct m.user_id)::int n from public.coach_members m join private.push_devices d on d.user_id = m.user_id
               where m.status <> ''removed'' and m.coach_code <> all($1) and d.user_id <> all($2) group by m.coach_code) x'
      into v_team_push_coaches using excluded_codes, excluded_user_ids;
  end if;

  v_push_coverage_rate := case when (v_coaches + v_players) > 0
    then round(100.0 * least(v_push_users, v_coaches + v_players) / (v_coaches + v_players), 1) else 0 end;

  ---------------------------------------------------------------------------
  -- 접속 환경 (홈 화면 추가 vs 웹 브라우저). 마이그레이션 전에는 항상 0으로 안전하게 반환
  ---------------------------------------------------------------------------
  v_client_env := json_build_object(
    'tracked_users', 0,
    'standalone_users', 0,
    'browser_users', 0,
    'standalone_rate', 0,
    'ios_users', 0,
    'android_users', 0
  );
  if to_regclass('public.user_client_env') is not null then
    execute $q$
      select json_build_object(
        'tracked_users', count(*),
        'standalone_users', count(*) filter (where install_mode = 'standalone'),
        'browser_users', count(*) filter (where install_mode = 'browser'),
        'standalone_rate', case when count(*) > 0
          then round(100.0 * count(*) filter (where install_mode = 'standalone') / count(*), 1) else 0 end,
        'ios_users', count(*) filter (where os = 'ios'),
        'android_users', count(*) filter (where os = 'android')
      )
      from public.user_client_env
      where user_id <> all($1)
    $q$ into v_client_env using excluded_user_ids;

    execute $q$
      select count(*),
        count(*) filter (where role = 'coach'),
        count(*) filter (where role = 'player'),
        json_build_object(
          'on', count(*) filter (where push_state = 'on'),
          'install', count(*) filter (where push_state = 'install'),
          'none', count(*) filter (where push_state = 'none'),
          'off', count(*) filter (where push_state = 'off'),
          'denied', count(*) filter (where push_state = 'denied')
        )
      from public.user_client_env
      where user_id <> all($1)
    $q$ into v_env_total, v_env_coach, v_env_player, v_env_state using excluded_user_ids;

    if to_regclass('private.push_devices') is not null then
      execute $q$
        with d as (select distinct user_id from private.push_devices where user_id <> all($1)),
        env as (select e.install_mode, e.os, e.user_id from public.user_client_env e where e.user_id <> all($1))
        select coalesce(json_agg(json_build_object(
          'install_mode', install_mode, 'os', os, 'users', users, 'push_on', push_on
        ) order by case install_mode when 'standalone' then 0 else 1 end,
                   case os when 'ios' then 0 when 'android' then 1 else 2 end), '[]'::json)
        from (
          select env.install_mode, env.os, count(*)::int users,
                 count(*) filter (where d.user_id is not null)::int push_on
          from env left join d on d.user_id = env.user_id
          group by 1, 2
        ) x
      $q$ into v_env_matrix using excluded_user_ids;
    else
      execute $q$
        select coalesce(json_agg(json_build_object(
          'install_mode', install_mode, 'os', os, 'users', users, 'push_on', 0
        ) order by case install_mode when 'standalone' then 0 else 1 end,
                   case os when 'ios' then 0 when 'android' then 1 else 2 end), '[]'::json)
        from (
          select install_mode, os, count(*)::int users
          from public.user_client_env where user_id <> all($1)
          group by 1, 2
        ) x
      $q$ into v_env_matrix using excluded_user_ids;
    end if;

  end if;

  v_env_push := json_build_object(
    'env_total', v_env_total,
    'by_role', json_build_object('coach', v_env_coach, 'player', v_env_player),
    'untracked', json_build_object(
      'players', greatest(v_players - v_env_player, 0),
      'coaches', greatest(v_coaches - v_env_coach, 0),
      'total', greatest((v_coaches + v_players) - v_env_total, 0)
    ),
    'push_state', v_env_state,
    'matrix', v_env_matrix,
    'role_push', json_build_array(
      json_build_object('role', 'player', 'users', v_players, 'push_on', v_push_players,
        'rate_pct', case when v_players > 0 then round(100.0 * v_push_players / v_players, 1) else 0 end,
        'untracked', greatest(v_players - v_env_player, 0)),
      json_build_object('role', 'coach', 'users', v_coaches, 'push_on', v_push_coaches,
        'rate_pct', case when v_coaches > 0 then round(100.0 * v_push_coaches / v_coaches, 1) else 0 end,
        'untracked', greatest(v_coaches - v_env_coach, 0))
    ),
    'devices_total', v_push_devices,
    'device_users', v_push_users,
    'multi_device_users', v_multi_device_users,
    'active_players_with_push', v_active_players_with_push
  );

  ---------------------------------------------------------------------------
  -- 최근 24시간 푸시 로그 집계 (private.push_log, 없으면 0)
  ---------------------------------------------------------------------------
  v_push_log := json_build_object('entry', 0, 'feedback', 0, 'test', 0, 'join', 0, 'total', 0);
  if to_regclass('private.push_log') is not null then
    execute $q$
      select json_build_object(
        'entry', count(*) filter (where kind = 'entry'),
        'feedback', count(*) filter (where kind = 'feedback'),
        'test', count(*) filter (where kind = 'test'),
        'join', count(*) filter (where kind = 'join'),
        'total', count(*)
      )
      from private.push_log
      where at >= now() - interval '24 hours'
    $q$ into v_push_log;
  end if;

  ---------------------------------------------------------------------------
  -- 기간 내 지표
  ---------------------------------------------------------------------------
  select count(*) into v_period_new_players
  from public.players
  where coach_code <> all(excluded_codes)
    and (created_at at time zone 'Asia/Seoul')::date between win_start and today_kst;

  select count(*) into v_period_new_coaches
  from public.coach_members
  where status <> 'removed'
    and coach_code <> all(excluded_codes)
    and (created_at at time zone 'Asia/Seoul')::date between win_start and today_kst;

  select
    count(*),
    count(distinct e.player_id),
    count(*) filter (where exists (select 1 from public.feedback f where f.entry_id = e.id and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)))
  into v_period_entries, v_period_active_players, v_period_entries_with_fb
  from public.entries e
  where e.entry_date between win_start and today_kst
    and e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids);

  v_period_feedback_rate := case when v_period_entries > 0
    then round(100.0 * v_period_entries_with_fb / v_period_entries, 1) else 0 end;

  select round(coalesce(avg(greatest(extract(epoch from (fb.first_at - e.created_at)) / 3600.0, 0)), 0)::numeric, 1)
  into v_period_avg_response_hours
  from public.entries e
  cross join lateral (
    select min(f.created_at) as first_at from public.feedback f where f.entry_id = e.id and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)
  ) fb
  where e.entry_date between win_start and today_kst
    and e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
    and e.created_at is not null and fb.first_at is not null;

  select
    count(*),
    count(distinct coalesce(coach_user::text, nullif(trim(coach_name), ''), coach_code))
  into v_period_feedback, v_period_feedback_coaches
  from public.feedback f
  where f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)
    and (f.created_at at time zone 'Asia/Seoul')::date between win_start and today_kst;

  ---------------------------------------------------------------------------
  -- 직전 동일 기간 (7일 / 30일일 때만)
  ---------------------------------------------------------------------------
  if win_days in (7, 30) then
    has_prev := true;
    prev_end := win_start - 1;
    prev_start := prev_end - (win_days - 1);

    select count(*) into v_prev_new_players
    from public.players
    where coach_code <> all(excluded_codes)
      and (created_at at time zone 'Asia/Seoul')::date between prev_start and prev_end;

    select count(*) into v_prev_new_coaches
    from public.coach_members
    where status <> 'removed'
      and coach_code <> all(excluded_codes)
      and (created_at at time zone 'Asia/Seoul')::date between prev_start and prev_end;

    select
      count(*),
      count(distinct e.player_id),
      count(*) filter (where exists (select 1 from public.feedback f where f.entry_id = e.id and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)))
    into v_prev_entries, v_prev_active_players, v_prev_entries_with_fb
    from public.entries e
    where e.entry_date between prev_start and prev_end
      and e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids);

    v_prev_feedback_rate := case when v_prev_entries > 0
      then round(100.0 * v_prev_entries_with_fb / v_prev_entries, 1) else 0 end;

    select count(*) into v_prev_feedback
    from public.feedback f
    where f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)
      and (f.created_at at time zone 'Asia/Seoul')::date between prev_start and prev_end;
  end if;

  ---------------------------------------------------------------------------
  -- 일별 누적/신규 가입
  ---------------------------------------------------------------------------
  with days as (
    select generate_series(win_start, today_kst, interval '1 day')::date as d
  ),
  all_signups as (
    select (created_at at time zone 'Asia/Seoul')::date as d from public.coach_members where status <> 'removed' and coach_code <> all(excluded_codes)
    union all
    select (created_at at time zone 'Asia/Seoul')::date as d from public.players where coach_code <> all(excluded_codes)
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

  ---------------------------------------------------------------------------
  -- 일별 작성 일지
  ---------------------------------------------------------------------------
  with days as (
    select generate_series(win_start, today_kst, interval '1 day')::date as d
  ),
  daily as (
    select d.d, count(e.id)::int as n
    from days d
    left join public.entries e on e.entry_date = d.d
      and e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
    group by d.d
    order by d.d
  )
  select coalesce(json_agg(json_build_object(
    'day', to_char(d, 'YYYY-MM-DD'),
    'entries', n
  ) order by d), '[]'::json)
  into v_daily_entries
  from daily;

  ---------------------------------------------------------------------------
  -- 일별 피드백 (생성일 KST 기준)
  ---------------------------------------------------------------------------
  with days as (
    select generate_series(win_start, today_kst, interval '1 day')::date as d
  ),
  daily as (
    select d.d, count(f.id)::int as n
    from days d
    left join public.feedback f
      on (f.created_at at time zone 'Asia/Seoul')::date = d.d
     and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)
    group by d.d
    order by d.d
  )
  select coalesce(json_agg(json_build_object(
    'day', to_char(d, 'YYYY-MM-DD'),
    'feedback', n
  ) order by d), '[]'::json)
  into v_daily_feedback
  from daily;

  ---------------------------------------------------------------------------
  -- 1. 시간대별 활동 패턴 (KST 0~23시)
  ---------------------------------------------------------------------------
  with eh as (
    select extract(hour from (e.created_at at time zone 'Asia/Seoul'))::int as h, count(*)::int as n
    from public.entries e
    where e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
      and (e.created_at at time zone 'Asia/Seoul')::date between win_start and today_kst
    group by 1
  ),
  fh as (
    select extract(hour from (f.created_at at time zone 'Asia/Seoul'))::int as h, count(*)::int as n
    from public.feedback f
    where f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)
      and (f.created_at at time zone 'Asia/Seoul')::date between win_start and today_kst
    group by 1
  )
  select json_build_object(
    'entries_by_hour', (
      select coalesce(json_agg(coalesce(eh.n, 0) order by g.h), '[]'::json)
      from generate_series(0, 23) as g(h) left join eh on eh.h = g.h
    ),
    'feedback_by_hour', (
      select coalesce(json_agg(coalesce(fh.n, 0) order by g.h), '[]'::json)
      from generate_series(0, 23) as g(h) left join fh on fh.h = g.h
    ),
    'entries_total', (select coalesce(sum(n), 0) from eh),
    'feedback_total', (select coalesce(sum(n), 0) from fh)
  ) into v_hourly;

  ---------------------------------------------------------------------------
  -- 2. 코치 피드백 응답 속도 분포 (일지 작성 → 첫 피드백)
  ---------------------------------------------------------------------------
  v_resp_n := 0;
  v_resp_min := 0; v_resp_p50 := 0; v_resp_avg := 0; v_resp_max := 0;
  v_resp_neg := 0; v_b1 := 0; v_b2 := 0; v_b3 := 0; v_b4 := 0; v_b5 := 0;
  select
    count(*),
    round(min(r.h), 2),
    round((percentile_cont(0.5) within group (order by r.h))::numeric, 2),
    round(avg(r.h), 2),
    round(max(r.h), 2),
    count(*) filter (where r.raw_h < 0),
    count(*) filter (where r.h <= 1),
    count(*) filter (where r.h > 1 and r.h <= 3),
    count(*) filter (where r.h > 3 and r.h <= 6),
    count(*) filter (where r.h > 6 and r.h <= 12),
    count(*) filter (where r.h > 12)
  into v_resp_n, v_resp_min, v_resp_p50, v_resp_avg, v_resp_max, v_resp_neg,
       v_b1, v_b2, v_b3, v_b4, v_b5
  from (
    select (extract(epoch from (fb.first_at - e.created_at)) / 3600.0)::numeric as raw_h,
           greatest((extract(epoch from (fb.first_at - e.created_at)) / 3600.0)::numeric, 0) as h
    from public.entries e
    cross join lateral (
      select min(f.created_at) as first_at from public.feedback f
      where f.entry_id = e.id and f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)
    ) fb
    where e.created_at is not null and fb.first_at is not null
      and e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
      and (e.created_at at time zone 'Asia/Seoul')::date between win_start and today_kst
  ) r;

  if v_resp_n is null then
    v_resp_n := 0; v_resp_min := 0; v_resp_p50 := 0; v_resp_avg := 0; v_resp_max := 0;
    v_resp_neg := 0; v_b1 := 0; v_b2 := 0; v_b3 := 0; v_b4 := 0; v_b5 := 0;
  end if;

  select count(distinct coalesce(f.coach_user::text, nullif(trim(f.coach_name), ''), f.coach_code))
  into v_resp_coaches
  from public.feedback f
  where f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)
    and (f.created_at at time zone 'Asia/Seoul')::date between win_start and today_kst;

  select coalesce(json_agg(n order by n desc), '[]'::json) into v_resp_per_coach
  from (
    select count(*)::int n
    from public.feedback f
    where f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)
      and (f.created_at at time zone 'Asia/Seoul')::date between win_start and today_kst
    group by coalesce(f.coach_user::text, nullif(trim(f.coach_name), ''), f.coach_code)
  ) x;

  v_response_speed := json_build_object(
    'n', v_resp_n,
    'min_h', v_resp_min,
    'p50_h', v_resp_p50,
    'avg_h', v_resp_avg,
    'max_h', v_resp_max,
    'negative_raw', v_resp_neg,
    'buckets', json_build_array(
      json_build_object('label', '≤1시간', 'key', 'le1', 'n', v_b1, 'pct', case when v_resp_n > 0 then round(100.0 * v_b1 / v_resp_n, 1) else 0 end),
      json_build_object('label', '1~3시간', 'key', '1to3', 'n', v_b2, 'pct', case when v_resp_n > 0 then round(100.0 * v_b2 / v_resp_n, 1) else 0 end),
      json_build_object('label', '3~6시간', 'key', '3to6', 'n', v_b3, 'pct', case when v_resp_n > 0 then round(100.0 * v_b3 / v_resp_n, 1) else 0 end),
      json_build_object('label', '6~12시간', 'key', '6to12', 'n', v_b4, 'pct', case when v_resp_n > 0 then round(100.0 * v_b4 / v_resp_n, 1) else 0 end),
      json_build_object('label', '12시간+', 'key', 'gt12', 'n', v_b5, 'pct', case when v_resp_n > 0 then round(100.0 * v_b5 / v_resp_n, 1) else 0 end)
    ),
    'active_coaches', v_resp_coaches,
    'per_coach_counts', v_resp_per_coach
  );

  ---------------------------------------------------------------------------
  -- 3. 일지 품질 & 컨디션
  ---------------------------------------------------------------------------
  with base as (
    select
      e.kind,
      case when (e.data->>'condition') ~ '^[1-5]$' then (e.data->>'condition')::int end as cond,
      coalesce(e.data->>'todayTraining', '') as f1,
      coalesce(e.data->>'receivedFeedback', '') as f2,
      coalesce(e.data->>'myThought', '') as f3,
      coalesce(e.data->>'selfFeedback', '') as f4,
      case when jsonb_typeof(e.data->'minutes') = 'number' then (e.data->>'minutes')::numeric end as minutes,
      case when jsonb_typeof(e.data->'boardImages') = 'array' then jsonb_array_length(e.data->'boardImages') else 0 end as board_arr,
      case when jsonb_typeof(e.data->'boardImage') = 'string' then char_length(e.data->>'boardImage') else 0 end as board_len,
      case when jsonb_typeof(e.data->'scores') = 'object' then e.data->'scores' else '{}'::jsonb end as scores
    from public.entries e
    where e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
      and e.entry_date between win_start and today_kst
  ),
  b as (
    select *,
      char_length(trim(f1)) as l1,
      char_length(trim(f2)) as l2,
      char_length(trim(f3)) as l3,
      char_length(trim(f4)) as l4
    from base
  ),
  sc as (
    select b.*,
      case when (scores->>'phys') ~ '^[1-5](\.[0-9]+)?$' then (scores->>'phys')::numeric end as sc_phys,
      case when (scores->>'mental') ~ '^[1-5](\.[0-9]+)?$' then (scores->>'mental')::numeric end as sc_mental,
      case when (scores->>'tech') ~ '^[1-5](\.[0-9]+)?$' then (scores->>'tech')::numeric end as sc_tech,
      case when (scores->>'tact') ~ '^[1-5](\.[0-9]+)?$' then (scores->>'tact')::numeric end as sc_tact
    from b
  )
  select json_build_object(
    'n', count(*),
    'kind_training', count(*) filter (where kind = 'training'),
    'kind_match', count(*) filter (where kind = 'match'),
    'condition_dist', json_build_object(
      '1', count(*) filter (where cond = 1),
      '2', count(*) filter (where cond = 2),
      '3', count(*) filter (where cond = 3),
      '4', count(*) filter (where cond = 4),
      '5', count(*) filter (where cond = 5)
    ),
    'condition_avg', round(coalesce(avg(cond), 0)::numeric, 2),
    'avg_chars', round(coalesce(avg(l1 + l2 + l3 + l4), 0)::numeric, 1),
    'min_chars', coalesce(min(l1 + l2 + l3 + l4), 0),
    'max_chars', coalesce(max(l1 + l2 + l3 + l4), 0),
    'fields', json_build_object(
      'todayTraining', json_build_object(
        'nonempty', count(*) filter (where l1 > 0), 'empty', count(*) filter (where l1 = 0),
        'empty_pct', round(100.0 * count(*) filter (where l1 = 0) / nullif(count(*), 0), 1),
        'avg_len_nonempty', round(coalesce(avg(l1) filter (where l1 > 0), 0)::numeric, 1)),
      'receivedFeedback', json_build_object(
        'nonempty', count(*) filter (where l2 > 0), 'empty', count(*) filter (where l2 = 0),
        'empty_pct', round(100.0 * count(*) filter (where l2 = 0) / nullif(count(*), 0), 1),
        'avg_len_nonempty', round(coalesce(avg(l2) filter (where l2 > 0), 0)::numeric, 1)),
      'myThought', json_build_object(
        'nonempty', count(*) filter (where l3 > 0), 'empty', count(*) filter (where l3 = 0),
        'empty_pct', round(100.0 * count(*) filter (where l3 = 0) / nullif(count(*), 0), 1),
        'avg_len_nonempty', round(coalesce(avg(l3) filter (where l3 > 0), 0)::numeric, 1)),
      'selfFeedback', json_build_object(
        'nonempty', count(*) filter (where l4 > 0), 'empty', count(*) filter (where l4 = 0),
        'empty_pct', round(100.0 * count(*) filter (where l4 = 0) / nullif(count(*), 0), 1),
        'avg_len_nonempty', round(coalesce(avg(l4) filter (where l4 > 0), 0)::numeric, 1))
    ),
    'all3_reflection_empty_and_no_scores', count(*) filter (
      where l2 = 0 and l3 = 0 and l4 = 0
        and sc_phys is null and sc_mental is null and sc_tech is null and sc_tact is null
    ),
    'board_count', count(*) filter (where board_arr > 0 or board_len > 0),
    'avg_minutes', round(coalesce(avg(minutes), 0)::numeric, 1),
    'scores_avg', json_build_object(
      'phys', round(coalesce(avg(sc_phys), 0)::numeric, 2),
      'mental', round(coalesce(avg(sc_mental), 0)::numeric, 2),
      'tech', round(coalesce(avg(sc_tech), 0)::numeric, 2),
      'tact', round(coalesce(avg(sc_tact), 0)::numeric, 2),
      'n', count(*) filter (where sc_phys is not null or sc_mental is not null or sc_tech is not null or sc_tact is not null)
    )
  ) into v_quality
  from sc;

  with base as (
    select case when jsonb_typeof(e.data->'tags') = 'array' then e.data->'tags' else '[]'::jsonb end as tags
    from public.entries e
    where e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
      and e.entry_date between win_start and today_kst
  )
  select coalesce(json_agg(json_build_object('tag', tag, 'n', n) order by n desc, tag), '[]'::json)
  into v_top_tags
  from (
    select t.val#>>'{}' as tag, count(*)::int as n
    from base
    cross join lateral jsonb_array_elements(base.tags) t(val)
    where jsonb_typeof(t.val) = 'string' and char_length(trim(t.val#>>'{}')) > 0
    group by 1
    order by n desc, tag
    limit 8
  ) x;

  v_quality := (v_quality::jsonb || jsonb_build_object('top_tags', v_top_tags))::json;

  ---------------------------------------------------------------------------
  -- 4. 포지션 분포 및 활성화
  ---------------------------------------------------------------------------
  with pl as (
    select p.id, p.position from public.players p where p.coach_code <> all(excluded_codes)
  ),
  en as (
    select e.player_id, count(*)::int as n
    from public.entries e
    where e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
      and e.entry_date between win_start and today_kst
    group by e.player_id
  ),
  agg as (
    select pl.position as pos,
      count(*)::int as players,
      count(en.player_id)::int as active_players,
      coalesce(sum(en.n), 0)::int as entries
    from pl left join en on en.player_id = pl.id
    group by pl.position
  )
  select coalesce(json_agg(json_build_object(
    'pos', pos,
    'players', players,
    'active_players', active_players,
    'entries', entries,
    'activation_pct', case when players > 0 then round(100.0 * active_players / players, 1) else 0 end,
    'avg_entries', case when active_players > 0 then round(entries::numeric / active_players, 1) else 0 end
  ) order by case pos when 'MF' then 0 when 'DF' then 1 when 'FW' then 2 when 'GK' then 3 else 4 end, pos), '[]'::json)
  into v_positions
  from agg;

  select round(coalesce(count(*)::numeric / nullif(count(distinct e.player_id), 0), 0), 2)
  into v_entries_per_active
  from public.entries e
  where e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
    and e.entry_date between win_start and today_kst;

  with per as (
    select e.player_id, count(*)::int as n
    from public.entries e
    where e.coach_code <> all(excluded_codes) and e.player_id <> all(excluded_player_ids)
      and e.entry_date between win_start and today_kst
    group by e.player_id
  )
  select coalesce(json_agg(json_build_object('entries', n, 'players', c) order by n), '[]'::json)
  into v_entries_hist
  from (select n, count(*)::int as c from per group by n) x;

  ---------------------------------------------------------------------------
  -- 5. 미션 · 피드백 상세
  ---------------------------------------------------------------------------
  with fb as (
    select
      char_length(trim(coalesce(f.comment, ''))) as lc,
      char_length(trim(coalesce(f.drill, ''))) as ld,
      char_length(trim(coalesce(f.mission, ''))) as lm,
      f.mission_done,
      f.mission_done_at
    from public.feedback f
    where f.coach_code <> all(excluded_codes) and f.player_id <> all(excluded_player_ids)
      and (f.created_at at time zone 'Asia/Seoul')::date between win_start and today_kst
  )
  select json_build_object(
    'feedback_total', count(*),
    'comment_nonempty', count(*) filter (where lc > 0),
    'drill_nonempty', count(*) filter (where ld > 0),
    'mission_nonempty', count(*) filter (where lm > 0),
    'mission_pct', round(100.0 * count(*) filter (where lm > 0) / nullif(count(*), 0), 1),
    'mission_done', count(*) filter (where mission_done),
    'mission_done_with_mission', count(*) filter (where mission_done and lm > 0),
    'mission_done_at', count(*) filter (where mission_done_at is not null),
    'comment_avg_len_nonempty', round(coalesce(avg(lc) filter (where lc > 0), 0)::numeric, 1),
    'mission_avg_len_nonempty', round(coalesce(avg(lm) filter (where lm > 0), 0)::numeric, 1)
  ) into v_mission_detail
  from fb;

  select json_build_object(
    'total', count(*),
    'this_week', count(*) filter (where week_key = cur_week)
  ) into v_report_detail
  from public.report_checks
  where coach_code <> all(excluded_codes) and player_id <> all(excluded_player_ids);

  ---------------------------------------------------------------------------
  -- 팀별 익명 통계 + 건강도
  ---------------------------------------------------------------------------
  with team_rows as (
    select
      c.invite_code,
      (c.created_at at time zone 'Asia/Seoul')::date as team_created_day,
      case
        when char_length(trim(c.name)) <= 1 then '○ 코치 팀'
        when char_length(trim(c.name)) = 2 then left(trim(c.name), 1) || '○ 코치 팀'
        when char_length(trim(c.name)) = 3 then left(trim(c.name), 1) || '○' || right(trim(c.name), 1) || ' 코치 팀'
        else
          left(trim(c.name), greatest(1, ((char_length(trim(c.name)) - 1) / 2)))
          || '○'
          || substr(trim(c.name), greatest(1, ((char_length(trim(c.name)) - 1) / 2)) + 2)
          || ' 코치 팀'
      end as label,
      (select count(*)::int from public.coach_members m where m.coach_code = c.invite_code and m.status <> 'removed') as coaches,
      (select count(*)::int from public.players p where p.coach_code = c.invite_code) as total_players,
      (select count(distinct e.player_id)::int from public.entries e where e.coach_code = c.invite_code and e.entry_date between win_start and today_kst) as active_players,
      (select count(*)::int from public.entries e where e.coach_code = c.invite_code and e.entry_date between win_start and today_kst) as entries,
      (select count(*)::int from public.feedback f where f.coach_code = c.invite_code and (f.created_at at time zone 'Asia/Seoul')::date between win_start and today_kst) as feedback,
      (select max(e.entry_date) from public.entries e where e.coach_code = c.invite_code and e.entry_date between win_start and today_kst) as last_day,
      (select max(e.entry_date) from public.entries e where e.coach_code = c.invite_code) as last_active_day,
      (select count(distinct e.player_id)::int from public.entries e where e.coach_code = c.invite_code) as activated_players,
      (select count(distinct e.player_id)::int from public.entries e where e.coach_code = c.invite_code and e.entry_date between wk_start and today_kst) as wau_players,
      (select count(*)::int from public.entries e where e.coach_code = c.invite_code and e.entry_date between wk_start and today_kst) as entries_7d,
      (select count(*)::int from public.entries e where e.coach_code = c.invite_code and not exists (select 1 from public.feedback f where f.entry_id = e.id)) as pending_entries,
      (select count(*)::int from public.entries e where e.coach_code = c.invite_code and e.created_at < now() - interval '48 hours' and not exists (select 1 from public.feedback f where f.entry_id = e.id)) as pending_over_48h,
      (select count(*)::int from public.entries e where e.coach_code = c.invite_code) as total_entries,
      (select count(*)::int from public.entries e where e.coach_code = c.invite_code and exists (select 1 from public.feedback f where f.entry_id = e.id)) as entries_with_feedback,
      (select count(*)::int from public.feedback f where f.coach_code = c.invite_code) as total_feedback
    from public.coaches c
    where c.invite_code <> all(excluded_codes)
  ),
  team_scored as (
    select tr.*,
      case when tr.total_players > 0 then round(100.0 * tr.activated_players / tr.total_players, 1) else 0 end as activation_rate,
      case when tr.total_entries > 0 then round(100.0 * tr.entries_with_feedback / tr.total_entries, 1) else 0 end as feedback_rate,
      (today_kst - coalesce(tr.last_active_day, tr.team_created_day)) as days_since_active
    from team_rows tr
  ),
  team_status as (
    select ts.*,
      case
        when ts.pending_over_48h > 0 or (ts.total_players > 0 and ts.days_since_active >= 7) then 'alert'
        when ts.pending_entries > 0 then 'pending'
        else 'healthy'
      end as status
    from team_scored ts
  )
  select coalesce(json_agg(json_build_object(
    'label', label,
    'status', status,
    'created_date', to_char(team_created_day, 'YYYY-MM-DD'),
    'coaches', coaches,
    'players', total_players,
    'total_players', total_players,
    'active_players', active_players,
    'activated_players', activated_players,
    'activation_rate', activation_rate,
    'activation_pct', case when total_players > 0 then round(100.0 * activated_players / total_players, 1) else null end,
    'wau_players', wau_players,
    'entries', entries,
    'entries_7d', entries_7d,
    'feedback', feedback,
    'feedback_rate', feedback_rate,
    'pending_entries', pending_entries,
    'pending_over_48h', pending_over_48h,
    'push_on_players', coalesce((v_team_push_players->>invite_code)::int, 0),
    'push_on_coaches', coalesce((v_team_push_coaches->>invite_code)::int, 0),
    'avg_entries', case when active_players > 0 then round(entries::numeric / active_players, 2) else null end,
    'last_day', case when last_day is null then null else to_char(last_day, 'YYYY-MM-DD') end,
    'last_active_day', case when last_active_day is null then null else to_char(last_active_day, 'YYYY-MM-DD') end,
    'days_since_active', days_since_active
  ) order by
    case status when 'alert' then 0 when 'pending' then 1 else 2 end,
    pending_over_48h desc,
    pending_entries desc,
    wau_players desc,
    total_players desc,
    label asc), '[]'::json)
  into v_teams_list
  from team_status;

  return json_build_object(
    'generated_at', now(),
    'generated_at_kst', to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD HH24:MI'),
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
      'avg_entries_per_player', case when v_players > 0 then round(v_entries::numeric / v_players, 1) else 0 end,
      'activated_players', v_activated_players,
      'activation_rate', v_activation_rate,
      'wau_players', v_wau_players,
      'wau_rate', v_wau_rate,
      'retained_2w_players', v_retained_2w,
      'feedback_rate', v_feedback_rate,
      'avg_response_hours', v_avg_response_hours,
      'pending_entries', v_pending_entries,
      'pending_over_48h', v_pending_over_48h,
      'feedback_received_players', v_feedback_received_players,
      'missions_total', v_missions_total,
      'missions_done', v_missions_done,
      'mission_rate', v_mission_rate,
      'reports_sent_this_week', v_reports_this_week,
      'report_week_key', cur_week,
      'report_week_rate', v_report_week_rate,
      'push_players', v_push_players,
      'push_coaches', v_push_coaches,
      'push_devices', v_push_devices,
      'push_coverage_rate', v_push_coverage_rate
    ),
    'period', json_build_object(
      'new_players', v_period_new_players,
      'new_coaches', v_period_new_coaches,
      'new_users', v_period_new_players + v_period_new_coaches,
      'entries', v_period_entries,
      'active_players', v_period_active_players,
      'total_players', v_players,
      'feedback', v_period_feedback,
      'feedback_coaches', v_period_feedback_coaches,
      'period_feedback_rate', v_period_feedback_rate,
      'avg_response_hours', v_period_avg_response_hours,
      'prev_new_players', case when has_prev then v_prev_new_players else null end,
      'prev_new_coaches', case when has_prev then v_prev_new_coaches else null end,
      'prev_new_users', case when has_prev then v_prev_new_players + v_prev_new_coaches else null end,
      'prev_entries', case when has_prev then v_prev_entries else null end,
      'prev_active_players', case when has_prev then v_prev_active_players else null end,
      'prev_feedback', case when has_prev then v_prev_feedback else null end,
      'prev_feedback_rate', case when has_prev then v_prev_feedback_rate else null end
    ),
    'daily_signups', v_daily_signups,
    'daily_entries', v_daily_entries,
    'daily_feedback', v_daily_feedback,
    'teams', v_teams_list,
    'client_env', v_client_env,
    'hourly', v_hourly,
    'response_speed', v_response_speed,
    'quality', v_quality,
    'positions', v_positions,
    'entries_per_active_player', coalesce(v_entries_per_active, 0),
    'entries_per_player_hist', v_entries_hist,
    'mission_detail', v_mission_detail,
    'report_checks', v_report_detail,
    'env_push_cross', v_env_push,
    'push_log_24h', v_push_log
  );
end $$;

revoke all on function public.onpoint_stats(text, int) from public;
grant execute on function public.onpoint_stats(text, int) to anon, authenticated;

commit;
