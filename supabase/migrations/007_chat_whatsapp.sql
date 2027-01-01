-- 007: WhatsApp-style chat — replies, reactions, edit, @mentions, read receipts, photos, voice notes.
-- Additive. Old clients keep using lsc_write('message') / lsc_sync / lsc_load unchanged.
--
-- Change feed: lsc_sync only returns NEW message ids, so edits/reactions/deletes need a signal.
-- Every such mutation bumps lsc_chat_state.version; the new client polls lsc_sync2, and when the
-- version moves it reloads the chat with lsc_chat_state. Read receipts are tiny (one row per member)
-- and returned on every lsc_sync2 instead of bumping the version on each read.

-- ───────── schema ─────────
alter table public.messages add column if not exists reply_to  bigint references public.messages(id) on delete set null;
alter table public.messages add column if not exists edited_at timestamptz;
alter table public.messages add column if not exists mentions  text[] not null default '{}';
-- Photos / voice notes: file lives in the private bucket lsc-chat-media; the row keeps its path.
alter table public.messages add column if not exists media_path text;
alter table public.messages add column if not exists media_type text check (media_type in ('image', 'audio'));
alter table public.messages add column if not exists media_meta jsonb;

-- Private bucket. Phones get short-lived signed URLs from the lsc-media edge function.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('lsc-chat-media', 'lsc-chat-media', false, 6291456,
        array['image/jpeg', 'audio/mp4', 'audio/aac', 'audio/webm', 'audio/ogg'])
on conflict (id) do nothing;

create table if not exists public.lsc_message_reactions (
  message_id bigint not null references public.messages(id) on delete cascade,
  member_id  text   not null references public.members(id) on delete cascade,
  emoji      text   not null,
  created_at timestamptz not null default now(),
  primary key (message_id, member_id)           -- one reaction per member, like WhatsApp
);

create table if not exists public.lsc_chat_reads (
  member_id    text primary key references public.members(id) on delete cascade,
  last_read_id bigint not null default 0,
  read_at      timestamptz not null default now()
);

create table if not exists public.lsc_chat_state (
  id      int primary key default 1 check (id = 1),
  version bigint not null default 0
);
insert into public.lsc_chat_state(id, version) values (1, 0) on conflict do nothing;

-- Same lock-down as every Living Shield table: RLS on, no policies, no grants.
do $$ declare t text; begin
  foreach t in array array['lsc_message_reactions','lsc_chat_reads','lsc_chat_state'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

create or replace function public._lsc_chat_bump()
returns void language sql security definer set search_path = public as $$
  update lsc_chat_state set version = version + 1 where id = 1
$$;

-- Keep only ids of real members whose "@Name" is in the text.
create or replace function public._lsc_clean_mentions(p_text text, p_ids text[])
returns text[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(distinct m.id), '{}')
    from members m
   where m.id = any(coalesce(p_ids, '{}'))
     and position(lower('@' || m.name) in lower(p_text)) > 0
$$;

-- Session check for the lsc-media edge function (returns only the caller's own public profile).
create or replace function public.lsc_whoami(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  return _lsc_public_member(m);
end $$;

-- ───────── reads ─────────
create or replace function public.lsc_chat_state(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  return jsonb_build_object(
    'version',   (select version from lsc_chat_state where id = 1),
    'messages',  (select coalesce(jsonb_agg(x order by x.id), '[]') from (select * from messages order by id desc limit 200) x),
    'reactions', (select coalesce(jsonb_agg(jsonb_build_object('message_id', r.message_id, 'member_id', r.member_id, 'emoji', r.emoji)), '[]')
                    from lsc_message_reactions r
                   where r.message_id >= coalesce((select min(id) from (select id from messages order by id desc limit 200) y), 0)),
    'reads',     (select coalesce(jsonb_agg(jsonb_build_object('member_id', member_id, 'last_read_id', last_read_id)), '[]') from lsc_chat_reads)
  );
end $$;

create or replace function public.lsc_sync2(p_token uuid, p_msg_after bigint, p_clock_after bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  return jsonb_build_object(
    'messages',     (select coalesce(jsonb_agg(x order by x.id), '[]') from messages x where x.id > coalesce(p_msg_after, 0)),
    'clock_events', (select coalesce(jsonb_agg(c order by c.id), '[]') from clock_events c where c.id > coalesce(p_clock_after, 0)),
    'emergency',    (select to_jsonb(e) from emergency_alerts e where active order by timestamp desc limit 1),
    'chat_version', (select version from lsc_chat_state where id = 1),
    'reads',        (select coalesce(jsonb_agg(jsonb_build_object('member_id', member_id, 'last_read_id', last_read_id)), '[]') from lsc_chat_reads)
  );
end $$;

-- ───────── writes ─────────
create or replace function public.lsc_chat_send(p_token uuid, p_text text, p_reply_to bigint default null, p_mentions text[] default '{}',
                                                 p_media_path text default null, p_media_type text default null, p_media_meta jsonb default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token); r jsonb; t text := trim(coalesce(p_text, ''));
begin
  if p_media_path is not null then
    if p_media_path !~ '^chat/[0-9a-f-]{36}\.(jpg|m4a|webm|ogg)$' or p_media_type not in ('image', 'audio')
       or (p_media_type = 'image') <> (p_media_path like '%.jpg') then raise exception 'bad_request'; end if;
    if not exists (select 1 from storage.objects where bucket_id = 'lsc-chat-media' and name = p_media_path) then raise exception 'media_missing'; end if;
  else
    p_media_type := null; p_media_meta := null;
  end if;
  if (length(t) = 0 and p_media_path is null) or length(t) > 2000 then raise exception 'bad_request'; end if;
  if p_reply_to is not null and not exists (select 1 from messages where id = p_reply_to) then p_reply_to := null; end if;
  insert into messages(sender_id, sender_name, text, reply_to, mentions, media_path, media_type, media_meta)
       values (m.id, m.name, t, p_reply_to, _lsc_clean_mentions(t, p_mentions), p_media_path, p_media_type, p_media_meta)
    returning to_jsonb(messages.*) into r;
  return r;
end $$;

create or replace function public.lsc_chat_edit(p_token uuid, p_id bigint, p_text text, p_mentions text[] default '{}')
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token); r jsonb; t text := trim(coalesce(p_text, '')); msg messages;
begin
  select * into msg from messages where id = p_id;
  if not found then raise exception 'not_found'; end if;
  if (length(t) = 0 and msg.media_path is null) or length(t) > 2000 then raise exception 'bad_request'; end if;
  if msg.sender_id <> m.id then raise exception 'forbidden'; end if;
  if msg.timestamp < now() - interval '15 minutes' then raise exception 'too_late'; end if;
  update messages set text = t, edited_at = now(), mentions = _lsc_clean_mentions(t, p_mentions)
   where id = p_id returning to_jsonb(messages.*) into r;
  perform _lsc_chat_bump();
  return r;
end $$;

-- Same emoji again (or null) removes the reaction; a different one replaces it.
create or replace function public.lsc_chat_react(p_token uuid, p_id bigint, p_emoji text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token); cur text;
begin
  if p_emoji is not null and p_emoji not in ('👍','❤️','😂','🙏','😮','😢') then raise exception 'bad_request'; end if;
  if not exists (select 1 from messages where id = p_id) then raise exception 'not_found'; end if;
  select emoji into cur from lsc_message_reactions where message_id = p_id and member_id = m.id;
  if p_emoji is null or cur = p_emoji then
    delete from lsc_message_reactions where message_id = p_id and member_id = m.id;
    p_emoji := null;
  else
    insert into lsc_message_reactions(message_id, member_id, emoji) values (p_id, m.id, p_emoji)
      on conflict (message_id, member_id) do update set emoji = excluded.emoji, created_at = now();
  end if;
  perform _lsc_chat_bump();
  return jsonb_build_object('message_id', p_id, 'member_id', m.id, 'emoji', p_emoji);
end $$;

create or replace function public.lsc_chat_read(p_token uuid, p_last_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token);
begin
  insert into lsc_chat_reads(member_id, last_read_id, read_at)
       values (m.id, least(coalesce(p_last_id, 0), coalesce((select max(id) from messages), 0)), now())
  on conflict (member_id) do update
     set last_read_id = greatest(lsc_chat_reads.last_read_id, excluded.last_read_id), read_at = now();
end $$;

-- Deletes from 006 now also bump the version so other phones update within ~2s.
create or replace function public.lsc_chat_delete(p_token uuid, p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token); n int; mp text;
begin
  delete from messages
   where id = p_id
     and (sender_id = m.id or m.role = 'admin')
  returning media_path into mp;
  get diagnostics n = row_count;
  if n = 0 then
    if exists (select 1 from messages where id = p_id) then raise exception 'forbidden'; end if;
    raise exception 'not_found';
  end if;
  perform _lsc_chat_bump();
  return jsonb_build_object('deleted', p_id, 'media_path', mp);
end $$;

create or replace function public.lsc_chat_clear(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token); n int; paths jsonb;
begin
  if m.role is distinct from 'admin' then raise exception 'forbidden'; end if;
  select coalesce(jsonb_agg(media_path), '[]') into paths from messages where media_path is not null;
  delete from messages where true;
  get diagnostics n = row_count;
  perform _lsc_chat_bump();
  return jsonb_build_object('cleared', n, 'by', m.name, 'media_paths', paths);
end $$;

-- ───────── push: per-recipient context for mentions and replies ─────────
-- Same signature; adds member_id to each subscription plus mentions / reply_to_member.
-- The old api/push.js ignores the extra fields.
create or replace function public.lsc_push_job(p_token uuid, p_kind text, p_ref_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m members := _lsc_member(p_token); title text; body text; excl text;
        ments text[] := '{}'; reply_member text; sender text;
begin
  if p_kind = 'emergency' then
    select '🚨 EMERGENCY — LSC Safety', message || ' — ' || raised_by into title, body
      from emergency_alerts where id = p_ref_id and active and timestamp > now() - interval '2 minutes';
  elsif p_kind = 'chat' then
    select '💬 ' || x.sender_name,
           coalesce(nullif(left(x.text, 140), ''), case x.media_type when 'image' then '📷 Photo' when 'audio' then '🎤 Voice note' end),
           x.sender_id, x.mentions, o.sender_id, x.sender_name
      into title, body, excl, ments, reply_member, sender
      from messages x left join messages o on o.id = x.reply_to
     where x.id = p_ref_id and x.sender_id = m.id and x.timestamp > now() - interval '2 minutes';
  else
    raise exception 'bad_request';
  end if;
  if title is null then raise exception 'not_found'; end if;
  return jsonb_build_object('title', title, 'body', body, 'type', p_kind, 'sender', sender,
    'mentions', to_jsonb(coalesce(ments, '{}')), 'reply_to_member', reply_member,
    'subscriptions', (select coalesce(jsonb_agg(jsonb_build_object('endpoint', endpoint, 'p256dh', p256dh, 'auth', auth, 'member_id', member_id)), '[]')
                        from push_subscriptions where excl is null or member_id <> excl));
end $$;

-- ───────── member list: expose `active` so "seen by everyone" ignores inactive members ─────────
-- Extra key only; existing callers ignore it.
create or replace function public.lsc_members()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'role', role, 'active', active) order by created_at nulls last, name), '[]')
  from members
$$;

-- ───────── grants ─────────
revoke all on function public._lsc_chat_bump(), public._lsc_clean_mentions(text, text[]) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array[
    'lsc_chat_state(uuid)', 'lsc_sync2(uuid, bigint, bigint)',
    'lsc_chat_send(uuid, text, bigint, text[], text, text, jsonb)', 'lsc_whoami(uuid)', 'lsc_chat_edit(uuid, bigint, text, text[])',
    'lsc_chat_react(uuid, bigint, text)', 'lsc_chat_read(uuid, bigint)',
    'lsc_chat_delete(uuid, bigint)', 'lsc_chat_clear(uuid)', 'lsc_push_job(uuid, text, bigint)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
end $$;
