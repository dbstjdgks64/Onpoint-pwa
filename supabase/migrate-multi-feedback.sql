-- ONPOINT v34 · 코치별 피드백 따로 쌓기 (Multiple Coach Feedback per Entry)
-- 이미 운영 중인 ONPOINT v2(+v33) 프로젝트의 SQL Editor에서 실행하세요.
-- 여러 번 실행해도 안전합니다(idempotent). 기존 피드백 데이터는 지우지 않고,
-- entry_id 단일 unique 제약을 (entry_id, author_id) 유니크 인덱스로 바꿔
-- 코치 A와 코치 B가 같은 일지에 각자 피드백을 쌓을 수 있게 합니다.
--
-- 권장 순서: setup.sql(새 DB) → migrate-multi-coach.sql(v33) → 이 파일(v34) → v34 프론트 배포.
-- (v33의 coach_members 테이블이 아직 없어도 coaches 테이블만으로 백필되도록 방어했습니다.)
begin;

-- 1) 작성자(author_id) 컬럼 추가 — 누가 쓴 피드백인지 auth.users 기준으로 구분한다.
alter table public.feedback
  add column if not exists author_id uuid references auth.users(id) on delete set null;

-- 2) 기존 피드백 행의 author_id 백필
--    우선순위: ① coach_members(coach_code + 개인 이름) ② coaches(invite_code + 이름)
--              ③ 아직 비어 있으면 그 팀의 대표 코치(coaches.user_id)
do $$
begin
  if to_regclass('public.coach_members') is not null then
    execute $backfill$
      update public.feedback f
         set author_id = m.user_id
        from (
          select distinct on (coach_code, name) coach_code, name, user_id
            from public.coach_members
           order by coach_code, name, (role = 'head') desc, created_at asc, id asc
        ) m
       where f.author_id is null
         and m.coach_code = f.coach_code
         and m.name = f.coach_name
    $backfill$;
  end if;
end $$;

update public.feedback f
   set author_id = c.user_id
  from public.coaches c
 where f.author_id is null
   and c.invite_code = f.coach_code
   and c.name = f.coach_name;

-- 이름이 바뀌었거나 매칭되지 않는 예전 행은 팀의 대표 코치로 귀속한다.
update public.feedback f
   set author_id = c.user_id
  from public.coaches c
 where f.author_id is null
   and c.invite_code = f.coach_code;

-- 3) entry_id 단독 UNIQUE 제약(또는 동등한 단독 UNIQUE 인덱스)을 이름과 무관하게 찾아 제거한다.
--    (자동 생성 이름 feedback_entry_id_key 등에 의존하지 않는다.)
do $$
declare
  entry_attnum int;
  con record;
  idx record;
begin
  select a.attnum
    into entry_attnum
    from pg_attribute a
   where a.attrelid = 'public.feedback'::regclass
     and a.attname = 'entry_id'
     and not a.attisdropped;

  if entry_attnum is null then
    raise exception 'public.feedback.entry_id 컬럼을 찾을 수 없습니다.';
  end if;

  for con in
    select c.conname
      from pg_constraint c
     where c.conrelid = 'public.feedback'::regclass
       and c.contype = 'u'
       and array_length(c.conkey, 1) = 1
       and c.conkey[1] = entry_attnum
  loop
    execute format('alter table public.feedback drop constraint %I', con.conname);
  end loop;

  for idx in
    select ic.relname
      from pg_index i
      join pg_class ic on ic.oid = i.indexrelid
     where i.indrelid = 'public.feedback'::regclass
       and i.indisunique
       and not i.indisprimary
       and i.indnkeyatts = 1
       and i.indkey[0] = entry_attnum
  loop
    execute format('drop index if exists public.%I', idx.relname);
  end loop;
end $$;

-- 4) 같은 일지에 같은 코치는 딱 1건 — (entry_id, author_id) 유니크 인덱스.
--    author_id 가 null 인 예전/미매칭 행은 부분 인덱스에서 빠지므로 서로 충돌하지 않는다.
create unique index if not exists feedback_entry_author_uidx
  on public.feedback (entry_id, author_id)
  where author_id is not null;

-- 5) RLS 정책 — 코치별 행 분리
--    feedback_read(같은 팀 코치 / 해당 선수)는 기존 정책을 그대로 둔다.
--    feedback_add: 같은 팀 + 내가 쓴 행(author_id = auth.uid()) + 실제로 그 팀·선수의 일지일 때만 INSERT
drop policy if exists feedback_add on public.feedback;
create policy feedback_add on public.feedback for insert to authenticated
  with check (
    coach_code = (select private.my_coach_code())
    and author_id = (select auth.uid())
    and private.entry_is(entry_id, player_id, coach_code)
  );

--    feedback_edit: 같은 팀이면서 '내가 쓴 행'만 UPDATE 가능.
--    → 코치 B는 코치 A의 피드백을 절대 덮어쓸 수 없다.
drop policy if exists feedback_edit on public.feedback;
create policy feedback_edit on public.feedback for update to authenticated
  using (
    coach_code = (select private.my_coach_code())
    and author_id = (select auth.uid())
  )
  with check (
    coach_code = (select private.my_coach_code())
    and author_id = (select auth.uid())
    and private.entry_is(entry_id, player_id, coach_code)
  );

-- 6) 권한 유지: insert, update (+ 혹시 열 단위 grant 만 있는 DB라면 author_id 도 허용)
grant insert, update on public.feedback to authenticated;
grant insert (author_id) on public.feedback to authenticated;

-- 7) 미션 완료 RPC — 피드백 행 하나만 정확히 토글한다.
--    기존 public.set_mission_done(p_entry, p_done) 시그니처는 그대로 두어(구 클라이언트 호환)
--    v34 프론트는 피드백 id 를 받는 set_mission_done_by_id 를 사용한다.
create or replace function private.set_mission_done_by_id(p_feedback_id uuid, p_done boolean)
returns setof public.feedback
language sql security definer set search_path = '' as $$
  update public.feedback
     set mission_done = p_done,
         mission_done_at = case when p_done then now() end
   where id = p_feedback_id
     and player_id = (select id from public.players where user_id = (select auth.uid()))
  returning *
$$;
revoke all on function private.set_mission_done_by_id(uuid, boolean) from public, anon;
grant execute on function private.set_mission_done_by_id(uuid, boolean) to authenticated;

create or replace function public.set_mission_done_by_id(p_feedback_id uuid, p_done boolean)
returns setof public.feedback
language sql security invoker set search_path = '' as $$
  select * from private.set_mission_done_by_id(p_feedback_id, p_done)
$$;
revoke all on function public.set_mission_done_by_id(uuid, boolean) from public, anon;
grant execute on function public.set_mission_done_by_id(uuid, boolean) to authenticated;

-- 참고(실행 후 확인용):
--   select f.entry_id, f.coach_name, f.author_id, f.comment from public.feedback f order by f.created_at;
--   select conname, contype from pg_constraint where conrelid = 'public.feedback'::regclass;  -- entry_id 단독 unique 없음
--   select indexname, indexdef from pg_indexes where tablename = 'feedback';                  -- feedback_entry_author_uidx 존재
--   select policyname, qual, with_check from pg_policies where tablename = 'feedback' order by policyname;

commit;
