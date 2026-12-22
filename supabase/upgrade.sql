-- ONPOINT 서버 업데이트. 지금 쓰는 프로젝트의 SQL Editor에서 전체를 한 번 실행하세요.
-- 기록, 피드백, 계정은 지우지 않습니다. 여러 번 실행해도 됩니다.
-- 추가되는 것: 코치 전용 합류 코드와 대표 승인, 코치마다 따로 남는 피드백, 폰 알림
begin;

create table if not exists public.coach_members (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null unique references auth.users(id) on delete cascade,
  coach_code text not null references public.coaches(invite_code) on update cascade on delete cascade,
  name text not null check (char_length(trim(name)) between 1 and 30),
  role text not null default 'assistant' check (role in ('head','assistant')),
  status text not null default 'pending' check (status in ('pending','active','removed')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists coach_members_code_idx on public.coach_members (coach_code);
-- 예전 공동 코치 표에는 승인 상태가 없다. 대표는 그대로 두고, 선수 초대 코드로 들어온 공동 코치는 대표가 다시 확인하게 '승인 대기'로 바꾼다.
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'coach_members' and column_name = 'status') then
    alter table public.coach_members add column status text not null default 'pending' check (status in ('pending','active','removed'));
    update public.coach_members set status = 'active' where role = 'head';
  end if;
end $$;
insert into public.coach_members (user_id, coach_code, name, role, status, created_at)
  select user_id, invite_code, name, 'head', 'active', created_at from public.coaches on conflict (user_id) do nothing;

-- 새 팀을 만들면 대표 코치로 자동 등록하고, 대표 이름이 바뀌면 같이 맞춘다
create or replace function private.sync_head() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    insert into public.coach_members (user_id, coach_code, name, role, status) values (new.user_id, new.invite_code, new.name, 'head', 'active')
      on conflict (user_id) do nothing;
  elsif new.name is distinct from old.name then
    update public.coach_members set name = new.name, updated_at = now() where user_id = new.user_id and role = 'head';
  end if;
  return new;
end $$;
revoke all on function private.sync_head() from public, anon, authenticated;
drop trigger if exists coaches_sync_head on public.coaches;
create trigger coaches_sync_head after insert or update of name on public.coaches for each row execute function private.sync_head();

-- 승인된 코치만 팀 기록에 들어갈 수 있다. 대기·내보낸 코치는 빈 값이라 아무것도 못 본다
create or replace function private.my_coach_code() returns text language sql stable security definer set search_path = '' as
$$ select coach_code from public.coach_members where user_id = (select auth.uid()) and status = 'active' $$;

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
drop policy if exists coaches_read on public.coaches;
create policy coaches_read on public.coaches for select to authenticated
  using (user_id = (select auth.uid()) or invite_code = (select private.my_coach_code()) or invite_code = (select private.my_player_code()));

-- 코치 합류 코드: 선수 초대 코드와 따로, 대표만 볼 수 있다
create table if not exists private.staff_codes (
  coach_code text primary key references public.coaches(invite_code) on update cascade on delete cascade,
  code text not null unique
);
create or replace function private.staff_code(p_reset boolean) returns text language plpgsql security definer set search_path = '' as $$
declare team text; c text; abc constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ'; raw bytea;
begin
  select coach_code into team from public.coach_members where user_id = (select auth.uid()) and role = 'head' and status = 'active';
  if team is null then raise exception 'head only' using errcode = '42501'; end if;
  select code into c from private.staff_codes where coach_code = team;
  if c is null or p_reset then
    raw := extensions.gen_random_bytes(8);
    select string_agg(substr(abc, get_byte(raw, i) % 32 + 1, 1), '' order by i) into c from generate_series(0, 7) i;
    insert into private.staff_codes (coach_code, code) values (team, c) on conflict (coach_code) do update set code = excluded.code;
  end if;
  return c;
end $$;
create or replace function public.staff_code(p_reset boolean default false) returns text language sql security invoker set search_path = '' as
$$ select private.staff_code(p_reset) $$;

-- 대표가 승인하거나 내보낸다
create or replace function private.staff_set(p_member uuid, p_status text) returns boolean language plpgsql security definer set search_path = '' as $$
declare team text; n int;
begin
  select coach_code into team from public.coach_members where user_id = (select auth.uid()) and role = 'head' and status = 'active';
  if team is null or p_status not in ('active','removed') then raise exception 'head only' using errcode = '42501'; end if;
  update public.coach_members set status = p_status, updated_at = now()
    where id = p_member and coach_code = team and role = 'assistant' and status <> 'removed';
  get diagnostics n = row_count;
  return n > 0;
end $$;
create or replace function public.staff_set(p_member uuid, p_status text) returns boolean language sql security invoker set search_path = '' as
$$ select private.staff_set(p_member, p_status) $$;

-- 거절되거나 내보낸 코치가 새 코드로 다시 요청한다
create or replace function private.staff_join(p_code text) returns boolean language plpgsql security definer set search_path = '' as $$
declare team text; n int;
begin
  select coach_code into team from private.staff_codes where code = regexp_replace(upper(coalesce(p_code, '')), '[^A-Z0-9]', '', 'g');
  if team is null then return false; end if;
  update public.coach_members set coach_code = team, status = 'pending', updated_at = now()
    where user_id = (select auth.uid()) and role = 'assistant' and status in ('pending','removed');
  get diagnostics n = row_count;
  return n > 0;
end $$;
create or replace function public.staff_join(p_code text) returns boolean language sql security invoker set search_path = '' as
$$ select private.staff_join(p_code) $$;

-- 가입 함수 전용: 합류 코드로 팀 찾기
create or replace function public.staff_team(p_code text) returns text language sql stable security definer set search_path = '' as
$$ select coach_code from private.staff_codes where code = p_code $$;

-- 피드백: 일지 하나에 코치마다 하나씩, 고치는 건 자기 것만
alter table public.feedback add column if not exists coach_user uuid default auth.uid() references auth.users(id) on delete set null;
do $$
declare c record;
begin
  -- 먼저 작성자를 정확히 옮긴다: author_id(예전 버전) → 코치 이름 → 대표 코치
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'feedback' and column_name = 'author_id') then
    execute 'update public.feedback set coach_user = author_id where coach_user is null and author_id is not null';
    execute 'alter table public.feedback alter column author_id set default auth.uid()';
  end if;
  update public.feedback f set coach_user = (select m.user_id from public.coach_members m where m.coach_code = f.coach_code and m.name = f.coach_name order by (m.role = 'head') desc limit 1)
    where f.coach_user is null;
  update public.feedback f set coach_user = c2.user_id from public.coaches c2
    where f.coach_user is null and c2.invite_code = f.coach_code
      and not exists (select 1 from public.feedback x where x.entry_id = f.entry_id and x.coach_user = c2.user_id);
  -- '일지 하나에 피드백 하나' 제한을 없애고 '코치마다 하나'로 바꾼다
  for c in select conname from pg_constraint where conrelid = 'public.feedback'::regclass and contype = 'u' and array_length(conkey, 1) = 1
    and conkey[1] = (select attnum from pg_attribute where attrelid = 'public.feedback'::regclass and attname = 'entry_id') loop
    execute format('alter table public.feedback drop constraint %I', c.conname);
  end loop;
  if not exists (select 1 from pg_constraint where conname = 'feedback_entry_coach_key' and conrelid = 'public.feedback'::regclass) then
    alter table public.feedback add constraint feedback_entry_coach_key unique (entry_id, coach_user);
  end if;
end $$;
create index if not exists feedback_coach_user_idx on public.feedback (coach_user);
drop policy if exists feedback_add on public.feedback;
create policy feedback_add on public.feedback for insert to authenticated
  with check (coach_user = (select auth.uid()) and coach_code = (select private.my_coach_code()) and private.entry_is(entry_id, player_id, coach_code));
drop policy if exists feedback_edit on public.feedback;
create policy feedback_edit on public.feedback for update to authenticated
  using (coach_user = (select auth.uid()) and coach_code = (select private.my_coach_code()))
  with check (coach_user = (select auth.uid()) and coach_code = (select private.my_coach_code()) and private.entry_is(entry_id, player_id, coach_code));

create or replace function private.set_feedback_done(p_feedback uuid, p_done boolean) returns setof public.feedback
language sql security definer set search_path = '' as $$
  update public.feedback set mission_done = p_done, mission_done_at = case when p_done then now() end
  where id = p_feedback and player_id = (select id from public.players where user_id = (select auth.uid()))
  returning * $$;
create or replace function public.set_feedback_done(p_feedback uuid, p_done boolean) returns setof public.feedback
language sql security invoker set search_path = '' as $$ select * from private.set_feedback_done(p_feedback, p_done) $$;

revoke all on function private.staff_code(boolean), private.staff_set(uuid, text), private.staff_join(text), private.set_feedback_done(uuid, boolean),
  public.staff_code(boolean), public.staff_set(uuid, text), public.staff_join(text), public.set_feedback_done(uuid, boolean), public.staff_team(text) from public, anon, authenticated;
grant execute on function private.staff_code(boolean), private.staff_set(uuid, text), private.staff_join(text), private.set_feedback_done(uuid, boolean),
  public.staff_code(boolean), public.staff_set(uuid, text), public.staff_join(text), public.set_feedback_done(uuid, boolean) to authenticated;
grant execute on function public.staff_team(text) to service_role;

-- 폰 알림: 받을 기기, 서버 열쇠, 보낸 기록. 모두 private라 앱에서 직접 읽을 수 없다
create table if not exists private.push_devices (
  endpoint text primary key check (char_length(endpoint) <= 1000 and endpoint ~ '^https://([a-z0-9-]+\.)*(push\.apple\.com|fcm\.googleapis\.com|push\.services\.mozilla\.com|notify\.windows\.com)/'),
  user_id uuid not null references auth.users(id) on delete cascade,
  p256dh text not null check (char_length(p256dh) between 40 and 200),
  auth text not null check (char_length(auth) between 10 and 100),
  created_at timestamptz not null default now()
);
create index if not exists push_devices_user_id_idx on private.push_devices (user_id);
create table if not exists private.push_keys (
  id int primary key default 1 check (id = 1),
  public_key text not null,
  private_key text not null
);
create table if not exists private.push_log (kind text not null, ref uuid not null, at timestamptz not null default now(), primary key (kind, ref));
revoke all on private.push_devices, private.push_keys, private.push_log, private.staff_codes from public, anon, authenticated;

create or replace function private.push_on(p_endpoint text, p_p256dh text, p_auth text) returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := (select auth.uid());
begin
  if me is null then raise exception 'login required'; end if;
  insert into private.push_devices (endpoint, user_id, p256dh, auth) values (p_endpoint, me, p_p256dh, p_auth)
  on conflict (endpoint) do update set user_id = me, p256dh = excluded.p256dh, auth = excluded.auth, created_at = now();
  delete from private.push_devices where user_id = me and endpoint not in
    (select endpoint from private.push_devices where user_id = me order by created_at desc limit 10);
end $$;
create or replace function private.push_off(p_endpoint text) returns void language sql security definer set search_path = '' as
$$ delete from private.push_devices where endpoint = p_endpoint and user_id = (select auth.uid()) $$;
create or replace function public.push_on(p_endpoint text, p_p256dh text, p_auth text) returns void language sql security invoker set search_path = '' as
$$ select private.push_on(p_endpoint, p_p256dh, p_auth) $$;
create or replace function public.push_off(p_endpoint text) returns void language sql security invoker set search_path = '' as
$$ select private.push_off(p_endpoint) $$;
create or replace function public.push_keys(p_public text default null, p_private text default null) returns json language plpgsql security definer set search_path = '' as $$
begin
  if p_public is not null then
    insert into private.push_keys (public_key, private_key) values (p_public, p_private) on conflict (id) do nothing;
  end if;
  return (select json_build_object('publicKey', public_key, 'privateKey', private_key) from private.push_keys where id = 1);
end $$;
create or replace function public.push_drop(p_endpoint text) returns void language sql security definer set search_path = '' as
$$ delete from private.push_devices where endpoint = p_endpoint $$;

-- 알림: 일지는 팀 코치 모두에게, 피드백은 쓴 코치마다 한 번, 합류 요청은 대표에게
create or replace function public.push_claim(p_user uuid, p_kind text, p_entry uuid default null) returns json
language plpgsql security definer set search_path = '' as $$
declare targets uuid[]; who text; key uuid; n int;
begin
  if p_kind = 'entry' then
    select array_agg(m.user_id), max(p.name) into targets, who
      from public.entries e join public.players p on p.id = e.player_id join public.coach_members m on m.coach_code = e.coach_code and m.status = 'active'
      where e.id = p_entry and p.user_id = p_user and e.created_at > now() - interval '10 minutes';
    key := p_entry;
  elsif p_kind = 'feedback' then
    select array[p.user_id], f.coach_name, f.id into targets, who, key
      from public.feedback f join public.players p on p.id = f.player_id
      where f.entry_id = p_entry and f.coach_user = p_user and f.created_at > now() - interval '10 minutes';
  elsif p_kind = 'join' then
    select array_agg(h.user_id), max(m.name), max(m.id::text)::uuid into targets, who, key
      from public.coach_members m join public.coach_members h on h.coach_code = m.coach_code and h.role = 'head' and h.status = 'active'
      where m.user_id = p_user and m.status = 'pending';
  elsif p_kind = 'test' then
    targets := array[p_user]; key := p_user;
  end if;
  if targets is null then return null; end if;
  delete from private.push_log where at < now() - interval '1 day';
  insert into private.push_log (kind, ref) values (p_kind, key)
    on conflict (kind, ref) do update set at = now() where excluded.kind = 'test' and private.push_log.at < now() - interval '5 seconds';
  get diagnostics n = row_count;
  if n = 0 then return null; end if;
  return json_build_object('name', who, 'devices', coalesce(
    (select json_agg(json_build_object('endpoint', endpoint, 'keys', json_build_object('p256dh', p256dh, 'auth', auth))) from private.push_devices where user_id = any(targets)), '[]'::json));
end $$;

revoke all on function private.push_on(text, text, text), private.push_off(text), public.push_on(text, text, text), public.push_off(text),
  public.push_keys(text, text), public.push_claim(uuid, text, uuid), public.push_drop(text) from public, anon, authenticated;
grant execute on function private.push_on(text, text, text), private.push_off(text), public.push_on(text, text, text), public.push_off(text) to authenticated;
grant execute on function public.push_keys(text, text), public.push_claim(uuid, text, uuid), public.push_drop(text) to service_role;

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'coach_members') then
    alter publication supabase_realtime add table public.coach_members;
  end if;
end $$;

commit;
