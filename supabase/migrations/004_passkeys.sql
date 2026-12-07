-- Living Shield: Face ID / fingerprint login (WebAuthn passkeys).
-- Signatures are verified in /api/passkey (Postgres can't verify ES256). The lsc_pk_* functions
-- trust that server, so each one requires passkey_secret, which only Vercel holds (PASSKEY_SECRET).
-- Additive: the PIN login is unchanged.

create table if not exists public.lsc_passkeys (
  id          text primary key,                 -- credential id, base64url
  member_id   text not null references public.members(id) on delete cascade,
  public_key  text not null,                    -- COSE key, base64url
  counter     bigint not null default 0,
  transports  text[],
  device      text,
  created_at  timestamptz not null default now(),
  last_used   timestamptz
);
create index if not exists lsc_passkeys_member_idx on public.lsc_passkeys(member_id);

create table if not exists public.lsc_passkey_challenges (
  id         uuid primary key default gen_random_uuid(),
  kind       text not null check (kind in ('register', 'login')),
  challenge  text not null,
  member_id  text references public.members(id) on delete cascade,
  expires_at timestamptz not null default now() + interval '5 minutes'
);

insert into public.lsc_config values ('passkey_secret', encode(extensions.gen_random_bytes(32), 'hex')) on conflict do nothing;

do $$ declare t text; begin
  foreach t in array array['lsc_passkeys', 'lsc_passkey_challenges'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

create or replace function public._lsc_pk_check(p_secret text)
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if p_secret is null or p_secret is distinct from (select value from lsc_config where key = 'passkey_secret') then
    raise exception 'forbidden';
  end if;
end $$;

-- ───────────── server-only (secret-gated) ─────────────
-- Store a challenge. Register needs a valid session; login is anonymous (discoverable passkey).
create or replace function public.lsc_pk_begin(p_secret text, p_kind text, p_challenge text, p_token uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members; cid uuid;
begin
  perform _lsc_pk_check(p_secret);
  delete from lsc_passkey_challenges where expires_at < now();
  if p_kind = 'register' then
    m := _lsc_member(p_token);
    if (select count(*) from lsc_passkeys where member_id = m.id) >= 5 then raise exception 'too_many_passkeys'; end if;
  elsif p_kind <> 'login' then
    raise exception 'bad_request';
  end if;
  insert into lsc_passkey_challenges(kind, challenge, member_id) values (p_kind, p_challenge, m.id) returning id into cid;
  return jsonb_build_object('challenge_id', cid,
    'member', case when m.id is null then null else jsonb_build_object('id', m.id, 'name', m.name) end,
    'exclude', coalesce((select jsonb_agg(jsonb_build_object('id', k.id, 'transports', k.transports))
                         from lsc_passkeys k where k.member_id = m.id), '[]'));
end $$;

-- Consume a challenge (single use). For register the same session must finish what it started.
create or replace function public.lsc_pk_take(p_secret text, p_challenge_id uuid, p_kind text, p_token uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c lsc_passkey_challenges;
begin
  perform _lsc_pk_check(p_secret);
  delete from lsc_passkey_challenges where id = p_challenge_id and kind = p_kind returning * into c;
  if c.id is null or c.expires_at < now() then raise exception 'challenge_expired'; end if;
  if p_kind = 'register' and (_lsc_member(p_token)).id is distinct from c.member_id then raise exception 'forbidden'; end if;
  return jsonb_build_object('challenge', c.challenge, 'member_id', c.member_id);
end $$;

create or replace function public.lsc_pk_get(p_secret text, p_id text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _lsc_pk_check(p_secret);
  return (select jsonb_build_object('id', k.id, 'member_id', k.member_id, 'public_key', k.public_key,
                                    'counter', k.counter, 'transports', k.transports)
          from lsc_passkeys k where k.id = p_id);
end $$;

create or replace function public.lsc_pk_add(p_secret text, p_member_id text, p_id text, p_public_key text,
                                             p_counter bigint, p_transports text[], p_device text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform _lsc_pk_check(p_secret);
  insert into lsc_passkeys(id, member_id, public_key, counter, transports, device)
  values (p_id, p_member_id, p_public_key, coalesce(p_counter, 0), p_transports, left(p_device, 60));
end $$;

-- Verified assertion → new session, same shape as lsc_login.
create or replace function public.lsc_pk_login(p_secret text, p_id text, p_counter bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members; t uuid;
begin
  perform _lsc_pk_check(p_secret);
  update lsc_passkeys set counter = greatest(counter, coalesce(p_counter, 0)), last_used = now()
   where id = p_id returning member_id into m.id;
  if m.id is null then raise exception 'unknown_passkey'; end if;
  select * into m from members where id = m.id;
  insert into lsc_sessions(member_id) values (m.id) returning token into t;
  return jsonb_build_object('token', t, 'member', _lsc_public_member(m));
end $$;

-- ───────────── member-facing (session-gated) ─────────────
create or replace function public.lsc_passkeys_mine(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', k.id, 'device', k.device, 'created_at', k.created_at,
                                                       'last_used', k.last_used) order by k.created_at), '[]')
          from lsc_passkeys k where k.member_id = m.id);
end $$;

create or replace function public.lsc_passkey_remove(p_token uuid, p_id text)
returns void language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  delete from lsc_passkeys where id = p_id and member_id = m.id;
end $$;

-- Admin PIN reset now also revokes Face ID (lost or handed-over phone).
create or replace function public.lsc_reset_pin(p_token uuid, p_member_id text, p_temp_pin text)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare m members := _lsc_member(p_token);
begin
  if m.role <> 'admin' then raise exception 'forbidden'; end if;
  if p_temp_pin !~ '^[0-9]{4}$' then raise exception 'weak_pin'; end if;
  update members set pin_bcrypt = crypt(p_temp_pin, gen_salt('bf', 10)), pin_hash = null,
    must_change_pin = true, failed_attempts = 0, locked_until = null where id = p_member_id;
  delete from lsc_sessions where member_id = p_member_id;
  delete from lsc_passkeys where member_id = p_member_id;
end $$;

-- lsc_team: add has_passkey.
create or replace function public.lsc_team(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  if m.role <> 'admin' then raise exception 'forbidden'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', x.id, 'name', x.name, 'role', x.role, 'active', x.active, 'camera_ok', x.camera_ok,
      'sundays', x.sundays, 'max_per_month', x.max_per_month, 'fixed_role', x.fixed_role,
      'must_change_pin', x.must_change_pin, 'locked', coalesce(x.locked_until > now(), false),
      'has_push', exists (select 1 from push_subscriptions p where p.member_id = x.id),
      'has_passkey', exists (select 1 from lsc_passkeys k where k.member_id = x.id),
      'unavailable', (select coalesce(jsonb_agg(jsonb_build_object('day', u.day, 'note', u.note) order by u.day), '[]')
                      from lsc_unavailable u where u.member_id = x.id and u.day >= current_date)
    ) order by x.created_at nulls last, x.name), '[]') from members x);
end $$;

-- ───────────── grants ─────────────
revoke all on function public._lsc_pk_check(text) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array[
    'lsc_pk_begin(text,text,text,uuid)', 'lsc_pk_take(text,uuid,text,uuid)', 'lsc_pk_get(text,text)',
    'lsc_pk_add(text,text,text,text,bigint,text[],text)', 'lsc_pk_login(text,text,bigint)',
    'lsc_passkeys_mine(uuid)', 'lsc_passkey_remove(uuid,text)', 'lsc_reset_pin(uuid,text,text)', 'lsc_team(uuid)']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
end $$;
