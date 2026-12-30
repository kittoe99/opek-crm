-- Applied to the live project on 2026-12-30 as list_driver_earnings.
--
-- Read-only list of driver earnings for CRM admins, waiting ones first.
create function public.list_driver_earnings()
returns table (
  id uuid,
  status text,
  amount_cents integer,
  platform_fee_cents integer,
  description text,
  created_at timestamptz,
  driver_id uuid,
  driver_name text,
  payouts_enabled boolean,
  booking_id uuid,
  order_number text,
  customer_paid_cents bigint
)
language plpgsql
stable
security definer
set search_path to ''
as $$
begin
  if not public.is_crm_admin() then
    raise exception 'Only CRM admins can view driver earnings' using errcode = '42501';
  end if;

  return query
  select
    e.id, e.status, e.amount_cents, coalesce(e.platform_fee_cents, 0),
    e.description, e.created_at,
    d.id, d.full_name,
    exists (
      select 1 from public.driver_stripe_accounts s
      where s.driver_id = d.id and s.payouts_enabled
    ),
    b.id, b.order_number,
    (
      select coalesce(sum(p.amount_cents), 0) from public.payments p
      where p.booking_id = e.booking_id and p.status = 'succeeded'
    )
  from public.driver_earnings e
  join public.drivers d on d.id = e.driver_id
  left join public.bookings b on b.id = e.booking_id
  order by (e.status = 'pending') desc, e.created_at desc
  limit 500;
end;
$$;

revoke all on function public.list_driver_earnings() from public, anon;
grant execute on function public.list_driver_earnings() to authenticated;
