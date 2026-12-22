import { createClient } from 'npm:@supabase/supabase-js@2';
import webpush from 'npm:web-push@3.6.7';

// 폰 알림. action: key(공개 키 받기) | entry(선수가 기록함) | feedback(코치가 피드백 보냄) | join(코치가 합류 요청) | test(내 폰에 시험) | self-remind(매일 17:00 KST 어제 자가 피드백 알림)
// key만 로그인 없이 되고, 나머지는 아래에서 로그인한 사람인지 직접 확인한다.
// self-remind는 로그인한 사람이 아니라 예약 작업(pg_cron → pg_net)만 부를 수 있다.
const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-cron-secret',
  'Access-Control-Allow-Methods': 'POST, OPTIONS'
};
const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

const SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const admin = createClient(Deno.env.get('SUPABASE_URL')!, SERVICE_KEY, { auth: { persistSession: false } });

// 서버 열쇠는 처음 한 번 저절로 만들어 DB의 private 영역에 둔다
async function keys() {
  const { data, error } = await admin.rpc('push_keys');
  if (error) throw error;
  if (data) return data;
  const k = webpush.generateVAPIDKeys();
  const made = await admin.rpc('push_keys', { p_public: k.publicKey, p_private: k.privateKey });
  if (made.error) throw made.error;
  return made.data;
}

// 길이와 상관없이 같은 시간에 비교한다
function sameSecret(a: string, b: string) {
  const x = new TextEncoder().encode(a);
  const y = new TextEncoder().encode(b);
  if (!x.length || x.length !== y.length) return false;
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

// KST(UTC+9) 어제 날짜 YYYY-MM-DD
function kstYesterday() {
  return new Date(Date.now() + 9 * 3600000 - 86400000).toISOString().slice(0, 10);
}
function validDate(s: string) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(s)) return false;
  const t = Date.parse(s + 'T00:00:00Z');
  return !isNaN(t) && new Date(t).toISOString().slice(0, 10) === s;
}

// 기기마다 알림을 보낸다. 없어진 기기(404/410)는 DB에서 지운다
async function deliver(devices: any[], note: unknown, k: any) {
  return Promise.all(devices.map(async (d: any) => {
    try {
      const r = webpush.generateRequestDetails(d, JSON.stringify(note), {
        vapidDetails: { subject: Deno.env.get('SUPABASE_URL')!, publicKey: k.publicKey, privateKey: k.privateKey },
        TTL: 86400, urgency: 'high'
      });
      const headers = { ...r.headers } as Record<string, string>;
      delete headers['Content-Length'];
      const res = await fetch(r.endpoint, { method: 'POST', headers, body: r.body, redirect: 'manual' });
      if (res.status === 404 || res.status === 410) await admin.rpc('push_drop', { p_endpoint: d.endpoint });
      if (!res.ok) console.error('push', res.status, (await res.text()).slice(0, 200));
      return res.ok;
    } catch (e) {
      console.error('push', (e as Error).message);
      return false;
    }
  }));
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return reply(405, { ok: false });
  try {
    const b = await req.json().catch(() => ({}));
    const action = String(b.action ?? '');
    const k = await keys();
    if (action === 'key') return reply(200, { ok: true, publicKey: k.publicKey });

    if (action === 'self-remind') {
      // 예약 작업(pg_cron)만 부른다: x-cron-secret(DB의 private 열쇠) 또는 service_role 키
      const bearer = (req.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '').trim();
      const given = (req.headers.get('x-cron-secret') ?? '').trim();
      let allowed = Boolean(bearer) && sameSecret(bearer, SERVICE_KEY);
      if (!allowed && given) {
        const { data: secret, error } = await admin.rpc('push_cron_secret');
        if (error) throw error;
        allowed = typeof secret === 'string' && sameSecret(given, secret);
      }
      if (!allowed) return reply(401, { ok: false });

      const asked = String(b.targetDate ?? '').trim();
      if (asked && !validDate(asked)) return reply(400, { ok: false });
      const targetDate = asked || kstYesterday();
      const dryRun = b.dryRun === true;

      const { data: rows, error } = await admin.rpc('push_self_remind_targets', { p_target_date: targetDate });
      if (error) throw error;

      // 선수마다 한 번, 그 선수의 기기 모두에 보낸다. 잠금 화면에 일지 내용은 넣지 않는다
      const byPlayer = new Map<string, { name: string; devices: any[] }>();
      for (const r of (rows ?? []) as any[]) {
        if (!r || !r.player_id || !r.endpoint) continue;
        const cur = byPlayer.get(r.player_id) ?? { name: r.name || '', devices: [] };
        cur.devices.push({ endpoint: r.endpoint, keys: { p256dh: r.p256dh, auth: r.auth } });
        byPlayer.set(r.player_id, cur);
      }
      const deviceCount = [...byPlayer.values()].reduce((s, p) => s + p.devices.length, 0);
      if (dryRun) return reply(200, { ok: true, targetDate, players: byPlayer.size, sent: 0, devices: deviceCount, dryRun: true });

      const note = {
        title: '어제 작성한 피드백을 확인하세요',
        body: '눌러서 어제 느낀 점과 보완점을 다시 보세요.',
        go: 'self-remind',
        tag: 'self-remind-' + targetDate
      };
      let sent = 0, devices = 0;
      for (const p of byPlayer.values()) {
        const results = await deliver(p.devices, note, k);
        sent += results.filter(Boolean).length;
        devices += results.length;
      }
      return reply(200, { ok: true, targetDate, players: byPlayer.size, sent, devices });
    }

    if (!['entry', 'feedback', 'join', 'test'].includes(action)) return reply(400, { ok: false });
    const about = action === 'entry' || action === 'feedback';

    const token = (req.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '');
    const { data: got } = await admin.auth.getUser(token);
    if (!got?.user) return reply(401, { ok: false });
    const entryId = String(b.entryId ?? '');
    if (about && !/^[0-9a-f-]{36}$/i.test(entryId)) return reply(400, { ok: false });

    const { data: job, error } = await admin.rpc('push_claim', { p_user: got.user.id, p_kind: action, p_entry: about ? entryId : null });
    if (error) throw error;
    if (!job) return reply(200, { ok: true, sent: 0 });

    // 잠금 화면에 뜨므로 기록이나 피드백 내용은 넣지 않는다
    const note = action === 'entry'
      ? { title: `${job.name} 선수가 일지를 등록했습니다`, body: '확인하고 피드백을 작성하세요.', go: 'pending', tag: 'entry-' + entryId }
      : action === 'feedback'
        ? { title: `${job.name ? job.name + ' 코치의' : '코치'} 피드백이 도착했습니다`, body: '눌러서 확인하세요.', go: 'notes', tag: 'feedback-' + entryId + '-' + got.user.id.slice(0, 8) }
        : action === 'join'
          ? { title: '코치 합류 요청이 있습니다', body: `${job.name} 코치의 요청을 확인하세요.`, go: 'pending', tag: 'join-' + got.user.id }
          : { title: '알림이 켜졌습니다', body: '앞으로 이렇게 알려 드립니다.', go: '', tag: 'test' };

    const results = await deliver(job.devices, note, k);
    return reply(200, { ok: true, sent: results.filter(Boolean).length, devices: results.length });
  } catch (e) {
    console.error('push', (e as Error)?.message ?? e);
    return reply(500, { ok: false });
  }
});
