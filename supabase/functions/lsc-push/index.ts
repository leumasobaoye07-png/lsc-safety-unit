// lsc-push — sends Web Push for a chat message or emergency alert. Same contract and logic as
// api/push.js on Vercel, moved here because some Nigerian mobile networks (Airtel confirmed)
// can't reach *.vercel.app; Supabase is the one host every phone already depends on.
//
// Caller sends { token, kind, refId }. lsc_push_job checks the session and builds the text
// from the stored row, so pushes can't be forged. verify_jwt is off (the publishable key
// isn't a JWT); auth is the session token check inside lsc_push_job.
import webpush from "npm:web-push@3.6.7";
import { createECDH } from "node:crypto";
import { Buffer } from "node:buffer";

// Must match VAPID_PUBLIC_KEY in index.html, sw.js and api/*.js.
const VAPID_PUBLIC_KEY = "BJfXrCDnnTm1wkQMxrr5Ft988QOPfHLaYjY_oiYTcTm4aT8Gb2mGnoP2iZM86LOc7_kUiiRefSqUOf4Fdeqm4rk";
const VAPID_PRIVATE_KEY = (Deno.env.get("VAPID_PRIVATE_KEY") || "").trim();
const VAPID_SUBJECT = "mailto:admin@lscsafety.app";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const EMERGENCY_WAVES = 3;
const EMERGENCY_GAP_MS = 4000;
const ALLOWED_ORIGINS = [/^https:\/\/lsc-safety-unit(-[a-z0-9-]+)?\.vercel\.app$/, /^http:\/\/localhost(:\d+)?$/];

// Refuse to run with a private key that doesn't belong to the public key (every push would fail).
let VAPID_OK = false;
try {
  const ecdh = createECDH("prime256v1");
  ecdh.setPrivateKey(Buffer.from(VAPID_PRIVATE_KEY, "base64url"));
  VAPID_OK = ecdh.getPublicKey().toString("base64url") === VAPID_PUBLIC_KEY;
  if (VAPID_OK) webpush.setVapidDetails(VAPID_SUBJECT, VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY);
} catch (e) {
  console.error("VAPID setup failed:", (e as Error).message);
}

async function rpc(fn: string, args: unknown) {
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { "Content-Type": "application/json", apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}` },
    body: JSON.stringify(args),
  });
  const data = await r.json().catch(() => null);
  if (!r.ok) throw new Error(data?.message || `rpc ${fn} ${r.status}`);
  return data;
}

function cors(origin: string | null) {
  const ok = origin && ALLOWED_ORIGINS.some(re => re.test(origin));
  return {
    "Access-Control-Allow-Origin": ok ? origin! : "https://lsc-safety-unit.vercel.app",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "content-type, apikey, authorization, x-client-info",
    "Vary": "Origin",
  };
}

Deno.serve(async req => {
  const headers = { ...cors(req.headers.get("origin")), "Content-Type": "application/json" };
  const reply = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers });
  if (req.method === "OPTIONS") return new Response(null, { headers });
  if (req.method !== "POST") return reply(405, { error: "method_not_allowed", vapidOk: VAPID_OK });
  if (!VAPID_OK) return reply(500, { error: "vapid_key_mismatch" });

  let body: any;
  try { body = await req.json(); } catch { return reply(400, { error: "bad_request" }); }
  const { token, kind } = body || {};
  const refId = Number(body?.refId);
  if (typeof token !== "string" || !["chat", "emergency"].includes(kind) || !Number.isFinite(refId)) {
    return reply(400, { error: "bad_request" });
  }

  let job: any;
  try {
    job = await rpc("lsc_push_job", { p_token: token, p_kind: kind, p_ref_id: refId });
  } catch (e) {
    const m = (e as Error).message;
    return reply(m === "invalid_session" ? 401 : m === "not_found" ? 404 : 502, { error: m });
  }

  const isEmergency = kind === "emergency";
  // urgency 'high' = APNs/FCM priority 10: delivered at once even when the phone is idle.
  const options = { TTL: isEmergency ? 86400 : 21600, urgency: "high" as const };
  const expired = new Set<string>();

  // Chat: WhatsApp-style personal titles for people mentioned or replied to.
  const titleFor = (j: any, memberId: string) => {
    if (kind !== "chat" || !memberId || !j.sender) return j.title;
    if ((j.mentions || []).includes(memberId)) return `💬 ${j.sender} mentioned you`;
    if (j.reply_to_member && j.reply_to_member === memberId) return `↩️ ${j.sender} replied to you`;
    return j.title;
  };

  async function sendWave(j: any, wave: number) {
    const ts = Date.now();
    const subs = (j.subscriptions || []).filter((s: any) => !expired.has(s.endpoint));
    const results = await Promise.allSettled(subs.map(async (s: any) => {
      const payload = JSON.stringify({ title: titleFor(j, s.member_id), body: j.body, type: kind, refId, wave, timestamp: ts });
      try {
        await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, options);
        return true;
      } catch (err: any) {
        if (err.statusCode === 404 || err.statusCode === 410) expired.add(s.endpoint);
        console.warn("push failed", err.statusCode, err.body || err.message);
        return false;
      }
    }));
    return { sent: results.filter(r => r.status === "fulfilled" && r.value).length, total: results.length };
  }

  const first = await sendWave(job, 1);
  let waves = 1;

  // Emergency: phones ignore custom vibration when the app is closed, so re-send to make each
  // phone alert again. Each wave re-checks the alert, so cancelling it stops the rest.
  if (isEmergency) {
    for (let wave = 2; wave <= EMERGENCY_WAVES; wave++) {
      await new Promise(r => setTimeout(r, EMERGENCY_GAP_MS));
      let again;
      try { again = await rpc("lsc_push_job", { p_token: token, p_kind: kind, p_ref_id: refId }); }
      catch { break; } // cancelled, expired (>2 min) or session gone
      await sendWave(again, wave);
      waves = wave;
    }
  }

  if (expired.size) await rpc("lsc_push_remove", { p_token: token, p_endpoints: [...expired] }).catch(() => {});
  return reply(200, { sent: first.sent, failed: first.total - first.sent, expired: expired.size, total: first.total, waves });
});
