-- محادثات بحساب المستخدم. آمن على قاعدة فيها الجداول. لا تشغّل SUPABASE_REBUILD_DRAFT.sql.

create table if not exists public.conversations (
  id uuid primary key default gen_random_uuid(),
  type text not null check (type in ('direct', 'group')),
  title text,
  created_at timestamptz not null default now()
);

create table if not exists public.conversation_members (
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (conversation_id, user_id)
);

create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  sender_id uuid not null references auth.users(id) on delete cascade,
  body text not null,
  created_at timestamptz not null default now(),
  constraint messages_body_not_blank check (length(trim(body)) > 0),
  constraint messages_body_length check (char_length(body) <= 4000)
);

alter table public.conversations enable row level security;
alter table public.conversation_members enable row level security;
alter table public.messages enable row level security;

-- فحص العضوية يتجاوز سياسات الجدول حتى لا تسأل السياسة نفسها.
create or replace function public.is_conversation_member(p_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.conversation_members
    where conversation_id = p_conversation_id
      and user_id = auth.uid()
  );
$$;

revoke all on function public.is_conversation_member(uuid) from public;
grant execute on function public.is_conversation_member(uuid) to authenticated;

drop policy if exists "conversations_select_for_members" on public.conversations;
create policy "conversations_select_for_members"
on public.conversations
for select
to authenticated
using (public.is_conversation_member(id));

drop policy if exists "conversation_members_select_self" on public.conversation_members;
create policy "conversation_members_select_self"
on public.conversation_members
for select
to authenticated
using (user_id = auth.uid());

drop policy if exists "conversation_members_select_peers" on public.conversation_members;
create policy "conversation_members_select_peers"
on public.conversation_members
for select
to authenticated
using (public.is_conversation_member(conversation_id));

drop policy if exists "messages_select_for_members" on public.messages;
create policy "messages_select_for_members"
on public.messages
for select
to authenticated
using (public.is_conversation_member(conversation_id));

create or replace function public.chat_start_direct(p_user_id uuid default null, p_username text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  other uuid;
  other_username text := '';
  other_display text := '';
  cid uuid;
begin
  if me is null then
    raise exception 'يلزم تسجيل الدخول.';
  end if;

  if p_user_id is not null then
    select id, coalesce(username, ''), coalesce(display_name, '')
      into other, other_username, other_display
    from public.profiles
    where id = p_user_id;
  elsif p_username is not null and length(trim(p_username)) > 0 then
    select id, coalesce(username, ''), coalesce(display_name, '')
      into other, other_username, other_display
    from public.profiles
    where lower(username) = lower(trim(p_username))
    limit 1;
  else
    raise exception 'أدخل المعرّف المسجّل.';
  end if;

  if other is null then
    raise exception 'المعرّف غير مسجّل.';
  end if;
  if other = me then
    raise exception 'لا يمكنك بدء محادثة مع نفسك.';
  end if;

  select c.id into cid
  from public.conversations c
  join public.conversation_members a on a.conversation_id = c.id and a.user_id = me
  join public.conversation_members b on b.conversation_id = c.id and b.user_id = other
  where c.type = 'direct'
  limit 1;

  if cid is null then
    insert into public.conversations (type, title)
    values ('direct', other_username)
    returning id into cid;
    insert into public.conversation_members (conversation_id, user_id)
    values (cid, me), (cid, other);
  end if;

  return jsonb_build_object(
    'conversation_id', cid,
    'peer_user_id', other,
    'peer_username', other_username,
    'peer_display_name', other_display
  );
end;
$$;

create or replace function public.chat_thread(p_conversation_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  convo_type text;
  peer uuid;
  peer_username text := '';
  peer_display text := '';
  following boolean := false;
  followed_by boolean := false;
  mutual boolean := false;
  sent integer := 0;
  remaining integer := 3;
  can_send boolean := true;
begin
  if me is null then
    raise exception 'يلزم تسجيل الدخول.';
  end if;
  if not exists (
    select 1 from public.conversation_members
    where conversation_id = p_conversation_id and user_id = me
  ) then
    raise exception 'غير مسموح.';
  end if;

  select type into convo_type from public.conversations where id = p_conversation_id;
  if convo_type = 'direct' then
    select user_id into peer
    from public.conversation_members
    where conversation_id = p_conversation_id and user_id <> me
    limit 1;
    if peer is not null then
      select coalesce(username, ''), coalesce(display_name, '')
        into peer_username, peer_display
      from public.profiles where id = peer;
      following := exists (
        select 1 from public.follows where follower_id = me and following_id = peer
      );
      followed_by := exists (
        select 1 from public.follows where follower_id = peer and following_id = me
      );
      mutual := following and followed_by;
      select count(*) into sent
      from public.messages
      where conversation_id = p_conversation_id and sender_id = me;
      remaining := case when mutual then 3 else greatest(0, 3 - sent) end;
      can_send := mutual or sent < 3;
    end if;
  end if;

  return jsonb_build_object(
    'messages', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', m.id,
        'conversation_id', m.conversation_id,
        'sender_id', m.sender_id,
        'body', m.body,
        'created_at', m.created_at
      ) order by m.created_at)
      from (
        select * from public.messages
        where conversation_id = p_conversation_id
        order by created_at desc
        limit 80
      ) m
    ), '[]'::jsonb),
    'peer_user_id', coalesce(peer::text, ''),
    'peer_username', peer_username,
    'peer_display_name', peer_display,
    'following', following,
    'mutual', mutual,
    'remaining', remaining,
    'can_send', can_send
  );
end;
$$;

create or replace function public.chat_send(p_conversation_id uuid, p_text text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  convo_type text;
  peer uuid;
  mutual boolean := false;
  sent integer := 0;
  clean text := trim(coalesce(p_text, ''));
  created public.messages%rowtype;
begin
  if me is null then
    raise exception 'يلزم تسجيل الدخول.';
  end if;
  if clean = '' then
    raise exception 'اكتب رسالة.';
  end if;
  if char_length(clean) > 4000 then
    raise exception 'الرسالة طويلة.';
  end if;
  if not exists (
    select 1 from public.conversation_members
    where conversation_id = p_conversation_id and user_id = me
  ) then
    raise exception 'غير مسموح.';
  end if;

  select type into convo_type from public.conversations where id = p_conversation_id;
  if convo_type = 'direct' then
    select user_id into peer
    from public.conversation_members
    where conversation_id = p_conversation_id and user_id <> me
    limit 1;
    if peer is not null then
      mutual := exists (select 1 from public.follows where follower_id = me and following_id = peer)
        and exists (select 1 from public.follows where follower_id = peer and following_id = me);
      select count(*) into sent
      from public.messages
      where conversation_id = p_conversation_id and sender_id = me;
      if not mutual and sent >= 3 then
        raise exception 'ثلاث رسائل فقط. المحادثة تُفتح إذا تابع كل منكما الآخر.';
      end if;
    end if;
  end if;

  insert into public.messages (conversation_id, sender_id, body)
  values (p_conversation_id, me, clean)
  returning * into created;

  return jsonb_build_object('id', created.id);
end;
$$;

revoke all on function public.chat_start_direct(uuid, text) from public;
revoke all on function public.chat_thread(uuid) from public;
revoke all on function public.chat_send(uuid, text) from public;
grant execute on function public.chat_start_direct(uuid, text) to authenticated;
grant execute on function public.chat_thread(uuid) to authenticated;
grant execute on function public.chat_send(uuid, text) to authenticated;
