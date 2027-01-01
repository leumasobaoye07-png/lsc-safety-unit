-- 008: archive members, admin deletes (incidents, clock records), church attendance counts.
-- Additive: new column, table, trigger and functions. lsc_members / lsc_login / lsc_team are
-- replaced only to hide or refuse archived members (none exist until the new UI archives one).

-- ── Archive ────────────────────────────────────────────────────────────────
alter table members add column if not exists archived_at timestamptz;

-- An archived member can never be put back on the roster by a settings save.
create or replace function _lsc_members_archived_guard() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.archived_at is not null then new.active := false; end if;
  return new;
end $$;
drop trigger if exists lsc_members_archived_guard on members;
create trigger lsc_members_archived_guard before insert or update on members
  for each row execute function _lsc_members_archived_guard();

-- Login picker: archived members disappear.
create or replace function lsc_members() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'role', role, 'active', active)
                  order by created_at nulls last, name), '[]')
  from members where archived_at is null
$$;

-- Login: archived members are refused (same error as a wrong PIN, so nothing leaks).
create or replace function lsc_login(p_member_id text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare m members; ok boolean := false; t uuid;
begin
  select * into m from members where id = p_member_id for update;
  if not found or m.archived_at is not null then return jsonb_build_object('error', 'invalid_login'); end if;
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

-- Team (admin): same as before plus 'archived'.
create or replace function lsc_team(p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  if m.role <> 'admin' then raise exception 'forbidden'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', x.id, 'name', x.name, 'role', x.role, 'active', x.active, 'camera_ok', x.camera_ok,
      'sundays', x.sundays, 'max_per_month', x.max_per_month, 'fixed_role', x.fixed_role,
      'must_change_pin', x.must_change_pin, 'locked', coalesce(x.locked_until > now(), false),
      'archived', x.archived_at is not null,
      'has_push', exists (select 1 from push_subscriptions p where p.member_id = x.id),
      'unavailable', (select coalesce(jsonb_agg(jsonb_build_object('day', u.day, 'note', u.note) order by u.day), '[]')
                      from lsc_unavailable u where u.member_id = x.id and u.day >= current_date)
    ) order by x.created_at nulls last, x.name), '[]') from members x);
end $$;

-- ── Attendance counts ──────────────────────────────────────────────────────
create table if not exists lsc_attendance (
  id           bigint generated always as identity primary key,
  service_date date not null,
  service      smallint not null check (service in (1, 2)),
  men          int not null default 0 check (men between 0 and 100000),
  women        int not null default 0 check (women between 0 and 100000),
  children     int not null default 0 check (children between 0 and 100000),
  total        int generated always as (men + women + children) stored,
  note         text check (length(note) <= 500),
  recorded_by  text not null,
  updated_by   text,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  unique (service_date, service)
);
alter table lsc_attendance enable row level security;
revoke all on lsc_attendance from anon, authenticated;

create or replace function lsc_attendance_list(p_token uuid, p_limit int default 60) returns jsonb
language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  return (select coalesce(jsonb_agg(to_jsonb(a) order by a.service_date desc, a.service), '[]')
          from (select * from lsc_attendance order by service_date desc, service
                limit least(greatest(coalesce(p_limit, 60), 1), 500)) a);
end $$;

-- ── Admin actions + attendance save ────────────────────────────────────────
create or replace function lsc_admin(p_token uuid, p_action text, p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  m members := _lsc_member(p_token);
  is_admin boolean := m.role = 'admin';
  today date := timezone('Africa/Lagos', now())::date;
  t members; r jsonb; n int;
begin
  case p_action
  when 'incident_delete' then
    if not is_admin then raise exception 'forbidden'; end if;
    delete from incidents where id = (p->>'id')::bigint;
    if not found then raise exception 'not_found'; end if;

  when 'clock_delete' then
    if not is_admin then raise exception 'forbidden'; end if;
    delete from clock_events where id = (p->>'id')::bigint;
    if not found then raise exception 'not_found'; end if;

  when 'member_archive' then
    if not is_admin then raise exception 'forbidden'; end if;
    select * into t from members where id = p->>'id' for update;
    if not found then raise exception 'not_found'; end if;
    if t.id = m.id then raise exception 'cannot_archive_self'; end if;
    if t.archived_at is not null then raise exception 'already_archived'; end if;
    if t.role = 'admin' and not exists (select 1 from members where role = 'admin' and archived_at is null and id <> t.id) then
      raise exception 'need_an_admin';
    end if;
    update members set archived_at = now(), active = false where id = t.id;
    delete from lsc_sessions where member_id = t.id;
    delete from push_subscriptions where member_id = t.id;
    -- Their future seats become empty so an admin can refill them; past duty history is kept.
    update lsc_roster set member_id = null where member_id = t.id and service_date >= today;
    get diagnostics n = row_count;
    r := jsonb_build_object('cleared_seats', n);

  when 'member_restore' then
    if not is_admin then raise exception 'forbidden'; end if;
    -- Comes back inactive (off the roster) until an admin turns them back on in Team.
    update members set archived_at = null where id = p->>'id' and archived_at is not null;
    if not found then raise exception 'not_found'; end if;

  when 'attendance_save' then
    -- Any member on duty can record or correct a count; the latest editor is kept.
    if (p->>'service_date') is null or (p->>'service_date')::date > today
       or (p->>'service_date')::date < today - 366
       or coalesce((p->>'service')::int, 0) not in (1, 2) then
      raise exception 'bad_request';
    end if;
    if exists (select 1 from jsonb_each_text(p) e where e.key in ('men', 'women', 'children')
               and coalesce(e.value, '') !~ '^[0-9]{1,6}$') then
      raise exception 'bad_request';
    end if;
    insert into lsc_attendance(service_date, service, men, women, children, note, recorded_by)
      values ((p->>'service_date')::date, (p->>'service')::smallint,
              coalesce((p->>'men')::int, 0), coalesce((p->>'women')::int, 0), coalesce((p->>'children')::int, 0),
              nullif(left(trim(coalesce(p->>'note', '')), 500), ''), m.name)
    on conflict (service_date, service) do update set
      men = excluded.men, women = excluded.women, children = excluded.children,
      note = excluded.note, updated_by = m.name, updated_at = now()
    returning to_jsonb(lsc_attendance.*) into r;

  when 'attendance_delete' then
    if not is_admin then raise exception 'forbidden'; end if;
    delete from lsc_attendance where id = (p->>'id')::bigint;
    if not found then raise exception 'not_found'; end if;

  else raise exception 'unknown_action';
  end case;
  return coalesce(r, '{}'::jsonb);
end $$;

revoke all on function lsc_admin(uuid, text, jsonb), lsc_attendance_list(uuid, int) from public;
grant execute on function lsc_admin(uuid, text, jsonb), lsc_attendance_list(uuid, int) to anon, authenticated;
revoke all on function _lsc_members_archived_guard() from public, anon, authenticated;
