import { createClient } from 'npm:@supabase/supabase-js@2';

// 가입: 아이디+비밀번호 계정과 선수/코치 프로필을 한 번에 만든다.
// 로그인 전에 부르는 함수라 JWT 대신 입력 검사와 횟수 제한으로 막는다.
// 코치는 teamCode(대표 코치만 보는 8자리 합류 코드)가 있으면 '승인 대기' 공동 코치로, 없으면 새 팀 대표로 가입한다.
const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS'
};
const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });
const fail = (code: string, message: string) => reply(200, { ok: false, code, message });

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return reply(405, { ok: false });
  let b: Record<string, unknown>;
  try { b = await req.json(); } catch { return fail('bad', '다시 시도하세요.'); }

  const loginId = String(b.loginId ?? '').trim().toLowerCase();
  const password = String(b.password ?? '');
  const role = b.role === 'coach' ? 'coach' : 'player';
  const name = String(b.name ?? '').trim().slice(0, 30);
  const position = String(b.position ?? 'MF');
  const code = String(b.coachCode ?? '').trim().toUpperCase();
  const teamCode = String(b.teamCode ?? '').toUpperCase().replace(/[^A-Z0-9]/g, '');
  const team = String(b.team ?? '').trim().slice(0, 60);
  const ageGroups = String(b.ageGroups ?? '').trim().slice(0, 40);
  if (!/^[a-z0-9_]{4,20}$/.test(loginId)) return fail('id', '아이디는 영문·숫자 4~20자로 입력하세요.');
  if (password.length < 6 || password.length > 72) return fail('password', '비밀번호는 6자 이상 입력하세요.');
  if (!name) return fail('name', '이름을 입력하세요.');

  const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });

  const ip = (req.headers.get('x-forwarded-for') ?? 'unknown').split(',')[0].trim();
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode('onpoint:' + ip));
  const ipHash = Array.from(new Uint8Array(digest)).map((x) => x.toString(16).padStart(2, '0')).join('').slice(0, 32);
  const { data: allowed, error: limitErr } = await admin.rpc('signup_allowed', { p_ip_hash: ipHash });
  if (limitErr) { console.error('limit', limitErr.message); return fail('server', '잠시 후 다시 시도하세요.'); }
  if (!allowed) return fail('limit', '가입 시도 횟수가 많습니다. 1시간 후 다시 시도하세요.');

  let joinTeam = '';
  if (role === 'player') {
    if (!['FW', 'MF', 'DF', 'GK'].includes(position)) return fail('position', '포지션을 선택하세요.');
    if (!/^ONP[0-9]{3}$/.test(code)) return fail('code', '초대 코드를 확인하세요.');
    const { data: coach } = await admin.from('coaches').select('id').eq('invite_code', code).maybeSingle();
    if (!coach) return fail('code', '초대 코드를 찾을 수 없습니다. 코치에게 코드를 확인하세요.');
    if (b.checkOnly) return reply(200, { ok: true });
  } else if (b.teamCode !== undefined) {
    const { data: found, error: e } = await admin.rpc('staff_team', { p_code: teamCode });
    if (e) { console.error('team', e.code, e.message); return fail('server', '잠시 후 다시 시도하세요.'); }
    if (!found) return fail('team_code', '코치 합류 코드를 찾을 수 없습니다. 대표 코치에게 코드를 확인하세요.');
    joinTeam = String(found);
  }

  const { data: made, error } = await admin.auth.admin.createUser({
    email: `${loginId}@users.onpoint.invalid`, password, email_confirm: true, user_metadata: { login_id: loginId, role }
  });
  if (error || !made.user) {
    if (error?.code === 'email_exists' || /already/i.test(error?.message ?? '')) return fail('taken', '이미 사용 중인 아이디입니다. 다른 아이디를 입력하세요.');
    if (error?.code === 'weak_password') return fail('password', '비밀번호가 추측하기 쉽습니다. 더 길게 입력하세요.');
    console.error('createUser', error?.code, error?.message);
    return fail('server', '가입하지 못했습니다. 잠시 후 다시 시도하세요.');
  }
  const userId = made.user.id;

  let ok = false;
  if (role === 'player') {
    const { error: e } = await admin.from('players').insert({ user_id: userId, coach_code: code, name, position });
    ok = !e;
    if (e) console.error('player', e.code, e.message);
  } else if (joinTeam) {
    const { error: e } = await admin.from('coach_members').insert({ user_id: userId, coach_code: joinTeam, name, role: 'assistant', status: 'pending' });
    ok = !e;
    if (e) console.error('coach_join', e.code, e.message);
  } else {
    // 대표 코치의 coach_members 행은 DB 트리거(coaches_sync_head)가 만든다
    for (let i = 0; i < 20 && !ok; i++) {
      const n = crypto.getRandomValues(new Uint32Array(1))[0] % 1000;
      const { error: e } = await admin.from('coaches').insert({ user_id: userId, name, team, age_groups: ageGroups, invite_code: 'ONP' + String(n).padStart(3, '0') });
      ok = !e;
      if (e && e.code !== '23505') { console.error('coach', e.code, e.message); break; }
    }
  }
  if (!ok) {
    await admin.auth.admin.deleteUser(userId);
    return fail('server', '가입하지 못했습니다. 잠시 후 다시 시도하세요.');
  }
  return reply(200, { ok: true, pending: Boolean(joinTeam) });
});
