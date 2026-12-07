// api/update-subscription.js — called by the service worker when the browser
// rotates a push subscription. Knowing the old endpoint authorises the swap.

// Same public values as index.html; all access is checked inside the lsc_* functions.
const SUPABASE_URL = 'https://rpgskgleoltfaiadeyot.supabase.co';
const SUPABASE_ANON_KEY = 'sb_publishable_ka3e0ngwN0PeLMeRYqgD6w_1FrDeiVW';

module.exports = async function handler(req, res) {
  if (req.method !== 'POST') return res.status(405).json({ error: 'Method not allowed' });

  const { oldEndpoint, subscription } = req.body || {};
  const keys = subscription?.keys || {};
  if (!oldEndpoint || !subscription?.endpoint || !keys.p256dh || !keys.auth) {
    return res.status(400).json({ error: 'bad_request' });
  }

  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/lsc_push_rotate`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${SUPABASE_ANON_KEY}` },
    body: JSON.stringify({ p_old_endpoint: oldEndpoint, p_endpoint: subscription.endpoint, p_p256dh: keys.p256dh, p_auth: keys.auth }),
  });
  return res.status(r.ok ? 200 : 502).json({ ok: r.ok });
};
