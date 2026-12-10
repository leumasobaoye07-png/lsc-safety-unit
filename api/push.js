// api/push.js — sends Web Push for a chat message or emergency alert.
// Two callers, same output (the DB builds the text from the stored row, so pushes can't be forged):
//  - the database (normal path): an AFTER INSERT trigger posts { kind, refId } with x-cron-secret,
//    so a sender on a network that can't reach Vercel (e.g. Airtel) still notifies everyone;
//  - phones { token, kind, refId } (legacy, old cached app versions): still accepted, but the DB
//    now returns no recipients for it, because the trigger has already sent the push.

const webpush = require('web-push');
const crypto = require('crypto');

// Must match VAPID_PUBLIC_KEY in index.html and sw.js (browsers subscribed with it).
const VAPID_PUBLIC_KEY = 'BJfXrCDnnTm1wkQMxrr5Ft988QOPfHLaYjY_oiYTcTm4aT8Gb2mGnoP2iZM86LOc7_kUiiRefSqUOf4Fdeqm4rk';
const VAPID_PRIVATE_KEY = (process.env.VAPID_PRIVATE_KEY || '').trim();
// Same public values as index.html; all access is checked inside the lsc_* functions.
const SUPABASE_URL = 'https://rpgskgleoltfaiadeyot.supabase.co';
const SUPABASE_ANON_KEY = 'sb_publishable_ka3e0ngwN0PeLMeRYqgD6w_1FrDeiVW';
const rawSubject = (process.env.VAPID_SUBJECT || '').trim();
const VAPID_SUBJECT = /^(mailto:|https:)/.test(rawSubject) ? rawSubject : 'mailto:admin@lscsafety.app';

// Detect a private key that doesn't belong to the public key (pushes would all be rejected).
let VAPID_OK = false;
try {
  const ecdh = crypto.createECDH('prime256v1');
  ecdh.setPrivateKey(Buffer.from(VAPID_PRIVATE_KEY, 'base64url'));
  VAPID_OK = ecdh.getPublicKey().toString('base64url') === VAPID_PUBLIC_KEY;
  webpush.setVapidDetails(VAPID_SUBJECT, VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY);
} catch (e) {
  console.error('VAPID setup failed:', e.message);
}

const EMERGENCY_WAVES = 3;
const EMERGENCY_GAP_MS = 4000;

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
  if (req.method !== 'POST') return res.status(405).json({ error: 'Method not allowed', vapidOk: VAPID_OK });
  if (!VAPID_OK) return res.status(500).json({ error: 'vapid_key_mismatch' });

  const secret = req.headers['x-cron-secret'];
  const { token, kind, refId } = req.body || {};
  const kinds = secret ? ['chat', 'emergency', 'probe'] : ['chat', 'emergency'];
  if ((!secret && !token) || !kinds.includes(kind) || !Number.isFinite(Number(refId))) {
    return res.status(400).json({ error: 'bad_request' });
  }
  const loadJob = () => secret
    ? rpc('lsc_push_job_server', { p_secret: secret, p_kind: kind, p_ref_id: Number(refId) })
    : rpc('lsc_push_job', { p_token: token, p_kind: kind, p_ref_id: Number(refId) });
  const removeExpired = eps => secret
    ? rpc('lsc_reminders_cleanup', { p_secret: secret, p_endpoints: eps })
    : rpc('lsc_push_remove', { p_token: token, p_endpoints: eps });

  let job;
  try {
    job = await loadJob();
  } catch (e) {
    const code = e.message === 'invalid_session' || e.message === 'forbidden' ? 401 : e.message === 'not_found' ? 404 : 502;
    return res.status(code).json({ error: e.message });
  }

  const isEmergency = kind === 'emergency';
  // urgency 'high' = APNs/FCM priority 10: delivered immediately even when the phone is idle.
  // 'normal' lets iOS/Android batch or delay it to save battery.
  const options = { TTL: isEmergency ? 86400 : 21600, urgency: 'high' };
  const expired = new Set();

  // Chat: WhatsApp-style personal titles for people mentioned or replied to.
  function titleFor(j, memberId) {
    if (kind !== 'chat' || !memberId || !j.sender) return j.title;
    if ((j.mentions || []).includes(memberId)) return `💬 ${j.sender} mentioned you`;
    if (j.reply_to_member && j.reply_to_member === memberId) return `↩️ ${j.sender} replied to you`;
    return j.title;
  }

  async function sendWave(j, wave) {
    const ts = Date.now();
    const results = await Promise.allSettled(j.subscriptions.filter(s => !expired.has(s.endpoint)).map(async s => {
      const payload = JSON.stringify({ title: titleFor(j, s.member_id), body: j.body, type: kind, refId: Number(refId), wave, timestamp: ts });
      try {
        await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, options);
        return true;
      } catch (err) {
        if (err.statusCode === 404 || err.statusCode === 410) expired.add(s.endpoint);
        console.warn('push failed', err.statusCode, err.body || err.message);
        return false;
      }
    }));
    const sent = results.filter(r => r.status === 'fulfilled' && r.value).length;
    return { sent, total: results.length };
  }

  const first = await sendWave(job, 1);
  let waves = 1;

  // Emergency: phones ignore custom vibration when the app is closed (iOS never supports it;
  // Android 8+ uses its channel settings). Re-sending makes each phone buzz/ring again, like an alarm.
  // Each wave re-checks the alert, so cancelling it stops the remaining waves.
  if (isEmergency) {
    for (let wave = 2; wave <= EMERGENCY_WAVES; wave++) {
      await new Promise(r => setTimeout(r, EMERGENCY_GAP_MS));
      let again;
      try { again = await loadJob(); }
      catch (_) { break; } // cancelled, expired (>2 min) or session gone
      await sendWave(again, wave);
      waves = wave;
    }
  }

  if (expired.size) await removeExpired([...expired]).catch(() => {});

  return res.status(200).json({ sent: first.sent, failed: first.total - first.sent, expired: expired.size, total: first.total, waves });
};
