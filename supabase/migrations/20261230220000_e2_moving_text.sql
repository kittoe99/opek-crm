-- Applied to the live project on 2026-12-30 as e2_moving_text.
-- The website sends moving options as JSON in moving_details. Drivers read that
-- text, so turn it into plain lines. Anything else is kept as written.
create function e2_link.moving_text(p text) returns text
language plpgsql immutable set search_path to '' as $$
declare
  m jsonb;
  names constant jsonb := '{"both":"Load and unload","loading":"Loading only","unloading":"Unloading only","rearrange":"Rearranging inside the home",
    "studio":"Studio","1bed":"1 bedroom","2bed":"2 bedrooms","3plus":"3 or more bedrooms",
    "ground":"Ground floor","elevator":"Elevator","stairs":"Stairs",
    "piano":"Piano","treadmill":"Treadmill / gym","safe":"Safe / vault","pool_table":"Pool table","hot_tub":"Hot tub","gun_safe":"Gun safe"}';
  heavy text;
  access text := '';
  side text;
  place text;
  flights text;
begin
  begin
    m := p::jsonb;
  exception when others then
    return p;
  end;
  if jsonb_typeof(m) is distinct from 'object' or not m ? 'service_scope' then return p; end if;

  if jsonb_typeof(m->'heavy_items') = 'array' then
    select string_agg(coalesce(names->>i, replace(i, '_', ' ')), ', ') into heavy
      from jsonb_array_elements_text(m->'heavy_items') i;
  end if;

  foreach side in array array['pickup', 'dropoff'] loop
    place := m->>(side || '_access');
    if place <> '' then
      flights := m->>(side || '_flights');
      access := access || E'\n' || case side when 'pickup' then 'Pickup access: ' else 'Drop-off access: ' end
        || coalesce(names->>place, place)
        || case when place = 'stairs' and flights ~ '^[1-9]\d*$'
             then ', ' || flights || case flights when '1' then ' flight' else ' flights' end else '' end;
    end if;
  end loop;
  if access = '' and m->>'access_type' <> '' then
    access := E'\nAccess: ' || coalesce(names->>(m->>'access_type'), m->>'access_type');
  end if;

  return concat_ws(E'\n',
    coalesce(names->>(m->>'service_scope'), m->>'service_scope'),
    case when m->>'service_scope' = 'rearrange' then null
         when m->>'needs_truck' = 'true' then 'Truck: included'
         when m->>'needs_truck' = 'false' then 'Truck: provided by the customer' end,
    'Home size: ' || coalesce(names->>(m->>'home_size'), m->>'home_size'),
    'Crew: ' || (m->>'helpers') || case m->>'helpers' when '1' then ' helper' else ' helpers' end,
    'Time: about ' || (m->>'hours') || case m->>'hours' when '1' then ' hour' else ' hours' end,
    'Heavy items: ' || heavy,
    nullif(ltrim(access, E'\n'), ''),
    case when m->>'needs_packing_help' = 'true' then 'Packing help needed' end,
    case when m->>'needs_disassembly' = 'true' then 'Disassembly needed' end);
end;
$$;
revoke all on function e2_link.moving_text(text) from public;

-- Same as before, except that moving_details goes through moving_text.
create or replace function e2_link.shape(p_kind text, p jsonb) returns jsonb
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
        nullif(e2_link.moving_text(d->>'moving_details'), ''),
        nullif(d->>'notes', ''))),
    -- Compared, never stored on the booking: drivers can read the booking, and
    -- both of these can hold the customer's price.
    'estimate', jsonb_build_array(d->'estimated_price', d->'estimate_summary', d->'late_change_fee'),
    'cancelled', coalesce(p->>'status' = 'cancelled', false));
end;
$$;

-- Correct bookings already copied with the raw text. The price is not affected.
update public.bookings b set booking_details =
    b.booking_details || jsonb_build_object('details', e2_link.shape('booking', i.applied)->'details'->'details')
  from public.e2_imports i
  where i.kind = 'booking' and i.record_id = b.id
    and b.booking_details->>'details' like '%"service_scope"%';
