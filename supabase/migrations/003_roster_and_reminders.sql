-- Living Shield: stored rosters, availability, generator, duty reminders.

-- ───────────── duty roles (from the Safety Team Grid) ─────────────
create table if not exists public.lsc_duty_roles (
  id text primary key,
  label text not null,
  start_time time not null,
  end_time time,
  seats int not null check (seats between 1 and 6),
  needs_camera boolean not null default false,
  sort int not null
);
insert into public.lsc_duty_roles values
  ('gate-early',   'At the Gate',       '07:30', '09:00', 2, false, 1),
  ('camera-early', 'Camera Watch',      '08:30', '10:00', 1, true,  2),
  ('gate-late',    'At the Gate',       '09:00', '10:30', 2, false, 3),
  ('camera-late',  'Camera Watch',      '10:00', null,    1, true,  4),
  ('patrol',       'Patrol / Car Park', '07:30', null,    2, false, 5)
on conflict (id) do update set label = excluded.label, start_time = excluded.start_time, end_time = excluded.end_time,
  seats = excluded.seats, needs_camera = excluded.needs_camera, sort = excluded.sort;

-- ───────────── availability (admin-managed) ─────────────
alter table public.members
  add column if not exists active boolean not null default true,
  add column if not exists camera_ok boolean not null default false,
  add column if not exists sundays int[] not null default '{1,2,3,4,5}',
  add column if not exists max_per_month int not null default 2,
  add column if not exists fixed_role text references public.lsc_duty_roles(id);

create table if not exists public.lsc_unavailable (
  member_id text not null references public.members(id) on delete cascade,
  day date not null,
  note text,
  primary key (member_id, day)
);

-- ───────────── rosters ─────────────
create table if not exists public.lsc_roster_months (
  month date primary key check (extract(day from month) = 1),
  status text not null default 'draft' check (status in ('draft', 'published')),
  generated_at timestamptz,
  published_at timestamptz,
  published_by text
);

create table if not exists public.lsc_roster (
  id bigserial primary key,
  service_date date not null,
  role_id text not null references public.lsc_duty_roles(id),
  seat int not null,
  member_id text references public.members(id) on delete set null,
  unique (service_date, role_id, seat)
);
create index if not exists lsc_roster_member_idx on public.lsc_roster(member_id, service_date);

create table if not exists public.lsc_reminder_log (
  member_id text not null references public.members(id) on delete cascade,
  kind text not null,
  ref text not null,
  sent_at timestamptz not null default now(),
  primary key (member_id, kind, ref)
);

create table if not exists public.lsc_config (key text primary key, value text not null);
insert into public.lsc_config values ('cron_secret', encode(extensions.gen_random_bytes(24), 'hex')) on conflict do nothing;

do $$ declare t text; begin
  foreach t in array array['lsc_duty_roles','lsc_unavailable','lsc_roster_months','lsc_roster','lsc_reminder_log','lsc_config'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- ───────────── generator ─────────────
-- Fills every seat of every remaining Sunday in the month.
-- Hard rules: active, available that Sunday-of-month, not away that date, one duty per day,
-- camera roles need camera_ok, fixed-role members only take their role, monthly cap.
-- Preference: fewest duties this month → keep camera people for camera → fewest in last 3 months
-- → least time in this role lately → stable tie-break. Unfillable seats stay empty for the admin.
create or replace function public._lsc_generate(p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  m0 date := date_trunc('month', p_month)::date;
  m1 date := (date_trunc('month', p_month)::date + interval '1 month')::date;
  today date := timezone('Africa/Lagos', now())::date;
  d date; wk int; ro record; s int; pick text; unfilled int := 0; filled int := 0;
begin
  if exists (select 1 from lsc_roster_months where month = m0 and status = 'published') then
    raise exception 'already_published';
  end if;
  delete from lsc_roster where service_date >= greatest(m0, today) and service_date < m1;
  insert into lsc_roster_months(month, status, generated_at) values (m0, 'draft', now())
    on conflict (month) do update set generated_at = now();

  d := m0 + ((7 - extract(dow from m0)::int) % 7);
  while d < m1 loop
    if d >= today then
      wk := (extract(day from d)::int - 1) / 7 + 1;
      -- scarce roles first: fixed-role regulars, camera, then the rest
      for ro in select * from lsc_duty_roles order by needs_camera desc, (id = 'patrol') desc, sort loop
        for s in 1..ro.seats loop
          select m.id into pick
          from members m
          where m.active
            and wk = any(m.sundays)
            and (not ro.needs_camera or m.camera_ok)
            and (m.fixed_role is null or m.fixed_role = ro.id)
            and not exists (select 1 from lsc_unavailable u where u.member_id = m.id and u.day = d)
            and not exists (select 1 from lsc_roster x where x.service_date = d and x.member_id = m.id)
            and (select count(*) from lsc_roster x where x.member_id = m.id and x.service_date >= m0 and x.service_date < m1) < m.max_per_month
          order by
            (m.fixed_role = ro.id) desc nulls last,
            (select count(*) from lsc_roster x where x.member_id = m.id and x.service_date >= m0 and x.service_date < m1),
            (not ro.needs_camera and m.camera_ok),
            (select count(*) from lsc_roster x where x.member_id = m.id and x.service_date >= m0 - interval '3 months' and x.service_date < m0),
            (select count(*) from lsc_roster x where x.member_id = m.id and x.role_id = ro.id and x.service_date >= m0 - interval '3 months' and x.service_date < m0),
            md5(m.id || d::text || ro.id)
          limit 1;
          insert into lsc_roster(service_date, role_id, seat, member_id) values (d, ro.id, s, pick);
          if pick is null then unfilled := unfilled + 1; else filled := filled + 1; end if;
          pick := null;
        end loop;
      end loop;
    end if;
    d := d + 7;
  end loop;
  return jsonb_build_object('month', m0, 'filled', filled, 'unfilled', unfilled);
end $$;

create or replace function public._lsc_generate_next()
returns void language plpgsql security definer set search_path = public as $$
declare nm date := (date_trunc('month', timezone('Africa/Lagos', now())) + interval '1 month')::date;
begin
  if not exists (select 1 from lsc_roster_months where month = nm) then perform _lsc_generate(nm); end if;
end $$;

-- ───────────── roster RPCs ─────────────
create or replace function public.lsc_roster_get(p_token uuid, p_from date, p_to date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token); adm boolean := m.role = 'admin';
begin
  return jsonb_build_object(
    'roles', (select jsonb_agg(to_jsonb(r) order by r.sort) from lsc_duty_roles r),
    'months', (select coalesce(jsonb_agg(to_jsonb(rm) order by rm.month), '[]') from lsc_roster_months rm
               where rm.month between date_trunc('month', p_from)::date and p_to and (adm or rm.status = 'published')),
    'assignments', (select coalesce(jsonb_agg(jsonb_build_object('service_date', a.service_date, 'role_id', a.role_id, 'seat', a.seat, 'member_id', a.member_id)
                                              order by a.service_date, a.role_id, a.seat), '[]')
                    from lsc_roster a join lsc_roster_months rm on rm.month = date_trunc('month', a.service_date)::date
                    where a.service_date between date_trunc('month', p_from)::date and (p_to + interval '1 month')
                      and (adm or rm.status = 'published'))
  );
end $$;

create or replace function public.lsc_roster_generate(p_token uuid, p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  if m.role <> 'admin' then raise exception 'forbidden'; end if;
  return _lsc_generate(p_month);
end $$;

create or replace function public.lsc_roster_assign(p_token uuid, p_date date, p_role text, p_seat int, p_member text)
returns void language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  if m.role <> 'admin' then raise exception 'forbidden'; end if;
  if not exists (select 1 from lsc_roster_months where month = date_trunc('month', p_date)::date) then raise exception 'no_roster_month'; end if;
  insert into lsc_roster(service_date, role_id, seat, member_id) values (p_date, p_role, p_seat, nullif(p_member, ''))
    on conflict (service_date, role_id, seat) do update set member_id = excluded.member_id;
end $$;

create or replace function public.lsc_roster_publish(p_token uuid, p_month date, p_publish boolean default true)
returns void language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  if m.role <> 'admin' then raise exception 'forbidden'; end if;
  update lsc_roster_months set status = case when p_publish then 'published' else 'draft' end,
    published_at = case when p_publish then now() end, published_by = case when p_publish then m.name end
  where month = date_trunc('month', p_month)::date;
end $$;

-- ───────────── team admin RPCs ─────────────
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
      'unavailable', (select coalesce(jsonb_agg(jsonb_build_object('day', u.day, 'note', u.note) order by u.day), '[]')
                      from lsc_unavailable u where u.member_id = x.id and u.day >= current_date)
    ) order by x.created_at nulls last, x.name), '[]') from members x);
end $$;

create or replace function public.lsc_member_save(p_token uuid, p jsonb)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare m members := _lsc_member(p_token); sid text := p->>'id';
begin
  if m.role <> 'admin' then raise exception 'forbidden'; end if;
  if p ? 'sundays' and exists (select 1 from jsonb_array_elements_text(p->'sundays') v where v::int not between 1 and 5) then
    raise exception 'bad_request';
  end if;
  if not exists (select 1 from members where id = sid) then
    if sid !~ '^[A-Za-z]{1,4}$' or coalesce(trim(p->>'name'), '') = '' or coalesce(p->>'temp_pin', '') !~ '^[0-9]{4}$' then
      raise exception 'bad_request';
    end if;
    insert into members(id, name, role, pin_bcrypt, must_change_pin) values
      (sid, trim(p->>'name'), coalesce(p->>'role', 'member'), crypt(p->>'temp_pin', gen_salt('bf', 10)), true);
  end if;
  update members set
    name = coalesce(nullif(trim(p->>'name'), ''), name),
    role = coalesce(p->>'role', role),
    active = coalesce((p->>'active')::boolean, active),
    camera_ok = coalesce((p->>'camera_ok')::boolean, camera_ok),
    sundays = coalesce((select array_agg(v::int order by v::int) from jsonb_array_elements_text(p->'sundays') v), case when p ? 'sundays' then '{}'::int[] else sundays end),
    max_per_month = coalesce((p->>'max_per_month')::int, max_per_month),
    fixed_role = case when p ? 'fixed_role' then nullif(p->>'fixed_role', '') else fixed_role end
  where id = sid;
  if not exists (select 1 from members where role = 'admin') then raise exception 'need_an_admin'; end if;
end $$;

create or replace function public.lsc_unavailable_set(p_token uuid, p_member text, p_day date, p_away boolean, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  if m.role <> 'admin' then raise exception 'forbidden'; end if;
  if p_away then
    insert into lsc_unavailable values (p_member, p_day, p_note) on conflict (member_id, day) do update set note = excluded.note;
  else
    delete from lsc_unavailable where member_id = p_member and day = p_day;
  end if;
end $$;

-- ───────────── reminders ─────────────
-- Called every 5 min by pg_cron → /api/reminders. Returns each due notification once
-- (logged on return), only for members with a push subscription, so someone who
-- enables notifications late still gets reminders still inside their window.
create or replace function public._lsc_reminders_compute(now_l timestamp)
returns table (member_id text, kind text, ref text, title text, body text)
language sql stable security definer set search_path = public as $$
  with duty as (
    select a.service_date, a.role_id, a.member_id, ro.label, ro.start_time, ro.end_time, ro.sort,
      (a.service_date + ro.start_time) as starts_at,
      to_char(ro.start_time, 'FMHH12:MI') || coalesce('–' || to_char(ro.end_time, 'FMHH12:MI AM'), ' AM till end') as times,
      (select string_agg(mm.name, ' & ') from lsc_roster b join members mm on mm.id = b.member_id
        where b.service_date = a.service_date and b.role_id = a.role_id and b.member_id <> a.member_id) as partners
    from lsc_roster a
    join lsc_duty_roles ro on ro.id = a.role_id
    join lsc_roster_months rm on rm.month = date_trunc('month', a.service_date)::date and rm.status = 'published'
    where a.member_id is not null and a.service_date between now_l::date - 1 and now_l::date + 40
  ), due as (
    -- 1) month summary: from the 1st at 08:00 (or as soon as it's published after that)
    select d.member_id, 'month' as kind, to_char(date_trunc('month', d.service_date)::date, 'YYYY-MM') as ref,
      '📅 Your ' || to_char(date_trunc('month', d.service_date)::date, 'FMMonth') || ' duties' as title,
      string_agg('Sun ' || to_char(d.service_date, 'FMDDth') || ': ' || d.label || ' ' || d.times, E'\n' order by d.service_date, d.sort) as body
    from duty d
    where now_l >= date_trunc('month', d.service_date)::date + time '08:00'
      and date_trunc('month', d.service_date)::date = date_trunc('month', now_l)::date
      and d.service_date >= now_l::date
    group by d.member_id, date_trunc('month', d.service_date)::date
    union all
    -- 2) Saturday 19:00 for tomorrow's duty
    select d.member_id, 'eve', d.service_date || ':' || d.role_id,
      '🛡️ Duty tomorrow — ' || d.label,
      d.times || coalesce(' with ' || d.partners, '') || '.'
        || case when d.role_id = 'gate-early' then ' Collect the scanner from security before 7:30am.' else '' end
        || ' Can''t make it? Request cover in the app today.'
    from duty d
    where now_l >= (d.service_date - 1) + time '19:00' and now_l < d.starts_at - interval '60 minutes'
    union all
    -- 3) one hour before
    select d.member_id, 'hour', d.service_date || ':' || d.role_id,
      '⏰ ' || d.label || ' in 1 hour',
      'Starts ' || to_char(d.start_time, 'FMHH12:MI AM') || coalesce(' with ' || d.partners, '') || '. Clock in when you arrive.'
    from duty d
    where now_l >= d.starts_at - interval '60 minutes' and now_l < d.starts_at
    union all
    -- 4) admins: next month's draft is ready
    select a.id, 'draft', to_char(rm.month, 'YYYY-MM'),
      '📝 ' || to_char(rm.month, 'FMMonth') || ' roster draft ready',
      'Review, adjust and publish it in the Roster tab. '
        || (select count(*) from lsc_roster x where date_trunc('month', x.service_date)::date = rm.month and x.member_id is null) || ' seat(s) unfilled.'
    from lsc_roster_months rm cross join members a
    where rm.status = 'draft' and rm.month > now_l and a.role = 'admin' and a.active
  )
  select member_id, kind, ref, title, body from due
$$;

drop function if exists public.lsc_reminders_due(text);
create or replace function public.lsc_reminders_due(p_secret text, p_now timestamp default null, p_dry boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare now_l timestamp := coalesce(p_now, timezone('Africa/Lagos', now())); r jsonb;
begin
  if p_secret is distinct from (select value from lsc_config where key = 'cron_secret') then raise exception 'forbidden'; end if;

  if p_dry then  -- preview only: nothing logged, nothing filtered by subscription
    return (select coalesce(jsonb_agg(to_jsonb(c) order by c.kind, c.member_id), '[]') from _lsc_reminders_compute(now_l) c);
  end if;

  with ready as (
    select c.* from _lsc_reminders_compute(now_l) c
    where exists (select 1 from push_subscriptions p where p.member_id = c.member_id)
      and not exists (select 1 from lsc_reminder_log l where l.member_id = c.member_id and l.kind = c.kind and l.ref = c.ref)
  ), logged as (
    insert into lsc_reminder_log(member_id, kind, ref) select member_id, kind, ref from ready
    on conflict do nothing returning member_id, kind, ref
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'title', rd.title, 'body', rd.body, 'kind', rd.kind,
      'subscriptions', (select jsonb_agg(jsonb_build_object('endpoint', p.endpoint, 'p256dh', p.p256dh, 'auth', p.auth))
                        from push_subscriptions p where p.member_id = rd.member_id))), '[]')
  into r
  from ready rd join logged l using (member_id, kind, ref);
  return r;
end $$;

create or replace function public.lsc_reminders_cleanup(p_secret text, p_endpoints text[])
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_secret is distinct from (select value from lsc_config where key = 'cron_secret') then raise exception 'forbidden'; end if;
  delete from push_subscriptions where endpoint = any(p_endpoints);
end $$;

-- ───────────── grants ─────────────
revoke all on function public._lsc_generate(date), public._lsc_generate_next(), public._lsc_reminders_compute(timestamp) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array[
    'lsc_roster_get(uuid,date,date)', 'lsc_roster_generate(uuid,date)', 'lsc_roster_assign(uuid,date,text,int,text)',
    'lsc_roster_publish(uuid,date,boolean)', 'lsc_team(uuid)', 'lsc_member_save(uuid,jsonb)',
    'lsc_unavailable_set(uuid,text,date,boolean,text)', 'lsc_reminders_due(text,timestamp,boolean)', 'lsc_reminders_cleanup(text,text[])']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
end $$;
