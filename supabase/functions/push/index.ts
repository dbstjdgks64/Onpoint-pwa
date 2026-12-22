import { createClient } from 'npm:@supabase/supabase-js@2';
import webpush from 'npm:web-push@3.6.7';

// 폰 알림. action: key(공개 키 받기) | entry(선수가 기록함) | feedback(코치가 피드백 보냄) | join(코치가 합류 요청) | test(내 폰에 시험)
// key만 로그인 없이 되고, 나머지는 아래에서 로그인한 사람인지 직접 확인한다.
const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS'
};
const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });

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

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return reply(405, { ok: false });
  try {
    const b = await req.json().catch(() => ({}));
    const action = String(b.action ?? '');
    const k = await keys();
    if (action === 'key') return reply(200, { ok: true, publicKey: k.publicKey });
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

    const results = await Promise.all(job.devices.map(async (d: any) => {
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
    return reply(200, { ok: true, sent: results.filter(Boolean).length, devices: results.length });
  } catch (e) {
    console.error('push', (e as Error)?.message ?? e);
    return reply(500, { ok: false });
  }
});
