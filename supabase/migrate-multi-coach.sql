-- ONPOINT v33 · 공동 코치(멀티 코치 per Team) 마이그레이션
-- 이미 운영 중인 ONPOINT v2 프로젝트의 SQL Editor에서 실행하세요.
-- 여러 번 실행해도 안전합니다(idempotent). 기존 coaches / players / entries / feedback / report_checks 의
-- FK·데이터는 하나도 바꾸지 않고, coach_members 테이블만 추가합니다.
begin;

-- 1) 팀 코칭스태프 테이블 (대표 코치 1명 + 공동 코치 여러 명)
create table if not exists public.coach_members (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null unique references auth.users(id) on delete cascade,
  coach_code text not null references public.coaches(invite_code) on update cascade on delete cascade,
  name text not null check (char_length(trim(name)) between 1 and 30),
  role text not null default 'assistant' check (role in ('head','assistant')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists coach_members_code_idx on public.coach_members (coach_code);

-- 2) 기존 코치(coaches) 전원을 대표 코치(role = 'head')로 채워 넣는다.
insert into public.coach_members (user_id, coach_code, name, role, created_at, updated_at)
select c.user_id, c.invite_code, c.name, 'head', c.created_at, c.updated_at
from public.coaches c
on conflict (user_id) do nothing;

-- 3) my_coach_code(): coach_members 를 먼저 보고, 없으면 기존 coaches 행으로 떨어진다.
--    players_read / entries_read / feedback_read / feedback_add / feedback_edit / reports_all
--    정책이 모두 이 함수를 쓰므로, 공동 코치도 팀 전체 선수·일지·피드백에 자동으로 같은 권한을 갖는다.
create or replace function private.my_coach_code() returns text
language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select coach_code from public.coach_members where user_id = (select auth.uid())),
    (select invite_code from public.coaches where user_id = (select auth.uid()))
  )
$$;
revoke all on function private.my_coach_code() from public, anon;
grant execute on function private.my_coach_code() to authenticated;

-- 4) coaches 읽기 정책: 내 행 / 내가 속한 팀(공동 코치 포함) / 내가 선수로 속한 팀
drop policy if exists coaches_read on public.coaches;
create policy coaches_read on public.coaches for select to authenticated
  using (
    user_id = (select auth.uid())
    or invite_code = (select private.my_coach_code())
    or invite_code = (select private.my_player_code())
  );
-- 대표 코치만 팀 정보를 수정한다 (기존 정책 그대로 유지)
drop policy if exists coaches_edit on public.coaches;
create policy coaches_edit on public.coaches for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- 5) coach_members 권한: 읽기는 본인 또는 같은 팀 코칭스태프, 수정은 본인 이름만.
--    insert / delete 는 가입 Edge Function(service_role)과 auth.users cascade 만 한다.
alter table public.coach_members enable row level security;
revoke all on public.coach_members from public, anon, authenticated;
grant select on public.coach_members to authenticated;
grant update (name, updated_at) on public.coach_members to authenticated;
grant all on public.coach_members to service_role;

drop policy if exists coach_members_read on public.coach_members;
create policy coach_members_read on public.coach_members for select to authenticated
  using (user_id = (select auth.uid()) or coach_code = (select private.my_coach_code()));
drop policy if exists coach_members_edit on public.coach_members;
create policy coach_members_edit on public.coach_members for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- 6) 실시간: 코칭스태프 목록도 같이 갱신되도록 publication 에 추가 (이미 있으면 건너뛴다)
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (
       select 1 from pg_publication_tables
       where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'coach_members'
     ) then
    alter publication supabase_realtime add table public.coach_members;
  end if;
end $$;

-- 참고(실행 후 확인용):
--   select tablename, policyname, qual, with_check from pg_policies
--   where schemaname = 'public'
--     and tablename in ('coaches','coach_members','players','entries','feedback','report_checks')
--   order by tablename, policyname;
--   → players/entries/feedback/report_checks 정책은 모두 private.my_coach_code() 를 그대로 사용하므로
--     공동 코치도 팀 전체 데이터에 같은 권한으로 접근한다.

commit;
