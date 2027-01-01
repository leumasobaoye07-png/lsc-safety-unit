-- Living Shield: remove Face ID / passkey login (004).
-- Dropped: on iPhone a website can only reach Face ID through Apple's "Save a passkey" sheet,
-- which Samuel doesn't want members to see. No client ever shipped to production with it.
-- Restores lsc_reset_pin (001) and lsc_team (003) exactly as they were before 004.

drop function if exists public.lsc_pk_begin(text,text,text,uuid);
drop function if exists public.lsc_pk_take(text,uuid,text,uuid);
drop function if exists public.lsc_pk_get(text,text);
drop function if exists public.lsc_pk_add(text,text,text,text,bigint,text[],text);
drop function if exists public.lsc_pk_login(text,text,bigint);
drop function if exists public.lsc_passkeys_mine(uuid);
drop function if exists public.lsc_passkey_remove(uuid,text);
drop function if exists public._lsc_pk_check(text);

-- Restore before dropping the table they reference.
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

drop table if exists public.lsc_passkey_challenges;
drop table if exists public.lsc_passkeys;
delete from public.lsc_config where key = 'passkey_secret';
