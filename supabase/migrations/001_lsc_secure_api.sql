-- Living Shield: server-side auth + RPC data layer.
-- Additive: safe to run while the old client is live. Tables get locked in 002.

alter table public.members
  add column if not exists pin_bcrypt text,
  add column if not exists failed_attempts int not null default 0,
  add column if not exists locked_until timestamptz,
  add column if not exists must_change_pin boolean not null default false;
alter table public.members alter column pin_hash drop not null;

create table if not exists public.lsc_sessions (
  token uuid primary key default gen_random_uuid(),
  member_id text not null references public.members(id) on delete cascade,
  created_at timestamptz not null default now(),
  last_seen timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '90 days'
);
create index if not exists lsc_sessions_member_idx on public.lsc_sessions(member_id);
alter table public.lsc_sessions enable row level security;

-- Every PIN hash was publicly readable and crackable. Treat all PINs as burned.
update public.members set must_change_pin = true;

-- ───────────────────────── helpers ─────────────────────────
create or replace function public._lsc_member(p_token uuid)
returns public.members language plpgsql security definer set search_path = public, extensions as $$
declare m public.members;
begin
  update lsc_sessions set last_seen = now(), expires_at = greatest(expires_at, now() + interval '90 days')
   where token = p_token and expires_at > now()
   returning member_id into strict m.id;
  select * into m from members where id = m.id;
  return m;
exception when no_data_found then
  raise exception 'invalid_session' using errcode = 'P0001';
end $$;

create or replace function public._lsc_weak_pin(p text)
returns boolean language sql immutable as $$
  select p !~ '^[0-9]{4}$'
      or p ~ '^(.)\1{3}$'
      or p in ('0123','1234','2345','3456','4567','5678','6789','9876','8765','7654','6543','5432','4321','3210',
               '1111','2222','3333','4444','5555','6666','7777','8888','9999','1212','3434','5656','0000')
$$;

create or replace function public._lsc_public_member(m public.members)
returns jsonb language sql immutable as $$
  select jsonb_build_object('id', m.id, 'name', m.name, 'role', m.role, 'must_change_pin', m.must_change_pin)
$$;

-- ───────────────────────── auth ─────────────────────────
create or replace function public.lsc_members()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'role', role) order by created_at nulls last, name), '[]')
  from members
$$;

create or replace function public.lsc_login(p_member_id text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare m members; ok boolean := false; t uuid;
begin
  select * into m from members where id = p_member_id for update;
  if not found then return jsonb_build_object('error', 'invalid_login'); end if;
  if m.locked_until is not null and m.locked_until > now() then
    return jsonb_build_object('error', 'locked', 'minutes', ceil(extract(epoch from m.locked_until - now()) / 60)::int);
  end if;

  if m.pin_bcrypt is not null then
    ok := m.pin_bcrypt = crypt(p_pin, m.pin_bcrypt);
  elsif m.pin_hash is not null then
    ok := m.pin_hash = encode(digest(p_pin, 'sha256'), 'hex');
    if ok then update members set pin_bcrypt = crypt(p_pin, gen_salt('bf', 10)), pin_hash = null where id = m.id; end if;
  end if;

  if not ok then
    -- Return (not raise) so the counter commits.
    update members set failed_attempts = failed_attempts + 1,
      locked_until = case when failed_attempts + 1 >= 5 then now() + interval '15 minutes' else null end
    where id = m.id returning * into m;
    return jsonb_build_object('error', case when m.locked_until is not null then 'locked' else 'invalid_login' end,
                              'minutes', 15, 'attempts_left', greatest(0, 5 - m.failed_attempts));
  end if;

  update members set failed_attempts = 0, locked_until = null where id = m.id;
  insert into lsc_sessions(member_id) values (m.id) returning token into t;
  select * into m from members where id = m.id;
  return jsonb_build_object('token', t, 'member', _lsc_public_member(m));
end $$;

create or replace function public.lsc_logout(p_token uuid)
returns void language sql security definer set search_path = public as $$
  delete from lsc_sessions where token = p_token
$$;

create or replace function public.lsc_change_pin(p_token uuid, p_new_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare m members := _lsc_member(p_token);
begin
  if _lsc_weak_pin(p_new_pin) then raise exception 'weak_pin'; end if;
  update members set pin_bcrypt = crypt(p_new_pin, gen_salt('bf', 10)), pin_hash = null, must_change_pin = false
   where id = m.id returning * into m;
  delete from lsc_sessions where member_id = m.id and token <> p_token;
  return _lsc_public_member(m);
end $$;

-- Admin resets a member's PIN; member must change it at next login.
create or replace function public.lsc_reset_pin(p_token uuid, p_member_id text, p_temp_pin text)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare m members := _lsc_member(p_token);
begin
  if m.role <> 'admin' then raise exception 'forbidden'; end if;
  if p_temp_pin !~ '^[0-9]{4}$' then raise exception 'weak_pin'; end if;
  update members set pin_bcrypt = crypt(p_temp_pin, gen_salt('bf', 10)), pin_hash = null,
    must_change_pin = true, failed_attempts = 0, locked_until = null where id = p_member_id;
  delete from lsc_sessions where member_id = p_member_id;
end $$;

-- ───────────────────────── reads ─────────────────────────
create or replace function public.lsc_load(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  return jsonb_build_object(
    'me', _lsc_public_member(m),
    'clock_events',   (select coalesce(jsonb_agg(c order by c.timestamp desc), '[]') from (select * from clock_events order by timestamp desc limit 500) c),
    'incidents',      (select coalesce(jsonb_agg(i order by i.timestamp desc), '[]') from incidents i),
    'messages',       (select coalesce(jsonb_agg(x order by x.id), '[]') from (select * from messages order by id desc limit 200) x),
    'announcements',  (select coalesce(jsonb_agg(a order by a.timestamp desc), '[]') from announcements a),
    'emergency',      (select to_jsonb(e) from emergency_alerts e where active order by timestamp desc limit 1),
    'cover_requests', (select coalesce(jsonb_agg(c order by c.timestamp desc), '[]') from cover_requests c),
    'special_events', (select coalesce(jsonb_agg(s order by s.event_date), '[]') from special_events s),
    'absence_notes',  (select coalesce(jsonb_agg(a), '[]') from absence_notes a)
  );
end $$;

-- Lightweight poll: deltas since last seen ids + current alert.
create or replace function public.lsc_sync(p_token uuid, p_msg_after bigint, p_clock_after bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  return jsonb_build_object(
    'messages',     (select coalesce(jsonb_agg(x order by x.id), '[]') from messages x where x.id > coalesce(p_msg_after, 0)),
    'clock_events', (select coalesce(jsonb_agg(c order by c.id), '[]') from clock_events c where c.id > coalesce(p_clock_after, 0)),
    'emergency',    (select to_jsonb(e) from emergency_alerts e where active order by timestamp desc limit 1)
  );
end $$;

-- ───────────────────────── writes ─────────────────────────
create or replace function public.lsc_write(p_token uuid, p_action text, p jsonb default '{}')
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  m members := _lsc_member(p_token);
  is_admin boolean := m.role = 'admin';
  target members;
  r jsonb;
begin
  case p_action
  when 'clock' then
    if coalesce(p->>'member_id', m.id) <> m.id and not is_admin then raise exception 'forbidden'; end if;
    select * into target from members where id = coalesce(p->>'member_id', m.id);
    if not found then raise exception 'not_found'; end if;
    if p->>'action' not in ('Clock In', 'Clock Out') then raise exception 'bad_request'; end if;
    insert into clock_events(member_id, member_name, action, role_id, role_label, duty_label)
      values (target.id, target.name, p->>'action', p->>'role_id', p->>'role_label', p->>'duty_label')
      returning to_jsonb(clock_events.*) into r;

  when 'message' then
    if length(trim(coalesce(p->>'text', ''))) = 0 or length(p->>'text') > 2000 then raise exception 'bad_request'; end if;
    insert into messages(sender_id, sender_name, text) values (m.id, m.name, trim(p->>'text'))
      returning to_jsonb(messages.*) into r;

  when 'emergency_raise' then
    if length(trim(coalesce(p->>'message', ''))) = 0 then raise exception 'bad_request'; end if;
    insert into emergency_alerts(message, raised_by, active) values (left(trim(p->>'message'), 500), m.name, true)
      returning to_jsonb(emergency_alerts.*) into r;

  when 'emergency_dismiss' then
    if not is_admin then raise exception 'forbidden'; end if;
    update emergency_alerts set active = false where active;

  when 'announcement_post' then
    if not is_admin then raise exception 'forbidden'; end if;
    insert into announcements(text, author) values (trim(p->>'text'), m.name) returning to_jsonb(announcements.*) into r;

  when 'announcement_delete' then
    if not is_admin then raise exception 'forbidden'; end if;
    delete from announcements where id = (p->>'id')::bigint;

  when 'incident_submit' then
    insert into incidents(reporter, reporter_id, location, type, description)
      values (p->>'reporter', m.id, p->>'location', p->>'type', p->>'description') returning to_jsonb(incidents.*) into r;

  when 'incident_status' then
    if not is_admin then raise exception 'forbidden'; end if;
    update incidents set status = p->>'status' where id = (p->>'id')::bigint returning to_jsonb(incidents.*) into r;

  when 'cover_request' then
    insert into cover_requests(requester_id, requester_name, duty_date, role_label, reason, status)
      values (m.id, m.name, p->>'duty_date', p->>'role_label', p->>'reason', 'open') returning to_jsonb(cover_requests.*) into r;

  when 'cover_accept' then
    update cover_requests set status = 'accepted', acceptor_name = m.name
      where id = (p->>'id')::bigint and status = 'open' and requester_id <> m.id returning to_jsonb(cover_requests.*) into r;
    if r is null then raise exception 'not_available'; end if;

  when 'event_schedule' then
    if not is_admin then raise exception 'forbidden'; end if;
    insert into special_events(title, event_date, event_time, description, assigned_ids)
      values (p->>'title', (p->>'event_date')::date, p->>'event_time', p->>'description',
              coalesce(array(select jsonb_array_elements_text(p->'assigned_ids')), '{}'))
      returning to_jsonb(special_events.*) into r;

  when 'event_delete' then
    if not is_admin then raise exception 'forbidden'; end if;
    delete from special_events where id = (p->>'id')::bigint;

  when 'absence_note' then
    if not is_admin then raise exception 'forbidden'; end if;
    insert into absence_notes(member_id, type, note, service_date)
      values (p->>'member_id', p->>'type', p->>'note', nullif(p->>'service_date', '')::date)
      returning to_jsonb(absence_notes.*) into r;

  else raise exception 'unknown_action';
  end case;
  return coalesce(r, '{}'::jsonb);
end $$;

-- ───────────────────────── push ─────────────────────────
create or replace function public.lsc_push_save(p_token uuid, p_endpoint text, p_p256dh text, p_auth text)
returns void language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  insert into push_subscriptions(member_id, endpoint, p256dh, auth) values (m.id, p_endpoint, p_p256dh, p_auth)
  on conflict (endpoint) do update set member_id = excluded.member_id, p256dh = excluded.p256dh, auth = excluded.auth;
end $$;

-- Browser rotated keys. Knowing the old endpoint (a secret URL) authorises the swap.
create or replace function public.lsc_push_rotate(p_old_endpoint text, p_endpoint text, p_p256dh text, p_auth text)
returns void language plpgsql security definer set search_path = public as $$
begin
  update push_subscriptions set endpoint = p_endpoint, p256dh = p_p256dh, auth = p_auth where endpoint = p_old_endpoint;
end $$;

-- Called by /api/push. Content comes from the DB row, not the caller, so pushes can't be spoofed.
create or replace function public.lsc_push_job(p_token uuid, p_kind text, p_ref_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token); title text; body text; excl text;
begin
  if p_kind = 'emergency' then
    select '🚨 EMERGENCY — LSC Safety', message || ' — ' || raised_by into title, body
      from emergency_alerts where id = p_ref_id and active and timestamp > now() - interval '2 minutes';
  elsif p_kind = 'chat' then
    select '💬 ' || sender_name, left(text, 140), sender_id into title, body, excl
      from messages where id = p_ref_id and sender_id = m.id and timestamp > now() - interval '2 minutes';
  else
    raise exception 'bad_request';
  end if;
  if title is null then raise exception 'not_found'; end if;
  return jsonb_build_object('title', title, 'body', body, 'type', p_kind,
    'subscriptions', (select coalesce(jsonb_agg(jsonb_build_object('endpoint', endpoint, 'p256dh', p256dh, 'auth', auth)), '[]')
                        from push_subscriptions where excl is null or member_id <> excl));
end $$;

create or replace function public.lsc_push_remove(p_token uuid, p_endpoints text[])
returns void language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  delete from push_subscriptions where endpoint = any(p_endpoints);
end $$;

-- ───────────────────────── grants ─────────────────────────
revoke all on function public._lsc_member(uuid), public._lsc_public_member(public.members) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array[
    'lsc_members()', 'lsc_login(text,text)', 'lsc_logout(uuid)', 'lsc_change_pin(uuid,text)',
    'lsc_reset_pin(uuid,text,text)', 'lsc_load(uuid)', 'lsc_sync(uuid,bigint,bigint)', 'lsc_write(uuid,text,jsonb)',
    'lsc_push_save(uuid,text,text,text)', 'lsc_push_rotate(text,text,text,text)', 'lsc_push_job(uuid,text,bigint)',
    'lsc_push_remove(uuid,text[])']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
end $$;
