-- ONPOINT v45: 접속 환경(홈 화면 추가 vs 웹 브라우저) 익명 집계용 표.
-- 지금 쓰는 프로젝트의 SQL Editor에서 전체를 한 번 실행하세요. 여러 번 실행해도 됩니다.
-- 기록, 피드백, 계정, 기존 알림 설정은 건드리지 않습니다.
--
-- 추가되는 것:
--   1) public.user_client_env : 로그인한 사용자마다 한 행(본인 것만 쓰고 읽음)
--      - role         : player | coach
--      - install_mode : standalone(홈 화면 추가) | browser(웹 브라우저)
--      - os           : ios | android | other
--      - push_state   : on | off | denied | install | none
--   2) RLS : 본인 행만 select / insert / update. 다른 사람 행은 보이지 않고 쓸 수 없다.
--   3) 권한 : anon 전체 회수, authenticated 에게 select, insert, update 만 부여.
begin;

create table if not exists public.user_client_env (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null check (role in ('player', 'coach')),
  install_mode text not null check (install_mode in ('standalone', 'browser')),
  os text not null check (os in ('ios', 'android', 'other')),
  push_state text not null check (push_state in ('on', 'off', 'denied', 'install', 'none')),
  updated_at timestamptz not null default now()
);

alter table public.user_client_env enable row level security;

revoke all on public.user_client_env from public, anon;
grant select, insert, update on public.user_client_env to authenticated;

drop policy if exists "user_client_env_select_own" on public.user_client_env;
create policy "user_client_env_select_own"
  on public.user_client_env
  for select
  to authenticated
  using (auth.uid() = user_id);

drop policy if exists "user_client_env_insert_own" on public.user_client_env;
create policy "user_client_env_insert_own"
  on public.user_client_env
  for insert
  to authenticated
  with check (auth.uid() = user_id);

drop policy if exists "user_client_env_update_own" on public.user_client_env;
create policy "user_client_env_update_own"
  on public.user_client_env
  for update
  to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

commit;
