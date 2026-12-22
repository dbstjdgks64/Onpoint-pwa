-- ONPOINT 새 버전 DB. 새로 만든 빈 Supabase 프로젝트의 SQL Editor에서 한 번만 실행하세요.
-- 지금 쓰는 프로젝트에는 같은 이름의 표가 있어서 실행되지 않습니다.
begin;

create schema if not exists private;
revoke all on schema private from public, anon;
grant usage on schema private to authenticated;

create table public.coaches (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null unique references auth.users(id) on delete cascade,
  name text not null check (char_length(trim(name)) between 1 and 30),
  team text not null default '' check (char_length(team) <= 60),
  age_groups text not null default '' check (char_length(age_groups) <= 40),
  invite_code text not null unique check (invite_code ~ '^ONP[0-9]{3}$'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table public.players (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null unique references auth.users(id) on delete cascade,
  coach_code text not null references public.coaches(invite_code) on update cascade,
  name text not null check (char_length(trim(name)) between 1 and 30),
  position text not null default 'MF' check (position in ('FW','MF','DF','GK')),
  team text not null default '' check (char_length(team) <= 40),
  number text not null default '' check (number ~ '^[0-9]{0,3}$'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table public.entries (
  id uuid primary key default gen_random_uuid(),
  player_id uuid not null references public.players(id) on delete cascade,
  coach_code text not null references public.coaches(invite_code) on update cascade,
  kind text not null default 'training' check (kind in ('training','match')),
  type text not null default '' check (char_length(type) <= 40),
  entry_date date not null default current_date,
  data jsonb not null default '{}'::jsonb check (jsonb_typeof(data) = 'object' and pg_column_size(data) < 1500000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table public.feedback (
  id uuid primary key default gen_random_uuid(),
  entry_id uuid not null unique references public.entries(id) on delete cascade,
  player_id uuid not null references public.players(id) on delete cascade,
  coach_code text not null references public.coaches(invite_code) on update cascade,
  coach_name text not null default '' check (char_length(coach_name) <= 40),
  comment text not null default '' check (char_length(comment) <= 2000),
  drill text not null default '' check (char_length(drill) <= 200),
  mission text not null default '' check (char_length(mission) <= 1000),
  mission_done boolean not null default false,
  mission_done_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint feedback_has_content check (char_length(trim(comment)) + char_length(trim(drill)) + char_length(trim(mission)) > 0)
);
create table public.report_checks (
  id uuid primary key default gen_random_uuid(),
  coach_code text not null references public.coaches(invite_code) on update cascade,
  player_id uuid not null references public.players(id) on delete cascade,
  week_key text not null check (week_key ~ '^[0-9]{4}-W[0-9]{2}$'),
  sent_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  unique (coach_code, player_id, week_key)
);
create index on public.players (coach_code);
create index on public.entries (player_id, entry_date desc);
create index on public.entries (coach_code, entry_date desc);
create index on public.feedback (player_id);
create index on public.feedback (coach_code);
create index on public.report_checks (player_id);

-- 가입 시도 횟수 제한용 (서버 함수만 사용)
create table private.signup_attempts (ip_hash text not null, at timestamptz not null default now());
create index on private.signup_attempts (ip_hash, at);
create or replace function public.signup_allowed(p_ip_hash text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  delete from private.signup_attempts where at < now() - interval '1 day';
  select count(*) into n from private.signup_attempts where ip_hash = p_ip_hash and at > now() - interval '1 hour';
  if n >= 40 then return false; end if;
  insert into private.signup_attempts(ip_hash) values (p_ip_hash);
  return true;
end $$;
revoke all on function public.signup_allowed(text) from public, anon, authenticated;
grant execute on function public.signup_allowed(text) to service_role;

-- 지금 로그인한 사람이 누구인지
create or replace function private.my_player_id() returns uuid language sql stable security definer set search_path = '' as
$$ select id from public.players where user_id = (select auth.uid()) $$;
create or replace function private.my_player_code() returns text language sql stable security definer set search_path = '' as
$$ select coach_code from public.players where user_id = (select auth.uid()) $$;
create or replace function private.my_coach_code() returns text language sql stable security definer set search_path = '' as
$$ select invite_code from public.coaches where user_id = (select auth.uid()) $$;
create or replace function private.entry_is(p_entry uuid, p_player uuid, p_code text) returns boolean language sql stable security definer set search_path = '' as
$$ select exists (select 1 from public.entries where id = p_entry and player_id = p_player and coach_code = p_code) $$;
create or replace function private.player_is(p_player uuid, p_code text) returns boolean language sql stable security definer set search_path = '' as
$$ select exists (select 1 from public.players where id = p_player and coach_code = p_code) $$;
revoke all on all functions in schema private from public, anon;
grant execute on all functions in schema private to authenticated;

alter table public.coaches enable row level security;
alter table public.players enable row level security;
alter table public.entries enable row level security;
alter table public.feedback enable row level security;
alter table public.report_checks enable row level security;
revoke all on public.coaches, public.players, public.entries, public.feedback, public.report_checks from public, anon, authenticated;
grant select on public.coaches, public.players, public.entries, public.feedback, public.report_checks to authenticated;
grant update (name, team, age_groups, updated_at) on public.coaches to authenticated;
grant update (name, position, team, number, updated_at) on public.players to authenticated;
grant insert, update, delete on public.entries to authenticated;
grant insert, update on public.feedback to authenticated;
grant insert, update, delete on public.report_checks to authenticated;
grant all on public.coaches, public.players, public.entries, public.feedback, public.report_checks to service_role;

create policy coaches_read on public.coaches for select to authenticated
  using (user_id = (select auth.uid()) or invite_code = (select private.my_player_code()));
create policy coaches_edit on public.coaches for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy players_read on public.players for select to authenticated
  using (user_id = (select auth.uid()) or coach_code = (select private.my_coach_code()));
create policy players_edit on public.players for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy entries_read on public.entries for select to authenticated
  using (player_id = (select private.my_player_id()) or coach_code = (select private.my_coach_code()));
create policy entries_add on public.entries for insert to authenticated
  with check (player_id = (select private.my_player_id()) and coach_code = (select private.my_player_code()));
create policy entries_edit on public.entries for update to authenticated
  using (player_id = (select private.my_player_id()))
  with check (player_id = (select private.my_player_id()) and coach_code = (select private.my_player_code()));
create policy entries_remove on public.entries for delete to authenticated
  using (player_id = (select private.my_player_id()));
create policy feedback_read on public.feedback for select to authenticated
  using (player_id = (select private.my_player_id()) or coach_code = (select private.my_coach_code()));
create policy feedback_add on public.feedback for insert to authenticated
  with check (coach_code = (select private.my_coach_code()) and private.entry_is(entry_id, player_id, coach_code));
create policy feedback_edit on public.feedback for update to authenticated
  using (coach_code = (select private.my_coach_code()))
  with check (coach_code = (select private.my_coach_code()) and private.entry_is(entry_id, player_id, coach_code));
create policy reports_all on public.report_checks for all to authenticated
  using (coach_code = (select private.my_coach_code()))
  with check (coach_code = (select private.my_coach_code()) and private.player_is(player_id, coach_code));

-- 선수는 피드백 내용은 못 고치고 미션 완료만 누를 수 있다
create or replace function private.set_mission_done(p_entry uuid, p_done boolean) returns setof public.feedback
language sql security definer set search_path = '' as $$
  update public.feedback set mission_done = p_done, mission_done_at = case when p_done then now() end
  where entry_id = p_entry and player_id = (select id from public.players where user_id = (select auth.uid()))
  returning * $$;
revoke all on function private.set_mission_done(uuid, boolean) from public, anon;
grant execute on function private.set_mission_done(uuid, boolean) to authenticated;
create or replace function public.set_mission_done(p_entry uuid, p_done boolean) returns setof public.feedback
language sql security invoker set search_path = '' as $$ select * from private.set_mission_done(p_entry, p_done) $$;
revoke all on function public.set_mission_done(uuid, boolean) from public, anon;
grant execute on function public.set_mission_done(uuid, boolean) to authenticated;

alter publication supabase_realtime add table public.coaches, public.players, public.entries, public.feedback, public.report_checks;

commit;
