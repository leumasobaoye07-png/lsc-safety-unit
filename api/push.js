// api/push.js — sends Web Push for a chat message or emergency alert.
// Caller sends { token, kind, refId }. The DB checks the session and builds the
// notification text from the stored row, so pushes can't be forged or spammed.

const webpush = require('web-push');

const { VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY } = process.env;
// Same public values as index.html; all access is checked inside the lsc_* functions.
const SUPABASE_URL = 'https://rpgskgleoltfaiadeyot.supabase.co';
const SUPABASE_ANON_KEY = 'sb_publishable_ka3e0ngwN0PeLMeRYqgD6w_1FrDeiVW';
const rawSubject = (process.env.VAPID_SUBJECT || '').trim();
const VAPID_SUBJECT = /^(mailto:|https:)/.test(rawSubject) ? rawSubject : 'mailto:admin@lscsafety.app';

webpush.setVapidDetails(VAPID_SUBJECT, VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY);

async function rpc(fn, args) {
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${SUPABASE_ANON_KEY}` },
    body: JSON.stringify(args),
  });
  const data = await r.json().catch(() => null);
  if (!r.ok) { const e = new Error(data?.message || `rpc ${fn} ${r.status}`); e.status = r.status; throw e; }
  return data;
}

module.exports = async function handler(req, res) {
  if (req.method !== 'POST') return res.status(405).json({ error: 'Method not allowed' });

  const { token, kind, refId } = req.body || {};
  if (!token || !['chat', 'emergency'].includes(kind) || !Number.isFinite(Number(refId))) {
    return res.status(400).json({ error: 'bad_request' });
  }

  let job;
  try {
    job = await rpc('lsc_push_job', { p_token: token, p_kind: kind, p_ref_id: Number(refId) });
  } catch (e) {
    const code = e.message === 'invalid_session' ? 401 : e.message === 'not_found' ? 404 : 502;
    return res.status(code).json({ error: e.message });
  }

  const isEmergency = kind === 'emergency';
  const payload = JSON.stringify({ title: job.title, body: job.body, type: kind, timestamp: Date.now() });
  const options = { TTL: isEmergency ? 86400 : 3600, urgency: isEmergency ? 'high' : 'normal' };

  const expired = [];
  const results = await Promise.allSettled(job.subscriptions.map(async s => {
    try {
      await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, options);
      return true;
    } catch (err) {
      if (err.statusCode === 404 || err.statusCode === 410) expired.push(s.endpoint);
      console.warn('push failed', err.statusCode, err.body || err.message);
      return false;
    }
  }));

  if (expired.length) await rpc('lsc_push_remove', { p_token: token, p_endpoints: expired }).catch(() => {});

  const sent = results.filter(r => r.status === 'fulfilled' && r.value).length;
  return res.status(200).json({ sent, failed: results.length - sent, expired: expired.length, total: results.length });
};
