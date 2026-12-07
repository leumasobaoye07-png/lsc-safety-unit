// api/reminders.js — called every 5 minutes by pg_cron (Supabase) with x-cron-secret.
// The database decides what is due (month summary, Saturday 7pm, 1 hour before,
// draft-ready for admins), logs each one so it is sent exactly once, and returns it here.

const webpush = require('web-push');

const SUPABASE_URL = 'https://rpgskgleoltfaiadeyot.supabase.co';
const SUPABASE_ANON_KEY = 'sb_publishable_ka3e0ngwN0PeLMeRYqgD6w_1FrDeiVW';
const VAPID_PUBLIC_KEY = 'BJfXrCDnnTm1wkQMxrr5Ft988QOPfHLaYjY_oiYTcTm4aT8Gb2mGnoP2iZM86LOc7_kUiiRefSqUOf4Fdeqm4rk';
const rawSubject = (process.env.VAPID_SUBJECT || '').trim();
const VAPID_SUBJECT = /^(mailto:|https:)/.test(rawSubject) ? rawSubject : 'mailto:admin@lscsafety.app';
webpush.setVapidDetails(VAPID_SUBJECT, VAPID_PUBLIC_KEY, (process.env.VAPID_PRIVATE_KEY || '').trim());

async function rpc(fn, args) {
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${SUPABASE_ANON_KEY}` },
    body: JSON.stringify(args),
  });
  const text = await r.text();
  const data = text ? JSON.parse(text) : null;
  if (!r.ok) throw new Error(data?.message || `rpc ${fn} ${r.status}`);
  return data;
}

module.exports = async function handler(req, res) {
  if (req.method !== 'POST') return res.status(405).json({ error: 'Method not allowed' });
  const secret = req.headers['x-cron-secret'];
  if (!secret) return res.status(401).json({ error: 'forbidden' });

  let due;
  try { due = await rpc('lsc_reminders_due', { p_secret: secret }); }
  catch (e) { return res.status(e.message === 'forbidden' ? 401 : 502).json({ error: e.message }); }

  const expired = [];
  let sent = 0, failed = 0;
  await Promise.all(due.flatMap(n => (n.subscriptions || []).map(async s => {
    const payload = JSON.stringify({ title: n.title, body: n.body, type: 'duty', kind: n.kind, timestamp: Date.now() });
    try {
      await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload,
        { TTL: n.kind === 'hour' ? 3600 : 6 * 3600, urgency: n.kind === 'hour' ? 'high' : 'normal' });
      sent++;
    } catch (err) {
      failed++;
      if (err.statusCode === 404 || err.statusCode === 410) expired.push(s.endpoint);
      console.warn('reminder push failed', err.statusCode, err.body || err.message);
    }
  })));

  if (expired.length) await rpc('lsc_reminders_cleanup', { p_secret: secret, p_endpoints: expired }).catch(() => {});
  return res.status(200).json({ due: due.length, sent, failed, expired: expired.length });
};
