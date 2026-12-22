import { createClient } from 'npm:@supabase/supabase-js@2';

// 가입: 아이디+비밀번호 계정과 선수/코치 프로필을 한 번에 만든다.
// 로그인 전에 부르는 함수라 JWT 대신 입력 검사와 횟수 제한으로 막는다.
// 코치는 teamCode 가 없으면 새 팀(대표 코치)을 만들고, teamCode(예: ONP041)가 있으면 기존 팀에 공동 코치로 합류한다.
const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS'
};
const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });
const fail = (code: string, message: string) => reply(200, { ok: false, code, message });
const COACH_CODE_RE = /^ONP[0-9]{3}$/;
// coach_members 테이블이 아직 없는(SQL 마이그레이션 전) DB에서도 새 팀 가입은 예전처럼 되게 한다.
const isMissingRelation = (e: { code?: string } | null | undefined) =>
  !!e && (e.code === '42P01' || e.code === 'PGRST205' || e.code === 'PGRST106');

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return reply(405, { ok: false });
  let b: Record<string, unknown>;
  try { b = await req.json(); } catch { return fail('bad', '다시 시도해 주세요.'); }

  const loginId = String(b.loginId ?? '').trim().toLowerCase();
  const password = String(b.password ?? '');
  const role = b.role === 'coach' ? 'coach' : 'player';
  const name = String(b.name ?? '').trim().slice(0, 30);
  const position = String(b.position ?? 'MF');
  const code = String(b.coachCode ?? '').trim().toUpperCase();
  const teamCode = String(b.teamCode ?? '').trim().toUpperCase();
  const team = String(b.team ?? '').trim().slice(0, 60);
  const ageGroups = String(b.ageGroups ?? '').trim().slice(0, 40);
  if (!/^[a-z0-9_]{4,20}$/.test(loginId)) return fail('id', '아이디는 영어와 숫자로 4글자 이상 적어 주세요.');
  if (password.length < 6 || password.length > 72) return fail('password', '비밀번호는 6글자 이상 적어 주세요.');
  if (!name) return fail('name', '이름을 적어 주세요.');

  const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });

  const ip = (req.headers.get('x-forwarded-for') ?? 'unknown').split(',')[0].trim();
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode('onpoint:' + ip));
  const ipHash = Array.from(new Uint8Array(digest)).map((x) => x.toString(16).padStart(2, '0')).join('').slice(0, 32);
  const { data: allowed, error: limitErr } = await admin.rpc('signup_allowed', { p_ip_hash: ipHash });
  if (limitErr) { console.error('limit', limitErr.message); return fail('server', '잠시 후 다시 시도해 주세요.'); }
  if (!allowed) return fail('limit', '가입을 너무 많이 시도했어요. 한 시간 뒤에 다시 해 주세요.');

  let joiningTeam = false;
  if (role === 'player') {
    if (!['FW', 'MF', 'DF', 'GK'].includes(position)) return fail('position', '포지션을 골라 주세요.');
    if (!COACH_CODE_RE.test(code)) return fail('code', '코치 코드를 다시 확인해 주세요.');
    const { data: coach } = await admin.from('coaches').select('id').eq('invite_code', code).maybeSingle();
    if (!coach) return fail('code', '이 코드를 쓰는 코치님이 없어요. 코드를 다시 확인해 주세요.');
    if (b.checkOnly) return reply(200, { ok: true });
  } else if (teamCode) {
    // 기존 팀에 공동 코치로 합류
    if (!COACH_CODE_RE.test(teamCode)) return fail('team_code', '팀 초대 코드는 ONP로 시작하는 6자리입니다. 예: ONP041');
    const { data: teamRow, error: teamErr } = await admin.from('coaches').select('id').eq('invite_code', teamCode).maybeSingle();
    if (teamErr) { console.error('team', teamErr.code, teamErr.message); return fail('server', '잠시 후 다시 시도해 주세요.'); }
    if (!teamRow) return reply(400, { ok: false, code: 'team_code', message: '존재하지 않는 팀 초대 코드입니다.' });
    joiningTeam = true;
  }

  let ok = false;
  let assignedCode = '';
  let missingMembersTable = false;
  const { data: made, error } = await admin.auth.admin.createUser({
    email: `${loginId}@users.onpoint.invalid`, password, email_confirm: true, user_metadata: { login_id: loginId, role }
  });
  if (error || !made.user) {
    if (error?.code === 'email_exists' || /already/i.test(error?.message ?? '')) return fail('taken', '이미 있는 아이디예요. 다른 아이디를 적어 주세요.');
    if (error?.code === 'weak_password') return fail('password', '비밀번호가 너무 쉬워요. 조금 더 길게 적어 주세요.');
    console.error('createUser', error?.code, error?.message);
    return fail('server', '가입하지 못했어요. 잠시 후 다시 시도해 주세요.');
  }
  const userId = made.user.id;

  if (role === 'player') {
    const { error: e } = await admin.from('players').insert({ user_id: userId, coach_code: code, name, position });
    ok = !e;
    if (e) console.error('player', e.code, e.message);
  } else if (joiningTeam) {
    // 공동 코치: coaches 행은 새로 만들지 않고 coach_members 에만 추가한다.
    const { error: e } = await admin.from('coach_members').insert({ user_id: userId, coach_code: teamCode, name, role: 'assistant' });
    ok = !e;
    assignedCode = teamCode;
    if (e) {
      missingMembersTable = isMissingRelation(e);
      console.error('coach_member_join', e.code, e.message);
    }
  } else {
    // 새 팀: coaches(대표) + coach_members(role = 'head') 를 함께 만든다.
    for (let i = 0; i < 20 && !ok; i++) {
      const n = crypto.getRandomValues(new Uint32Array(1))[0] % 1000;
      const candidate = 'ONP' + String(n).padStart(3, '0');
      const { error: e } = await admin.from('coaches').insert({ user_id: userId, name, team, age_groups: ageGroups, invite_code: candidate });
      if (!e) {
        const { error: me } = await admin.from('coach_members').insert({ user_id: userId, coach_code: candidate, name, role: 'head' });
        if (me && isMissingRelation(me)) {
          missingMembersTable = true; // 마이그레이션 전 DB: 예전처럼 coaches 행만으로 동작한다
        } else if (me) {
          console.error('coach_member_head', me.code, me.message);
          break; // 실패 → 아래에서 계정 롤백 (auth.users 삭제 cascade 로 coaches 행도 지워진다)
        }
        ok = true;
        assignedCode = candidate;
      } else if (e.code === '23505') {
        continue; // 초대 코드 충돌: 다른 번호로 다시 시도
      } else {
        console.error('coach', e.code, e.message);
        break;
      }
    }
  }
  if (!ok) {
    await admin.auth.admin.deleteUser(userId);
    if (joiningTeam && missingMembersTable) return fail('server', '공동 코치 가입을 준비 중입니다. 잠시 후 다시 시도해 주세요.');
    return fail('server', '가입하지 못했어요. 잠시 후 다시 시도해 주세요.');
  }
  if (role === 'coach') {
    return reply(200, { ok: true, role: 'coach', coachCode: assignedCode, joined: joiningTeam });
  }
  return reply(200, { ok: true });
});
