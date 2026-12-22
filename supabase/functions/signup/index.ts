import { createClient } from 'npm:@supabase/supabase-js@2';

// 가입: 아이디+비밀번호 계정과 선수/코치 프로필을 한 번에 만든다.
// 로그인 전에 부르는 함수라 JWT 대신 입력 검사와 횟수 제한으로 막는다.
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
  try { b = await req.json(); } catch { return fail('bad', '다시 시도해 주세요.'); }

  const loginId = String(b.loginId ?? '').trim().toLowerCase();
  const password = String(b.password ?? '');
  const role = b.role === 'coach' ? 'coach' : 'player';
  const name = String(b.name ?? '').trim().slice(0, 30);
  const position = String(b.position ?? 'MF');
  const code = String(b.coachCode ?? '').trim().toUpperCase();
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

  if (role === 'player') {
    if (!['FW', 'MF', 'DF', 'GK'].includes(position)) return fail('position', '포지션을 골라 주세요.');
    if (!/^ONP[0-9]{3}$/.test(code)) return fail('code', '코치 코드를 다시 확인해 주세요.');
    const { data: coach } = await admin.from('coaches').select('id').eq('invite_code', code).maybeSingle();
    if (!coach) return fail('code', '이 코드를 쓰는 코치님이 없어요. 코드를 다시 확인해 주세요.');
    if (b.checkOnly) return reply(200, { ok: true });
  }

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

  let ok = false;
  if (role === 'player') {
    const { error: e } = await admin.from('players').insert({ user_id: userId, coach_code: code, name, position });
    ok = !e;
    if (e) console.error('player', e.code, e.message);
  } else {
    for (let i = 0; i < 20 && !ok; i++) {
      const n = crypto.getRandomValues(new Uint32Array(1))[0] % 1000;
      const { error: e } = await admin.from('coaches').insert({ user_id: userId, name, invite_code: 'ONP' + String(n).padStart(3, '0') });
      ok = !e;
      if (e && e.code !== '23505') { console.error('coach', e.code, e.message); break; }
    }
  }
  if (!ok) {
    await admin.auth.admin.deleteUser(userId);
    return fail('server', '가입하지 못했어요. 잠시 후 다시 시도해 주세요.');
  }
  return reply(200, { ok: true });
});
