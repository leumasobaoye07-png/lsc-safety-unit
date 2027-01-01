-- 010: make every member choose a new private PIN (January 2027).
--
-- Why: on 7 Dec 2026 all PINs were reset to random values and shared with Samuel as a list,
-- but must_change_pin was left false, so the list still signs anyone in as any member.
-- The app already enforces the flag: on open, a member with must_change_pin = true gets the
-- "Security update" screen and can only choose a new PIN or sign out (index.html, enterApp).
-- Once everyone has changed, the 7 Dec list opens nothing.
--
-- Also: lsc_change_pin now refuses the member's current PIN ('same_pin'), so the forced
-- change can't be satisfied by re-entering the PIN from the list.
--
-- Safe to re-run. Only step 2 affects members; it takes effect the next time each one opens
-- the app. Admins can track who is still pending by the 🔑 on the Team screen.

-- 1) refuse re-using the current PIN (replaces 001's definition; grants are kept)
create or replace function public.lsc_change_pin(p_token uuid, p_new_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare m members := _lsc_member(p_token);
begin
  if _lsc_weak_pin(p_new_pin) then raise exception 'weak_pin'; end if;
  if m.pin_bcrypt is not null and m.pin_bcrypt = crypt(p_new_pin, m.pin_bcrypt) then raise exception 'same_pin'; end if;
  update members set pin_bcrypt = crypt(p_new_pin, gen_salt('bf', 10)), pin_hash = null, must_change_pin = false
   where id = m.id returning * into m;
  delete from lsc_sessions where member_id = m.id and token <> p_token;
  return _lsc_public_member(m);
end $$;

-- 2) flag every current member (archived members can't sign in, so they're left alone)
update public.members set must_change_pin = true where archived_at is null;
