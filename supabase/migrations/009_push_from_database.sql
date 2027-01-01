-- 009: pushes are sent by the database, not by the sender's phone.
--
-- Why: some Nigerian networks (Airtel confirmed) can't reach *.vercel.app. When a member on
-- such a network raised an emergency, the alert row was saved (Supabase is reachable) but the
-- phone's call to /api/push never arrived, so nobody was notified. Now an AFTER INSERT trigger
-- on emergency_alerts / messages calls /api/push server-to-server with the cron secret (the same
-- path pg_cron already uses for /api/reminders). The VAPID private key stays on Vercel.
--
-- Applied in two steps (see bottom): step 1 is additive; step 2 switches the trigger on and, in
-- the same transaction, empties lsc_push_job's recipient list so phones still calling /api/push
-- themselves (old cached app versions) can't cause a second push.

-- ── Step 1 ─────────────────────────────────────────────────────────────────

-- Same output as lsc_push_job, authorised by the cron secret instead of a member session.
-- 'probe' returns no recipients: used to test the whole trigger -> Vercel -> DB chain silently.
create or replace function lsc_push_job_server(p_secret text, p_kind text, p_ref_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare title text; body text; excl text; ments text[] := '{}'; reply_member text; sender text;
begin
  if p_secret is distinct from (select value from lsc_config where key = 'cron_secret') then raise exception 'forbidden'; end if;
  if p_kind = 'probe' then
    return jsonb_build_object('title', 'probe', 'body', 'probe', 'type', 'probe', 'subscriptions', '[]'::jsonb);
  elsif p_kind = 'emergency' then
    select '🚨 EMERGENCY — LSC Safety', message || ' — ' || raised_by into title, body
      from emergency_alerts where id = p_ref_id and active and timestamp > now() - interval '2 minutes';
  elsif p_kind = 'chat' then
    select '💬 ' || x.sender_name,
           coalesce(nullif(left(x.text, 140), ''), case x.media_type when 'image' then '📷 Photo' when 'audio' then '🎤 Voice note' end),
           x.sender_id, x.mentions, o.sender_id, x.sender_name
      into title, body, excl, ments, reply_member, sender
      from messages x left join messages o on o.id = x.reply_to
     where x.id = p_ref_id and x.timestamp > now() - interval '2 minutes';
  else
    raise exception 'bad_request';
  end if;
  if title is null then raise exception 'not_found'; end if;
  return jsonb_build_object('title', title, 'body', body, 'type', p_kind, 'sender', sender,
    'mentions', to_jsonb(coalesce(ments, '{}')), 'reply_to_member', reply_member,
    'subscriptions', (select coalesce(jsonb_agg(jsonb_build_object('endpoint', endpoint, 'p256dh', p256dh, 'auth', auth, 'member_id', member_id)), '[]')
                        from push_subscriptions where excl is null or member_id <> excl));
end $$;
revoke all on function lsc_push_job_server(text, text, bigint) from public;
grant execute on function lsc_push_job_server(text, text, bigint) to anon, authenticated;

-- Queue the push call. Never raises: an alert must be saved even if the call can't be queued.
-- pg_net sends after commit; 30s covers the 3 emergency waves (~8s).
create or replace function _lsc_push_dispatch(p_kind text, p_ref_id bigint) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform net.http_post(
    url := 'https://lsc-safety-unit.vercel.app/api/push',
    headers := jsonb_build_object('Content-Type', 'application/json',
                                  'x-cron-secret', (select value from lsc_config where key = 'cron_secret')),
    body := jsonb_build_object('kind', p_kind, 'refId', p_ref_id),
    timeout_milliseconds := 30000);
exception when others then
  raise warning 'lsc push dispatch failed: %', sqlerrm;
end $$;
revoke all on function _lsc_push_dispatch(text, bigint) from public, anon, authenticated;

-- ── Step 2 ─────────────────────────────────────────────────────────────────

create or replace function _lsc_push_on_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name = 'emergency_alerts' then
    if new.active then perform _lsc_push_dispatch('emergency', new.id); end if;
  else
    perform _lsc_push_dispatch('chat', new.id);
  end if;
  return null;
end $$;
revoke all on function _lsc_push_on_insert() from public, anon, authenticated;

drop trigger if exists lsc_push_emergency on emergency_alerts;
create trigger lsc_push_emergency after insert on emergency_alerts
  for each row execute function _lsc_push_on_insert();
drop trigger if exists lsc_push_chat on messages;
create trigger lsc_push_chat after insert on messages
  for each row execute function _lsc_push_on_insert();

-- Phones still call /api/push with their session (old cached versions). Keep the function and its
-- checks so those calls succeed, but hand back no recipients: the trigger has already sent it.
create or replace function lsc_push_job(p_token uuid, p_kind text, p_ref_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  if p_kind not in ('emergency', 'chat') then raise exception 'bad_request'; end if;
  return jsonb_build_object('title', '', 'body', '', 'type', p_kind, 'subscriptions', '[]'::jsonb, 'sent_by', 'database');
end $$;
