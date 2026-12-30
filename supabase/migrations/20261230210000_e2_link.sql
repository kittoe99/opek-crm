-- Applied to the live project on 2026-12-30 as e2_link.
--
-- Copies new Opek bookings, quote requests and contact messages from the
-- E2 Local CRM. Every two minutes the database asks the E2 feed
-- (opek-sms/supabase/functions/opek-records) for anything new or changed.
--
-- * Copied bookings start as "pending", with no price. An admin confirms the
--   price before the job can be offered, because driver pay is based on it.
-- * Later changes are applied by themselves, except while a driver has the job:
--   those wait in e2_imports (needs_attention) until the driver is taken off it.
-- * Copied records skip the old emails and text reminders: E2 sends its own.

create schema e2_link;
revoke all on schema e2_link from public;

-- Marks a copied record. Website visitors can insert into these tables, so they
-- must not be able to set it.
alter table public.bookings add column source_id uuid unique;
alter table public."Prebooking" add column source_id uuid unique;
alter table public.contacts add column source_id uuid unique;
alter policy "Allow public inserts" on public.bookings with check (source_id is null);
alter policy "Allow public inserts" on public.contacts with check (source_id is null);

create or replace trigger validate_booking_submission before insert on public.bookings
  for each row when (new.source_id is null) execute function public.validate_booking_submission();
create or replace trigger send_notification_on_insert after insert on public.bookings
  for each row when (new.source_id is null) execute function public.trigger_send_form_notification();
create or replace trigger bookings_auto_enroll_appointment_reminders
  after insert or update of status, customer_info, booking_details, location_info on public.bookings
  for each row when (new.source_id is null) execute function public.sms_auto_enroll_appointment_booking();
create or replace trigger send_notification_on_insert after insert on public."Prebooking"
  for each row when (new.source_id is null) execute function public.trigger_send_form_notification();
create or replace trigger prebooking_auto_enroll_quote_requests
  after insert or update of customer_info, booking_details on public."Prebooking"
  for each row when (new.source_id is null) execute function public.sms_auto_enroll_quote_prebooking();
create or replace trigger send_notification_on_insert after insert on public.contacts
  for each row when (new.source_id is null) execute function public.trigger_send_form_notification();

-- The CRM works through the admin's own login. These tables already had
-- admin-only rules, but without a grant the CRM could not use them at all.
grant select on public."Prebooking", public.contacts, public.order_status_history to authenticated;
grant insert on public.order_status_history to authenticated;
grant update (status) on public.bookings, public."Prebooking" to authenticated;
create policy "CRM admin update prebookings" on public."Prebooking"
  for update to authenticated using (public.is_crm_admin()) with check (public.is_crm_admin());

create table public.e2_imports (
  source_id uuid primary key,
  kind text not null check (kind in ('booking', 'quote', 'contact')),
  record_id uuid,                       -- the copied row; null if it was never needed
  latest jsonb not null,                -- as E2 has it now
  applied jsonb,                        -- as last copied here
  needs_attention boolean not null generated always as (latest is distinct from applied) stored,
  error text,
  price_confirmed_at timestamptz,
  price_confirmed_by text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index e2_imports_record on public.e2_imports (record_id);
create index e2_imports_attention on public.e2_imports (updated_at) where needs_attention;
alter table public.e2_imports enable row level security;
revoke all on public.e2_imports from anon, authenticated;
grant select on public.e2_imports to authenticated;
create policy "CRM admin read e2_imports" on public.e2_imports
  for select to authenticated using (public.is_crm_admin());

create table public.e2_link_status (
  only_row boolean primary key default true check (only_row),
  feed_url text not null,
  start_at timestamptz not null default now(),   -- nothing older is copied
  cursor_at timestamptz not null default now(),  -- everything up to here has been read
  request_id bigint,
  requested_at timestamptz,
  last_ok_at timestamptz,
  last_error text
);
alter table public.e2_link_status enable row level security;
revoke all on public.e2_link_status from anon, authenticated;
grant select (last_ok_at, last_error) on public.e2_link_status to authenticated;
create policy "CRM admin read e2_link_status" on public.e2_link_status
  for select to authenticated using (public.is_crm_admin());

create function e2_link.state_code(p text) returns text language sql immutable set search_path to '' as $$
  select coalesce((jsonb_build_object(
    'ALABAMA','AL','ALASKA','AK','ARIZONA','AZ','ARKANSAS','AR','CALIFORNIA','CA','COLORADO','CO',
    'CONNECTICUT','CT','DELAWARE','DE','DISTRICT OF COLUMBIA','DC','FLORIDA','FL','GEORGIA','GA',
    'HAWAII','HI','IDAHO','ID','ILLINOIS','IL','INDIANA','IN','IOWA','IA','KANSAS','KS','KENTUCKY','KY',
    'LOUISIANA','LA','MAINE','ME','MARYLAND','MD','MASSACHUSETTS','MA','MICHIGAN','MI','MINNESOTA','MN')
    || jsonb_build_object(
    'MISSISSIPPI','MS','MISSOURI','MO','MONTANA','MT','NEBRASKA','NE','NEVADA','NV','NEW HAMPSHIRE','NH',
    'NEW JERSEY','NJ','NEW MEXICO','NM','NEW YORK','NY','NORTH CAROLINA','NC','NORTH DAKOTA','ND',
    'OHIO','OH','OKLAHOMA','OK','OREGON','OR','PENNSYLVANIA','PA','RHODE ISLAND','RI',
    'SOUTH CAROLINA','SC','SOUTH DAKOTA','SD','TENNESSEE','TN','TEXAS','TX','UTAH','UT','VERMONT','VT',
    'VIRGINIA','VA','WASHINGTON','WA','WEST VIRGINIA','WV','WISCONSIN','WI','WYOMING','WY'
  )) ->> upper(trim(p)), upper(trim(coalesce(p, ''))));
$$;

-- An E2 record in the shape this CRM and the driver app use.
create function e2_link.shape(p_kind text, p jsonb) returns jsonb
language plpgsql stable set search_path to '' as $$
declare
  d jsonb := case when jsonb_typeof(p->'details') = 'object' then p->'details' else '{}' end;
  -- The appointment is what gets rescheduled; preferred_date keeps the old day.
  appt timestamp := (p->>'appointment_at')::timestamptz at time zone 'America/Denver';
  person jsonb := jsonb_build_object(
    'name', coalesce(p->>'name', ''),
    'email', lower(coalesce(nullif(trim(p->>'email'), ''), trim(d->>'email'), '')),
    'phone', coalesce(p->>'phone', ''));
  items jsonb := case when nullif(trim(coalesce(d->>'items', d->>'items_to_remove')), '') is null then '[]'
    else jsonb_build_array(trim(coalesce(d->>'items', d->>'items_to_remove'))) end;
begin
  if p_kind = 'contact' then
    return jsonb_build_object('customer', person, 'contact', jsonb_build_object(
      'subject', coalesce(d->>'subject', ''), 'message', coalesce(d->>'message', '')));
  end if;

  if p_kind = 'quote' then
    return jsonb_build_object('customer', person, 'details', jsonb_strip_nulls(jsonb_build_object(
      'service_type', nullif(d->>'service_type', ''),
      'zip_code', substring(d->>'pickup_location' from '^\s*(\d{5})\s*$'),
      'estimated_items', items,
      'estimate_summary', nullif(d->>'estimate_summary', ''),
      'price', substring(replace(d->>'estimated_price', ',', '') from '^\s*\$?(\d{1,7}(?:\.\d{1,2})?)\s*$')::numeric,
      'details', nullif(concat_ws(E'\n',
        case when d->>'pickup_location' !~ '^\s*\d{5}\s*$' then 'Pickup: ' || nullif(d->>'pickup_location', '') end,
        nullif(d->>'access_details', '')), ''))));
  end if;

  return jsonb_build_object(
    'customer', person,
    'location', jsonb_strip_nulls(jsonb_build_object(
      'address', coalesce(d->>'service_address', ''),
      'unit_number', nullif(d->>'unit_number', ''),
      'city', coalesce(d->>'city', ''),
      'state', e2_link.state_code(d->>'state'),
      'zip_code', coalesce(d->>'zip_code', ''),
      'address_b', nullif(d->>'dropoff_address', ''))),
    'details', jsonb_build_object(
      'service_type', coalesce(nullif(d->>'service_type', ''), 'Junk Removal'),
      'preferred_date', coalesce(to_char(appt, 'YYYY-MM-DD'), d->>'preferred_date', ''),
      'preferred_time', coalesce(
        to_char(appt, 'FMHH12:MI AM') || ' – ' || to_char(appt + interval '1 hour', 'FMHH12:MI AM'),
        d->>'arrival_window', ''),
      'estimated_items', items,
      'details', concat_ws(E'\n',
        'Drop-off: ' || nullif(d->>'dropoff_address', ''),
        nullif(d->>'moving_details', ''),
        nullif(d->>'notes', ''))),
    -- Compared, never stored on the booking: drivers can read the booking, and
    -- both of these can hold the customer's price.
    'estimate', jsonb_build_array(d->'estimated_price', d->'estimate_summary', d->'late_change_fee'),
    'cancelled', coalesce(p->>'status' = 'cancelled', false));
end;
$$;

-- Brings one copied record up to date, or leaves it waiting if a driver has the job.
create function e2_link.apply(p_source_id uuid) returns void
language plpgsql security definer set search_path to '' as $$
declare
  r public.e2_imports;
  b public.bookings;
  new_s jsonb;
  old_s jsonb;
  v_id uuid;
  v_order text;
  chars constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_created timestamptz;
begin
  select * into r from public.e2_imports where source_id = p_source_id for update;
  if not found or not r.needs_attention then return; end if;
  new_s := e2_link.shape(r.kind, r.latest);
  v_created := coalesce((r.latest->>'created_at')::timestamptz, now());

  if r.kind = 'contact' then
    if r.record_id is null then
      insert into public.contacts (customer_info, contact_info, created_at, source_id)
      values (new_s->'customer', new_s->'contact', v_created, r.source_id) returning id into v_id;
    end if;
  elsif r.kind = 'quote' then
    if r.record_id is null then
      insert into public."Prebooking" (customer_info, booking_details, status, created_at, source_id)
      values (new_s->'customer', new_s->'details', 'pending', v_created, r.source_id) returning id into v_id;
    end if;
  elsif r.record_id is null then
    -- Cancelled before it was ever copied: nothing to do here.
    if not (new_s->>'cancelled')::boolean then
      loop
        select 'OPK-' || string_agg(substr(chars, floor(random() * length(chars) + 1)::int, 1), '')
          into v_order from generate_series(1, 6);
        exit when not exists (select 1 from public.bookings where order_number = v_order);
      end loop;
      insert into public.bookings (order_number, customer_info, location_info, booking_details, status, created_at, source_id)
      values (v_order, new_s->'customer', new_s->'location', new_s->'details', 'pending', v_created, r.source_id)
      returning id into v_id;
    end if;
  else
    old_s := e2_link.shape(r.kind, r.applied);
    -- Holding the booking also holds off a new assignment until this commits.
    select * into b from public.bookings where id = r.record_id for update;
    if found and new_s is distinct from old_s
       and not exists (select 1 from public.job_assignments
                       where booking_id = b.id and status = 'completed') then
      if exists (select 1 from public.job_assignments
                 where booking_id = b.id and status in ('offered', 'accepted', 'in_progress')) then
        update public.e2_imports set error = null where source_id = r.source_id;
        return;  -- stays "needs attention"
      end if;

      -- A different job may need a different price.
      if (new_s->'estimate', new_s->'location', new_s->'details'->'service_type',
          new_s->'details'->'estimated_items', new_s->'details'->'details')
         is distinct from
         (old_s->'estimate', old_s->'location', old_s->'details'->'service_type',
          old_s->'details'->'estimated_items', old_s->'details'->'details') then
        b.booking_details := b.booking_details - 'price';
        r.price_confirmed_at := null;
        r.price_confirmed_by := null;
      end if;

      update public.bookings set
        customer_info = b.customer_info || (new_s->'customer'),
        location_info = new_s->'location',
        booking_details = b.booking_details || (new_s->'details'),
        status = case
          when (new_s->>'cancelled')::boolean then 'cancelled'
          when (old_s->>'cancelled')::boolean and b.status = 'cancelled' then 'pending'
          else b.status end
      where id = b.id;

      if (new_s->>'cancelled')::boolean and b.status <> 'cancelled' then
        insert into public.order_status_history (booking_id, status, note)
        values (b.id, 'cancelled', 'Cancelled in the E2 Local CRM');
      elsif (old_s->>'cancelled')::boolean and not (new_s->>'cancelled')::boolean and b.status = 'cancelled' then
        insert into public.order_status_history (booking_id, status, note)
        values (b.id, 'pending', 'Reopened in the E2 Local CRM');
      end if;
    end if;
  end if;

  update public.e2_imports set
    applied = latest, record_id = coalesce(record_id, v_id), error = null,
    price_confirmed_at = r.price_confirmed_at, price_confirmed_by = r.price_confirmed_by,
    updated_at = now()
  where source_id = r.source_id;
end;
$$;

-- Applies whatever is waiting. One bad record never holds up the others.
create function e2_link.apply_waiting() returns void
language plpgsql security definer set search_path to '' as $$
declare v_id uuid;
begin
  for v_id in select source_id from public.e2_imports where needs_attention order by created_at loop
    begin
      perform e2_link.apply(v_id);
    exception when others then
      update public.e2_imports set error = sqlerrm where source_id = v_id;
    end;
  end loop;
end;
$$;

create function e2_link.receive(p_records jsonb) returns void
language plpgsql security definer set search_path to '' as $$
declare rec jsonb;
begin
  for rec in select * from jsonb_array_elements(p_records) loop
    insert into public.e2_imports as i (source_id, kind, latest)
    values ((rec->>'id')::uuid, rec->>'kind', rec - 'id' - 'kind')
    on conflict (source_id) do update set latest = excluded.latest, updated_at = now()
      where i.latest is distinct from excluded.latest;
  end loop;
end;
$$;

-- Runs every two minutes: reads the last answer, then asks again. Requests are
-- sent after commit, so an answer is always picked up on a later run.
create function e2_link.tick() returns void
language plpgsql security definer set search_path to '' as $$
declare
  s public.e2_link_status;
  resp record;
  body jsonb;
  v_key text;
begin
  select * into s from public.e2_link_status for update skip locked;
  if not found then return; end if;

  if s.request_id is not null then
    select status_code, content, timed_out, error_msg into resp
      from net._http_response where id = s.request_id;
    if found then
      begin
        if resp.status_code is distinct from 200 then
          raise exception '%', coalesce(resp.error_msg, 'E2 answered with status ' || resp.status_code, 'no answer from E2');
        end if;
        body := resp.content::jsonb;
        perform e2_link.receive(body->'records');
        -- Re-reads the last 10 minutes each time; unchanged records are ignored.
        update public.e2_link_status set last_ok_at = now(), last_error = null,
          cursor_at = greatest(cursor_at, coalesce((body->>'next')::timestamptz, s.requested_at - interval '10 minutes'));
      exception when others then
        update public.e2_link_status set last_error = left(sqlerrm, 300);
      end;
      delete from net._http_response where id = s.request_id;  -- holds customer details
    elsif s.requested_at > now() - interval '5 minutes' then
      perform e2_link.apply_waiting();
      return;
    else
      update public.e2_link_status set last_error = 'E2 did not answer';
    end if;
  end if;

  perform e2_link.apply_waiting();

  select decrypted_secret into v_key from vault.decrypted_secrets where name = 'e2_feed_key';
  update public.e2_link_status set requested_at = now(), request_id = net.http_get(
    url := feed_url,
    params := jsonb_build_object('since', cursor_at, 'start', start_at),
    headers := jsonb_build_object('x-feed-key', coalesce(v_key, '')),
    timeout_milliseconds := 20000);
end;
$$;
revoke all on all functions in schema e2_link from public;

-- A copied booking can be offered only once its price is confirmed.
create function e2_link.check_assignment() returns trigger
language plpgsql security definer set search_path to '' as $$
begin
  -- Wait for any E2 change being applied to this booking, then check the result.
  perform 1 from public.bookings where id = new.booking_id for update;
  if exists (select 1 from public.bookings where id = new.booking_id and source_id is not null and status = 'cancelled') then
    raise exception 'This booking is cancelled';
  end if;
  if exists (select 1 from public.e2_imports where record_id = new.booking_id and kind = 'booking' and price_confirmed_at is null) then
    raise exception 'Confirm the price before offering this job';
  end if;
  return new;
end;
$$;
revoke all on function e2_link.check_assignment() from public;
create trigger check_e2_booking before insert on public.job_assignments
  for each row execute function e2_link.check_assignment();

create function public.confirm_booking_price(p_booking_id uuid, p_price numeric) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_crm_admin() then
    raise exception 'Only CRM admins can set a price' using errcode = '42501';
  end if;
  if p_price is null or p_price <= 0 or p_price > 100000 or p_price <> round(p_price, 2) then
    raise exception 'Enter a price in dollars, such as 378 or 378.50';
  end if;
  -- Same locking order as e2_link.apply.
  perform 1 from public.e2_imports where record_id = p_booking_id and kind = 'booking' for update;
  if not found then raise exception 'This booking did not come from the E2 Local CRM'; end if;
  perform 1 from public.bookings where id = p_booking_id for update;
  if exists (select 1 from public.job_assignments where booking_id = p_booking_id
             and status in ('offered', 'accepted', 'in_progress', 'completed')) then
    raise exception 'A driver already has this job at the current price. Cancel the assignment first.';
  end if;
  update public.bookings set booking_details = booking_details || jsonb_build_object('price', p_price)
    where id = p_booking_id;
  update public.e2_imports set price_confirmed_at = now(), price_confirmed_by = auth.jwt()->>'email'
    where record_id = p_booking_id and kind = 'booking';
end;
$$;
revoke all on function public.confirm_booking_price(uuid, numeric) from public, anon;
grant execute on function public.confirm_booking_price(uuid, numeric) to authenticated;

-- To switch it on, after this migration and the E2 feed are live:
--   1. Store a random key in the vault as e2_feed_key and put its SHA-256 in the feed.
--   2. insert into public.e2_link_status (feed_url) values ('<E2 project URL>/functions/v1/opek-records');
--   3. select cron.schedule('e2-link', '*/2 * * * *', 'select e2_link.tick()');
-- To switch it off: select cron.unschedule('e2-link');
