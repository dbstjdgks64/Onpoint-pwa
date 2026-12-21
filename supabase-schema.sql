-- ============================================================================
-- ONPOINT · Supabase schema (1개월 교내 실전 테스트용)
-- Supabase Dashboard → SQL Editor에 이 파일 전체를 붙여넣고 한 번 실행하세요.
-- 실행 후 테이블 5개(coaches, players, entries, feedback, report_checks),
-- 인덱스, RLS 정책, Realtime publication이 한 번에 준비됩니다.
-- ============================================================================

create extension if not exists pgcrypto;

-- ----------------------------------------------------------------------------
-- 1. Tables
-- ----------------------------------------------------------------------------
create table if not exists public.coaches (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (char_length(trim(name)) between 1 and 30),
  team        text not null default '' check (char_length(team) <= 60),
  age_groups  text not null default '' check (char_length(age_groups) <= 40),
  invite_code text not null unique check (invite_code ~ '^ONP[0-9]{3}$'),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table if not exists public.players (
  id          uuid primary key default gen_random_uuid(),
  coach_code  text not null references public.coaches(invite_code) on update cascade,
  name        text not null check (char_length(trim(name)) between 1 and 30),
  birthdate   date,
  position    text not null default 'MF' check (position in ('FW', 'MF', 'DF', 'GK')),
  team        text not null default '' check (char_length(team) <= 40),
  number      text not null default '' check (number ~ '^[0-9]{0,3}$'),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table if not exists public.entries (
  id          uuid primary key default gen_random_uuid(),
  player_id   uuid not null references public.players(id) on delete cascade,
  coach_code  text not null references public.coaches(invite_code) on update cascade,
  kind        text not null default 'training' check (kind in ('training', 'match')),
  type        text not null default '' check (char_length(type) <= 40),
  entry_date  date not null default current_date,
  data        jsonb not null default '{}'::jsonb check (jsonb_typeof(data) = 'object'),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table if not exists public.feedback (
  id              uuid primary key default gen_random_uuid(),
  entry_id        uuid not null unique references public.entries(id) on delete cascade,
  player_id       uuid not null references public.players(id) on delete cascade,
  coach_code      text not null references public.coaches(invite_code) on update cascade,
  coach_name      text not null default '' check (char_length(coach_name) <= 40),
  comment         text not null default '' check (char_length(comment) <= 2000),
  drill           text not null default '' check (char_length(drill) <= 200),
  mission         text not null default '' check (char_length(mission) <= 1000),
  mission_done    boolean not null default false,
  mission_done_at timestamptz,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  constraint feedback_has_content
    check (char_length(trim(comment)) + char_length(trim(drill)) + char_length(trim(mission)) > 0)
);

create table if not exists public.report_checks (
  id          uuid primary key default gen_random_uuid(),
  coach_code  text not null references public.coaches(invite_code) on update cascade,
  player_id   uuid not null references public.players(id) on delete cascade,
  week_key    text not null check (week_key ~ '^[0-9]{4}-W[0-9]{2}$'),
  sent_at     timestamptz not null default now(),
  created_at  timestamptz not null default now(),
  constraint report_checks_unique_week unique (coach_code, player_id, week_key)
);

-- ----------------------------------------------------------------------------
-- 2. Indexes
-- ----------------------------------------------------------------------------
create index if not exists idx_players_coach_code
  on public.players (coach_code, created_at);

create index if not exists idx_entries_player_date
  on public.entries (player_id, entry_date desc, created_at desc);

create index if not exists idx_entries_coach_date
  on public.entries (coach_code, entry_date desc, created_at desc);

create index if not exists idx_feedback_player
  on public.feedback (player_id, updated_at desc);

create index if not exists idx_feedback_coach
  on public.feedback (coach_code, updated_at desc);

create index if not exists idx_report_checks_coach_week
  on public.report_checks (coach_code, week_key);

-- ----------------------------------------------------------------------------
-- 3. Row Level Security
-- ----------------------------------------------------------------------------
-- 보안 안내:
--   이 앱은 1개월 교내 실전 테스트를 위해 별도 로그인 없이 '프로필 ID'를 기기에
--   기억하고 Supabase anon key로 동작합니다. 아래 정책은 앱 기능에 필요한 CRUD만
--   열어 두지만, anon key를 아는 사람은 누구나 해당 팀 데이터에 접근할 수 있어요.
--   실제 서비스로 확장하기 전에는 Supabase Auth(익명/카카오 로그인 등)와
--   auth.uid() 기반 소유자 RLS 정책으로 교체하세요.
-- ----------------------------------------------------------------------------
alter table public.coaches       enable row level security;
alter table public.players       enable row level security;
alter table public.entries       enable row level security;
alter table public.feedback      enable row level security;
alter table public.report_checks enable row level security;

-- Supabase 기본 권한을 정리하고 필요한 작업만 명시적으로 허용
revoke all on table public.coaches, public.players, public.entries,
  public.feedback, public.report_checks from public, anon, authenticated;

grant usage on schema public to anon, authenticated;
grant select, insert, update on public.coaches to anon, authenticated;
grant select, insert, update on public.players to anon, authenticated;
grant select, insert, update, delete on public.entries to anon, authenticated;
grant select, insert, update on public.feedback to anon, authenticated;
grant select, insert, update, delete on public.report_checks to anon, authenticated;

-- coaches: 코치 온보딩/설정
drop policy if exists "coaches_select_pilot" on public.coaches;
create policy "coaches_select_pilot"
  on public.coaches for select to anon, authenticated using (true);

drop policy if exists "coaches_insert_pilot" on public.coaches;
create policy "coaches_insert_pilot"
  on public.coaches for insert to anon, authenticated with check (true);

drop policy if exists "coaches_update_pilot" on public.coaches;
create policy "coaches_update_pilot"
  on public.coaches for update to anon, authenticated using (true) with check (true);

-- players: 선수 온보딩/프로필 수정, 코치의 연결 선수 조회
drop policy if exists "players_select_pilot" on public.players;
create policy "players_select_pilot"
  on public.players for select to anon, authenticated using (true);

drop policy if exists "players_insert_pilot" on public.players;
create policy "players_insert_pilot"
  on public.players for insert to anon, authenticated with check (true);

drop policy if exists "players_update_pilot" on public.players;
create policy "players_update_pilot"
  on public.players for update to anon, authenticated using (true) with check (true);

-- entries: 선수 일지 작성/수정/삭제, 코치 조회
drop policy if exists "entries_select_pilot" on public.entries;
create policy "entries_select_pilot"
  on public.entries for select to anon, authenticated using (true);

drop policy if exists "entries_insert_pilot" on public.entries;
create policy "entries_insert_pilot"
  on public.entries for insert to anon, authenticated with check (true);

drop policy if exists "entries_update_pilot" on public.entries;
create policy "entries_update_pilot"
  on public.entries for update to anon, authenticated using (true) with check (true);

drop policy if exists "entries_delete_pilot" on public.entries;
create policy "entries_delete_pilot"
  on public.entries for delete to anon, authenticated using (true);

-- feedback: 코치 피드백 작성/수정, 선수의 미션 완료 체크
drop policy if exists "feedback_select_pilot" on public.feedback;
create policy "feedback_select_pilot"
  on public.feedback for select to anon, authenticated using (true);

drop policy if exists "feedback_insert_pilot" on public.feedback;
create policy "feedback_insert_pilot"
  on public.feedback for insert to anon, authenticated with check (true);

drop policy if exists "feedback_update_pilot" on public.feedback;
create policy "feedback_update_pilot"
  on public.feedback for update to anon, authenticated using (true) with check (true);

-- report_checks: 주간 카톡 리포트 발송 완료 체크
drop policy if exists "report_checks_select_pilot" on public.report_checks;
create policy "report_checks_select_pilot"
  on public.report_checks for select to anon, authenticated using (true);

drop policy if exists "report_checks_insert_pilot" on public.report_checks;
create policy "report_checks_insert_pilot"
  on public.report_checks for insert to anon, authenticated with check (true);

drop policy if exists "report_checks_update_pilot" on public.report_checks;
create policy "report_checks_update_pilot"
  on public.report_checks for update to anon, authenticated using (true) with check (true);

drop policy if exists "report_checks_delete_pilot" on public.report_checks;
create policy "report_checks_delete_pilot"
  on public.report_checks for delete to anon, authenticated using (true);

-- ----------------------------------------------------------------------------
-- 4. Realtime
--    - 전체 컬럼을 old record에 실어 DELETE 필터(coach_code/player_id)도 동작
--    - Supabase realtime publication에 5개 테이블 추가 (재실행 안전)
-- ----------------------------------------------------------------------------
alter table public.coaches       replica identity full;
alter table public.players       replica identity full;
alter table public.entries       replica identity full;
alter table public.feedback      replica identity full;
alter table public.report_checks replica identity full;

do $$
declare
  tbl text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach tbl in array array['coaches', 'players', 'entries', 'feedback', 'report_checks']
    loop
      if not exists (
        select 1
        from pg_publication_tables
        where pubname = 'supabase_realtime'
          and schemaname = 'public'
          and tablename = tbl
      ) then
        execute format('alter publication supabase_realtime add table public.%I', tbl);
      end if;
    end loop;
  end if;
end $$;
