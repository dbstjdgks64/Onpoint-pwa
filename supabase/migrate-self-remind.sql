-- ONPOINT v44: 매일 17:00(KST) "어제 작성한 피드백" 자가 피드백 알림.
-- 지금 쓰는 프로젝트의 SQL Editor에서 전체를 한 번 실행하세요. 여러 번 실행해도 됩니다.
-- 기록, 피드백, 계정, 기존 알림 설정은 지우지 않습니다.
--
-- 추가되는 것:
--   1) private.push_cron        : 서버(예약 작업)에서만 쓰는 발송 열쇠
--   2) public.push_cron_secret  : 그 열쇠를 Edge Function이 확인할 때 부르는 함수 (service_role 전용)
--   3) public.push_self_remind_targets(date) : 어제(p_target_date) 일지를 쓴 선수와 그 선수의 알림 기기 목록 (service_role 전용)
--   4) private.push_schedule / public.push_schedule_set / public.push_self_remind_now : 예약 발송 설정과 즉시 시험 발송 (service_role 전용)
--   5) pg_cron + pg_net 이 켜져 있고 발송 설정이 들어 있으면 매일 08:00 UTC(17:00 KST) 예약 등록
--
-- 예약을 켜는 순서 (프로젝트 관리자):
--   a. Supabase Dashboard > Database > Extensions 에서 pg_cron, pg_net 을 켠다.
--   b. select public.push_schedule_set('https://<project-ref>.supabase.co/functions/v1/push', '<anon(publishable) key>');
--   c. 이 파일 전체를 다시 실행한다. (매일 08:00 UTC cron.job 'onpoint-self-remind' 등록)
--   d. 확인: select jobname, schedule, active from cron.job where jobname = 'onpoint-self-remind';
--      바로 시험: select public.push_self_remind_now();  -- 어제 날짜로 실제 발송
--                 select public.push_self_remind_now('2026-12-21'::date);  -- 날짜 지정 시험
begin;

-- 1) 서버끼리 쓰는 발송 열쇠. private에만 두고 service_role과 postgres만 읽는다.
create table if not exists private.push_cron (
  id int primary key default 1 check (id = 1),
  secret text not null check (char_length(secret) >= 32),
  created_at timestamptz not null default now()
);
revoke all on private.push_cron from public, anon, authenticated;

create or replace function public.push_cron_secret() returns text
language plpgsql security definer set search_path = '' as $$
declare s text;
begin
  select secret into s from private.push_cron where id = 1;
  if s is null then
    s := encode(extensions.gen_random_bytes(24), 'hex');
    insert into private.push_cron (id, secret) values (1, s) on conflict (id) do nothing;
    select secret into s from private.push_cron where id = 1;
  end if;
  return s;
end $$;

-- 2) 어제(p_target_date, KST 기준) 일지를 하나 이상 쓴 선수와 그 선수의 알림 기기.
--    기기가 여러 대면 선수마다 기기 수만큼 행이 나온다. 일지 내용은 돌려주지 않는다(잠금 화면에 쓰지 않기 위해).
create or replace function public.push_self_remind_targets(p_target_date date default null)
returns table (
  player_id uuid,
  user_id uuid,
  name text,
  endpoint text,
  p256dh text,
  auth text
)
language sql stable security definer set search_path = '' as $$
  with day as (
    select coalesce(p_target_date, ((now() at time zone 'Asia/Seoul')::date - 1)) as d
  )
  select p.id, p.user_id, p.name, d.endpoint, d.p256dh, d.auth
  from public.players p
  join private.push_devices d on d.user_id = p.user_id
  cross join day
  where exists (
    select 1 from public.entries e
    where e.player_id = p.id and e.entry_date = day.d
  )
  order by p.id, d.created_at desc nulls last, d.endpoint
$$;

-- 3) 예약 발송 설정. 함수 주소와 게이트웨이 통과용 공개(anon/publishable) 키만 둔다. secret key는 넣지 않는다.
create table if not exists private.push_schedule (
  id int primary key default 1 check (id = 1),
  function_url text not null check (function_url ~ '^https://[a-z0-9-]+\.supabase\.co/functions/v1/push$'),
  auth_header text not null check (auth_header ~ '^Bearer \S+$'),
  updated_at timestamptz not null default now()
);
revoke all on private.push_schedule from public, anon, authenticated;

create or replace function public.push_schedule_set(p_function_url text, p_auth_key text) returns void
language plpgsql security definer set search_path = '' as $$
declare k text := replace(replace(trim(coalesce(p_auth_key, '')), 'Bearer ', ''), 'bearer ', '');
begin
  if coalesce(p_function_url, '') !~ '^https://[a-z0-9-]+\.supabase\.co/functions/v1/push$' then
    raise exception 'function_url must look like https://<project-ref>.supabase.co/functions/v1/push';
  end if;
  if k = '' or k !~ '^[A-Za-z0-9._-]+$' then
    raise exception 'auth key (anon/publishable key) is required';
  end if;
  insert into private.push_schedule (id, function_url, auth_header, updated_at)
    values (1, p_function_url, 'Bearer ' || k, now())
  on conflict (id) do update
    set function_url = excluded.function_url, auth_header = excluded.auth_header, updated_at = now();
end $$;

-- 4) 지금 바로 예약과 똑같은 요청을 보낸다. p_target_date를 비우면 KST 어제 날짜로 보낸다.
create or replace function public.push_self_remind_now(p_target_date date default null) returns bigint
language plpgsql security definer set search_path = '' as $$
declare cfg record; req bigint;
begin
  if not exists (select 1 from pg_extension where extname = 'pg_net') then
    raise exception 'pg_net extension is not enabled';
  end if;
  select function_url, auth_header into cfg from private.push_schedule where id = 1;
  if not found then
    raise exception 'run public.push_schedule_set(function_url, anon_key) first';
  end if;
  select net.http_post(
    url := cfg.function_url,
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', cfg.auth_header,
      'x-cron-secret', public.push_cron_secret()
    ),
    body := jsonb_strip_nulls(jsonb_build_object(
      'action', 'self-remind',
      'targetDate', to_char(p_target_date, 'YYYY-MM-DD')
    )),
    timeout_milliseconds := 10000
  ) into req;
  return req;
end $$;

revoke all on function public.push_cron_secret(), public.push_self_remind_targets(date),
  public.push_schedule_set(text, text), public.push_self_remind_now(date) from public, anon, authenticated;
grant execute on function public.push_cron_secret(), public.push_self_remind_targets(date),
  public.push_schedule_set(text, text), public.push_self_remind_now(date) to service_role;

-- 5) 매일 08:00 UTC = 17:00 KST 예약. 확장과 설정이 준비되지 않았으면 아무것도 하지 않고 안내만 남긴다.
do $$
declare
  has_cron boolean := exists (select 1 from pg_extension where extname = 'pg_cron');
  has_net boolean := exists (select 1 from pg_extension where extname = 'pg_net');
  jid bigint;
begin
  if not has_cron or not has_net then
    raise notice 'ONPOINT v44: pg_cron / pg_net 확장이 아직 꺼져 있어 17:00 KST 예약을 등록하지 않았습니다. Database > Extensions에서 두 확장을 켠 뒤 이 SQL을 다시 실행하세요.';
    return;
  end if;
  if not exists (select 1 from private.push_schedule where id = 1) then
    raise notice 'ONPOINT v44: 발송 주소가 아직 없어 예약을 등록하지 않았습니다. select public.push_schedule_set(''https://<project-ref>.supabase.co/functions/v1/push'', ''<anon(publishable) key>''); 를 실행한 뒤 이 SQL을 다시 실행하세요.';
    return;
  end if;

  for jid in select jobid from cron.job where jobname = 'onpoint-self-remind' loop
    perform cron.unschedule(jid);
  end loop;
  perform cron.schedule('onpoint-self-remind', '0 8 * * *', 'select public.push_self_remind_now();');
  raise notice 'ONPOINT v44: 매일 08:00 UTC(17:00 KST) 예약 onpoint-self-remind 를 등록했습니다.';
end $$;

commit;
