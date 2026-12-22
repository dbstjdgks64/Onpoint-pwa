-- ONPOINT v46: 관리자 전용 읽기 전용 모니터링 모드 (onpoint_admin)
-- 지금 쓰는 프로젝트(onpoint-v2)의 SQL Editor에서 전체를 한 번 실행하세요. 여러 번 실행해도 안전합니다.
-- 기존 coaches / players / entries / feedback / report_checks 데이터는 하나도 만들거나 고치지 않습니다.
--
-- 추가되는 것:
--   1) public.app_admins       : 앱 관리자 목록 (로그인한 본인 행만 select 가능)
--   2) public.is_app_admin()   : 지금 로그인한 사람이 관리자인지 확인하는 함수 (security definer)
--   3) 기존 표에 관리자 SELECT 전용 RLS 정책만 추가
--      → INSERT / UPDATE / DELETE 정책은 관리자용으로 만들지 않는다. 권한 회수도 하지 않아 관리자는 그 어떤 것도 쓸 수 없다.
--   4) onpoint_admin@users.onpoint.invalid 계정이 있으면 app_admins 에 자동 등록
begin;

-- 1) 관리자 목록
create table if not exists public.app_admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  label text not null default 'admin',
  created_at timestamptz not null default now()
);

alter table public.app_admins enable row level security;

revoke all on public.app_admins from public, anon, authenticated;
grant select on public.app_admins to authenticated;
grant all on public.app_admins to service_role;

drop policy if exists "app_admins_select_self" on public.app_admins;
create policy "app_admins_select_self"
  on public.app_admins
  for select
  to authenticated
  using (user_id = (select auth.uid()));

-- 2) 관리자 여부 확인 함수
create or replace function public.is_app_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.app_admins where user_id = (select auth.uid()));
$$;

revoke all on function public.is_app_admin() from public, anon;
grant execute on function public.is_app_admin() to authenticated;

-- 4) onpoint_admin 계정이 아직 없으면 아무 일도 일어나지 않는다. 계정을 만든 뒤 다시 실행하면 자동 등록된다.
insert into public.app_admins (user_id, label)
select id, 'onpoint_admin'
  from auth.users
 where email = 'onpoint_admin@users.onpoint.invalid'
on conflict (user_id) do nothing;

-- 3) 관리자 SELECT 전용 정책.
--    Postgres 는 permissive 정책들을 OR 로 합치므로, 기존 코치·선수 SELECT 정책은 그대로 유지된다.
--    INSERT / UPDATE / DELETE 정책은 추가하지 않는다(관리자는 읽기만 가능).
drop policy if exists "admin_read_coaches" on public.coaches;
create policy "admin_read_coaches" on public.coaches
  for select to authenticated using (public.is_app_admin());

drop policy if exists "admin_read_coach_members" on public.coach_members;
create policy "admin_read_coach_members" on public.coach_members
  for select to authenticated using (public.is_app_admin());

drop policy if exists "admin_read_players" on public.players;
create policy "admin_read_players" on public.players
  for select to authenticated using (public.is_app_admin());

drop policy if exists "admin_read_entries" on public.entries;
create policy "admin_read_entries" on public.entries
  for select to authenticated using (public.is_app_admin());

drop policy if exists "admin_read_feedback" on public.feedback;
create policy "admin_read_feedback" on public.feedback
  for select to authenticated using (public.is_app_admin());

drop policy if exists "admin_read_report_checks" on public.report_checks;
create policy "admin_read_report_checks" on public.report_checks
  for select to authenticated using (public.is_app_admin());

-- 참고: public.user_client_env 는 접속 환경 통계용이라 관리자 읽기 정책을 추가하지 않는다.
--       관리자는 자기 행(user_id = auth.uid())만 볼 수 있고, 앱의 reportClientEnv 도 관리자에게는 기록하지 않는다.

commit;
