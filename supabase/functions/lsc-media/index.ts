// lsc-media — signed URLs for chat photos and voice notes.
//
// The bucket is private. Phones never hold a storage key: they send their Living Shield
// session token, this function checks it with lsc_whoami, then returns short-lived URLs.
//   { action: "upload", token, kind: "image"|"audio", mime }  -> { path, signedUrl }
//   { action: "sign",   token, paths: [...] }                 -> { urls: { path: url } }
//   { action: "cleanup", token, paths: [...] }                -> removes files whose message is gone
// verify_jwt is off (the publishable key isn't a JWT); auth is the session token check.
import { createClient } from "jsr:@supabase/supabase-js@2";

const BUCKET = "lsc-chat-media";
const PATH_RE = /^chat\/[0-9a-f-]{36}\.(jpg|m4a|webm|ogg)$/;
const EXT: Record<string, string> = {
  "image/jpeg": "jpg",
  "audio/mp4": "m4a",
  "audio/aac": "m4a",
  "audio/webm": "webm",
  "audio/ogg": "ogg",
};
const ALLOWED_ORIGINS = [
  /^https:\/\/(www\.)?livingshield\.com\.ng$/,
  /^https:\/\/lsc-safety-unit(-[a-z0-9-]+)?\.vercel\.app$/,
  /^http:\/\/localhost(:\d+)?$/,
];

const admin = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false } },
);

function cors(origin: string | null) {
  const ok = origin && ALLOWED_ORIGINS.some(re => re.test(origin));
  return {
    "Access-Control-Allow-Origin": ok ? origin! : "https://livingshield.com.ng",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "content-type, apikey, authorization, x-client-info",
    "Vary": "Origin",
  };
}

Deno.serve(async req => {
  const headers = { ...cors(req.headers.get("origin")), "Content-Type": "application/json" };
  const reply = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers });
  if (req.method === "OPTIONS") return new Response(null, { headers });
  if (req.method !== "POST") return reply(405, { error: "method_not_allowed" });

  let body: any;
  try { body = await req.json(); } catch { return reply(400, { error: "bad_request" }); }
  const { action, token } = body || {};
  if (typeof token !== "string" || token.length < 30) return reply(401, { error: "invalid_session" });

  const who = await admin.rpc("lsc_whoami", { p_token: token });
  if (who.error || !who.data?.id) return reply(401, { error: "invalid_session" });

  if (action === "upload") {
    const ext = EXT[String(body.mime || "").split(";")[0].trim()];
    if (!ext || !["image", "audio"].includes(body.kind)) return reply(400, { error: "bad_type" });
    if ((body.kind === "image") !== (ext === "jpg")) return reply(400, { error: "bad_type" });
    const path = `chat/${crypto.randomUUID()}.${ext}`;
    const { data, error } = await admin.storage.from(BUCKET).createSignedUploadUrl(path);
    if (error) return reply(502, { error: "storage_error" });
    return reply(200, { path, signedUrl: data.signedUrl });
  }

  const paths: string[] = Array.isArray(body.paths) ? body.paths.filter((p: unknown) => typeof p === "string" && PATH_RE.test(p as string)).slice(0, 100) : [];

  if (action === "sign") {
    if (!paths.length) return reply(200, { urls: {} });
    const { data, error } = await admin.storage.from(BUCKET).createSignedUrls(paths, 3600);
    if (error) return reply(502, { error: "storage_error" });
    const urls: Record<string, string> = {};
    for (const d of data || []) if (d.path && d.signedUrl) urls[d.path] = d.signedUrl;
    return reply(200, { urls });
  }

  if (action === "cleanup") {
    // Only delete files no message points to any more (after a delete / clear).
    if (!paths.length) return reply(200, { removed: 0 });
    const { data: still, error } = await admin.from("messages").select("media_path").in("media_path", paths);
    if (error) return reply(502, { error: "db_error" });
    const keep = new Set((still || []).map(r => r.media_path));
    const orphans = paths.filter(p => !keep.has(p));
    if (orphans.length) await admin.storage.from(BUCKET).remove(orphans);
    return reply(200, { removed: orphans.length });
  }

  return reply(400, { error: "bad_action" });
});
