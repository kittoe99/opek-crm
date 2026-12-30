-- The Customers list always failed here ("column reference "email" is ambiguous",
-- because the result columns share names with the tables), and the CRM then fell
-- back to a list with zero contacts and prebookings. Table columns now win.
create or replace function public.crm_customer_summary(p_search text default null::text)
returns table(id uuid, email text, name text, phone text, bookings bigint, contacts bigint, prebookings bigint, latest_at timestamp with time zone)
language plpgsql stable security definer set search_path to 'public' as $function$
#variable_conflict use_column
begin
  if auth.role() <> 'service_role' and not public.is_crm_admin() then
    return;
  end if;
  return query
  with contact_agg as (
    select lower(trim(customer_info->>'email')) as email, count(*)::bigint as contacts, max(created_at) as latest_at
    from public.contacts where coalesce(trim(customer_info->>'email'), '') <> '' group by 1
  ), prebooking_agg as (
    select lower(trim(customer_info->>'email')) as email, count(*)::bigint as prebookings, max(created_at) as latest_at
    from public."Prebooking" where coalesce(trim(customer_info->>'email'), '') <> '' group by 1
  ), all_emails as (
    select email from public.customers union select email from contact_agg union select email from prebooking_agg
  )
  select cust.id, ae.email, coalesce(cust.name, ''), coalesce(cust.phone, ''),
    coalesce(cust.booking_count, 0)::bigint, coalesce(ca.contacts, 0::bigint), coalesce(pa.prebookings, 0::bigint),
    greatest(cust.last_booking_at, ca.latest_at, pa.latest_at) as latest_at
  from all_emails ae
  left join public.customers cust on cust.email = ae.email
  left join contact_agg ca on ca.email = ae.email
  left join prebooking_agg pa on pa.email = ae.email
  where p_search is null or ae.email ilike '%' || lower(trim(p_search)) || '%'
     or coalesce(cust.name, '') ilike '%' || trim(p_search) || '%'
     or coalesce(cust.phone, '') ilike '%' || trim(p_search) || '%'
  order by latest_at desc nulls last;
end;
$function$;
