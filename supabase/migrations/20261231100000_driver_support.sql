-- Driver support: one live chat per driver, plus numbered support tickets.
-- Drivers write from the app, admins answer from Opek CRM. Everything is
-- written through the functions below, so nobody can post as somebody else.

create sequence public.support_ticket_number_seq start 1001;

create table public.support_threads (
  id uuid primary key default gen_random_uuid(),
  driver_id uuid not null references public.drivers(id) on delete cascade,
  kind text not null check (kind in ('chat', 'ticket')),
  ticket_number bigint unique,
  category text check (category in ('job', 'payment', 'account', 'app', 'other')),
  subject text check (char_length(subject) between 1 and 200),
  status text not null default 'open' check (status in ('open', 'resolved')),
  last_message text not null default '',
  last_message_at timestamptz not null default now(),
  -- Unread means the other side's newest message is past what you have read.
  last_driver_message_id bigint not null default 0,
  last_staff_message_id bigint not null default 0,
  driver_read_id bigint not null default 0,
  staff_read_id bigint not null default 0,
  created_at timestamptz not null default now(),
  check ((kind = 'ticket') = (ticket_number is not null)),
  check ((kind = 'ticket') = (category is not null)),
  check ((kind = 'ticket') = (subject is not null))
);

create unique index support_threads_one_chat on public.support_threads (driver_id) where kind = 'chat';
create index support_threads_driver on public.support_threads (driver_id, last_message_at desc);
create index support_threads_recent on public.support_threads (status, last_message_at desc);

create table public.support_messages (
  id bigint generated always as identity primary key,
  thread_id uuid not null references public.support_threads(id) on delete cascade,
  driver_id uuid not null references public.drivers(id) on delete cascade,
  sender text not null check (sender in ('driver', 'staff')),
  sent_by uuid,
  body text not null check (char_length(body) between 1 and 4000),
  -- Chosen by the sender's device, so a retry never posts twice.
  client_id uuid not null,
  created_at timestamptz not null default now(),
  unique (driver_id, client_id)
);

create index support_messages_thread on public.support_messages (thread_id, id desc);

alter table public.support_threads enable row level security;
alter table public.support_messages enable row level security;

revoke all on public.support_threads, public.support_messages from public, anon, authenticated;
revoke all on sequence public.support_ticket_number_seq from public, anon, authenticated;
grant select on public.support_threads, public.support_messages to authenticated;
grant all on public.support_threads, public.support_messages to service_role;

create policy "Driver or admin reads support threads" on public.support_threads
  for select to authenticated
  using (driver_id = (select public.current_driver_id()) or (select public.is_crm_admin()));

create policy "Driver or admin reads support messages" on public.support_messages
  for select to authenticated
  using (driver_id = (select public.current_driver_id()) or (select public.is_crm_admin()));

-- Internal: adds a message and updates its thread. The caller has checked who is asking.
create function public.support_add_message(
  p_thread_id uuid, p_sender text, p_body text, p_client_id uuid
) returns public.support_messages
language plpgsql security definer set search_path = '' as $$
declare
  v_thread public.support_threads;
  v_message public.support_messages;
  v_body text := btrim(coalesce(p_body, ''), E' \t\r\n');
begin
  if v_body = '' then raise exception 'Write a message first.'; end if;
  if char_length(v_body) > 4000 then raise exception 'That message is too long.'; end if;
  if p_client_id is null then raise exception 'client_id is required'; end if;

  -- One message at a time per thread keeps message ids in the order they appear.
  select * into v_thread from public.support_threads where id = p_thread_id for update;
  if not found then raise exception 'Conversation not found'; end if;

  select * into v_message from public.support_messages
    where driver_id = v_thread.driver_id and client_id = p_client_id;
  if found then
    if v_message.thread_id <> p_thread_id or v_message.sender <> p_sender then
      raise exception 'client_id was already used';
    end if;
    return v_message;
  end if;

  insert into public.support_messages (thread_id, driver_id, sender, sent_by, body, client_id)
    values (p_thread_id, v_thread.driver_id, p_sender, auth.uid(), v_body, p_client_id)
    returning * into v_message;

  update public.support_threads set
    last_message = left(v_body, 160),
    last_message_at = v_message.created_at,
    last_driver_message_id = case when p_sender = 'driver' then v_message.id else last_driver_message_id end,
    last_staff_message_id = case when p_sender = 'staff' then v_message.id else last_staff_message_id end,
    -- A driver writing again needs an answer again.
    status = case when p_sender = 'driver' then 'open' else status end
  where id = p_thread_id;

  return v_message;
end $$;

-- Internal: the signed-in driver, locked so their requests run one at a time.
create function public.support_lock_driver() returns uuid
language plpgsql security definer set search_path = '' as $$
declare v_driver uuid := public.current_driver_id();
begin
  if v_driver is null then raise exception 'Not a registered driver' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('support:' || v_driver::text, 0));
  return v_driver;
end $$;

-- Without a thread this writes to the driver's live chat, starting it if needed.
create function public.driver_send_support_message(
  p_body text, p_client_id uuid, p_thread_id uuid default null
) returns public.support_messages
language plpgsql security definer set search_path = '' as $$
declare
  v_driver uuid := public.support_lock_driver();
  v_thread uuid;
begin
  if not exists (select 1 from public.support_messages where driver_id = v_driver and client_id = p_client_id)
     and (select count(*) from public.support_messages
          where driver_id = v_driver and sender = 'driver'
            and created_at > now() - interval '1 minute') >= 20 then
    raise exception 'You are sending messages too quickly. Please wait a minute.';
  end if;

  if p_thread_id is null then
    select id into v_thread from public.support_threads where driver_id = v_driver and kind = 'chat';
    if v_thread is null then
      insert into public.support_threads (driver_id, kind) values (v_driver, 'chat') returning id into v_thread;
    end if;
  else
    select id into v_thread from public.support_threads where id = p_thread_id and driver_id = v_driver;
    if v_thread is null then raise exception 'Conversation not found'; end if;
  end if;

  return public.support_add_message(v_thread, 'driver', p_body, p_client_id);
end $$;

create function public.driver_create_support_ticket(
  p_category text, p_subject text, p_body text, p_client_id uuid
) returns public.support_threads
language plpgsql security definer set search_path = '' as $$
declare
  v_driver uuid := public.support_lock_driver();
  v_subject text := btrim(coalesce(p_subject, ''), E' \t\r\n');
  v_thread public.support_threads;
begin
  -- A retry of a ticket that did arrive.
  select t.* into v_thread from public.support_threads t
    join public.support_messages m on m.thread_id = t.id
    where m.driver_id = v_driver and m.client_id = p_client_id and t.kind = 'ticket';
  if found then return v_thread; end if;

  if v_subject = '' then raise exception 'Add a short subject.'; end if;
  if char_length(v_subject) > 200 then raise exception 'That subject is too long.'; end if;
  if p_category is null or p_category not in ('job', 'payment', 'account', 'app', 'other') then
    raise exception 'Choose what this is about.';
  end if;
  if (select count(*) from public.support_threads
      where driver_id = v_driver and kind = 'ticket'
        and created_at > now() - interval '1 day') >= 10 then
    raise exception 'You have sent 10 tickets today. Please reply to one of them instead.';
  end if;

  insert into public.support_threads (driver_id, kind, ticket_number, category, subject)
    values (v_driver, 'ticket', nextval('public.support_ticket_number_seq'), p_category, v_subject)
    returning * into v_thread;
  perform public.support_add_message(v_thread.id, 'driver', p_body, p_client_id);
  select * into v_thread from public.support_threads where id = v_thread.id;
  return v_thread;
end $$;

create function public.driver_read_support(p_thread_id uuid, p_message_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.support_threads
    set driver_read_id = least(p_message_id, last_staff_message_id)
    where id = p_thread_id and driver_id = public.current_driver_id()
      and driver_read_id < least(p_message_id, last_staff_message_id);
end $$;

create function public.staff_send_support_message(
  p_thread_id uuid, p_body text, p_client_id uuid
) returns public.support_messages
language plpgsql security definer set search_path = '' as $$
begin
  if not coalesce(public.is_crm_admin(), false) then
    raise exception 'Only CRM admins can answer drivers' using errcode = '42501';
  end if;
  return public.support_add_message(p_thread_id, 'staff', p_body, p_client_id);
end $$;

create function public.staff_read_support(p_thread_id uuid, p_message_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not coalesce(public.is_crm_admin(), false) then
    raise exception 'Only CRM admins can answer drivers' using errcode = '42501';
  end if;
  update public.support_threads
    set staff_read_id = least(p_message_id, last_driver_message_id)
    where id = p_thread_id and staff_read_id < least(p_message_id, last_driver_message_id);
end $$;

create function public.staff_set_support_status(p_thread_id uuid, p_status text)
returns public.support_threads
language plpgsql security definer set search_path = '' as $$
declare v_thread public.support_threads;
begin
  if not coalesce(public.is_crm_admin(), false) then
    raise exception 'Only CRM admins can answer drivers' using errcode = '42501';
  end if;
  update public.support_threads set status = p_status where id = p_thread_id returning * into v_thread;
  if not found then raise exception 'Conversation not found'; end if;
  return v_thread;
end $$;

revoke all on function
  public.support_add_message(uuid, text, text, uuid),
  public.support_lock_driver(),
  public.driver_send_support_message(text, uuid, uuid),
  public.driver_create_support_ticket(text, text, text, uuid),
  public.driver_read_support(uuid, bigint),
  public.staff_send_support_message(uuid, text, uuid),
  public.staff_read_support(uuid, bigint),
  public.staff_set_support_status(uuid, text)
from public, anon, authenticated;

grant execute on function
  public.driver_send_support_message(text, uuid, uuid),
  public.driver_create_support_ticket(text, text, text, uuid),
  public.driver_read_support(uuid, bigint),
  public.staff_send_support_message(uuid, text, uuid),
  public.staff_read_support(uuid, bigint),
  public.staff_set_support_status(uuid, text)
to authenticated;

alter publication supabase_realtime add table public.support_threads, public.support_messages;
