-- يفك دوران سياسة conversation_members. شغّله مرة في محرر SQL.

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
