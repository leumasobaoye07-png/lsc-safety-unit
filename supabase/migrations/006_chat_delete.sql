-- 006: chat moderation.
-- Members delete their own messages; admins can delete any message or clear the whole chat.
-- Additive: new functions only. lsc_write / lsc_sync / lsc_load are unchanged.
-- Deletions reach other phones on their next full lsc_load (every 30s), which replaces the
-- message list; the deleting phone removes the message immediately.

create or replace function public.lsc_chat_delete(p_token uuid, p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token); n int;
begin
  delete from messages
   where id = p_id
     and (sender_id = m.id or m.role = 'admin');
  get diagnostics n = row_count;
  if n = 0 then
    -- Distinguish "not yours" from "already gone" without leaking anything sensitive.
    if exists (select 1 from messages where id = p_id) then raise exception 'forbidden'; end if;
    raise exception 'not_found';
  end if;
  return jsonb_build_object('deleted', p_id);
end $$;

create or replace function public.lsc_chat_clear(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token); n int;
begin
  if m.role is distinct from 'admin' then raise exception 'forbidden'; end if;
  delete from messages where true;
  get diagnostics n = row_count;
  return jsonb_build_object('cleared', n, 'by', m.name);
end $$;

revoke all on function public.lsc_chat_delete(uuid, bigint), public.lsc_chat_clear(uuid) from public;
grant execute on function public.lsc_chat_delete(uuid, bigint), public.lsc_chat_clear(uuid) to anon, authenticated;
