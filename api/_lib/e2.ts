import type { SupabaseClient } from '@supabase/supabase-js';

/** Bookings copied from the E2 Local CRM. See supabase/migrations/20261230210000_e2_link.sql. */
interface E2Record {
  status?: string;
  name?: string;
  phone?: string;
  email?: string;
  appointment_at?: string | null;
  details?: Record<string, unknown>;
}

const text = (value: unknown) => (value == null ? '' : String(value).trim());

const appointment = (r: E2Record) =>
  r.appointment_at
    ? new Intl.DateTimeFormat('en-US', {
        timeZone: 'America/Denver',
        dateStyle: 'medium',
        timeStyle: 'short',
      }).format(new Date(r.appointment_at))
    : [text(r.details?.preferred_date), text(r.details?.arrival_window)].filter(Boolean).join(', ');

const FIELDS: Array<[label: string, read: (r: E2Record) => string]> = [
  ['Status', (r) => (r.status === 'cancelled' ? 'Cancelled' : 'Active')],
  ['Appointment', appointment],
  ['Name', (r) => text(r.name)],
  ['Phone', (r) => text(r.phone)],
  ['Email', (r) => text(r.email) || text(r.details?.email)],
  ['Service', (r) => text(r.details?.service_type)],
  [
    'Address',
    ({ details: d = {} }) =>
      [d.service_address, d.unit_number, d.city, d.state, d.zip_code].map(text).filter(Boolean).join(', '),
  ],
  ['Drop-off', (r) => text(r.details?.dropoff_address)],
  ['Items', (r) => text(r.details?.items)],
  ['Estimate', (r) => text(r.details?.estimated_price)],
  ['Estimate details', (r) => text(r.details?.estimate_summary)],
  ['Late change fee', (r) => text(r.details?.late_change_fee)],
  ['Move details', (r) => text(r.details?.moving_details)],
  ['Notes', (r) => text(r.details?.notes)],
];

export async function getE2Booking(db: SupabaseClient, bookingId: string) {
  const { data } = await db
    .from('e2_imports')
    .select('latest, applied, needs_attention, price_confirmed_at, price_confirmed_by')
    .eq('record_id', bookingId)
    .maybeSingle();
  if (!data) return null;

  const latest = data.latest as E2Record;
  const applied = (data.applied ?? {}) as E2Record;
  return {
    estimate: text(latest.details?.estimated_price),
    estimate_summary: text(latest.details?.estimate_summary),
    late_change_fee: text(latest.details?.late_change_fee),
    price_confirmed_at: data.price_confirmed_at as string | null,
    price_confirmed_by: data.price_confirmed_by as string | null,
    changes: data.needs_attention
      ? FIELDS.map(([label, read]) => ({ label, before: read(applied), after: read(latest) })).filter(
          (c) => c.before !== c.after
        )
      : [],
  };
}

export async function getE2Flags(db: SupabaseClient, bookingIds: string[]) {
  const flags = new Map<string, { changed: boolean; price_confirmed: boolean }>();
  if (bookingIds.length === 0) return flags;
  const { data } = await db
    .from('e2_imports')
    .select('record_id, needs_attention, price_confirmed_at')
    .in('record_id', bookingIds);
  for (const row of data ?? []) {
    flags.set(row.record_id, { changed: row.needs_attention, price_confirmed: !!row.price_confirmed_at });
  }
  return flags;
}

/** Whether new records are still arriving. Null when the link is not set up. */
export async function getE2Link(db: SupabaseClient) {
  const [{ data }, { count }] = await Promise.all([
    db.from('e2_link_status').select('last_ok_at, last_error').maybeSingle(),
    db.from('e2_imports').select('source_id', { count: 'exact', head: true }).not('error', 'is', null),
  ]);
  return data ? { last_ok_at: data.last_ok_at, last_error: data.last_error, failed: count ?? 0 } : null;
}
