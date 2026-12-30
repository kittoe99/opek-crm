-- Applied to the live project on 2026-12-30 as crm_admin_read_grants.
-- The admin-only read rules on these tables already existed, but without a grant
-- the CRM could not use them. Row rules still decide who sees what: CRM admins
-- see everything, a driver sees only their own sign-up, everyone else nothing.
grant select on public.payments, public.provider_signups, public.schedule_visits, public.in_home_estimates to authenticated;
