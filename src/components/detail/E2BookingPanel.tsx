import { useState } from 'react';
import { api } from '../../lib/api';
import { formatDate } from '../../lib/constants';
import { formatDollars } from '../../lib/recordFormat';

export interface E2Booking {
  estimate: string;
  estimate_summary: string;
  late_change_fee: string;
  price_confirmed_at: string | null;
  price_confirmed_by: string | null;
  changes: Array<{ label: string; before: string; after: string }>;
}

interface Props {
  bookingId: string;
  e2: E2Booking;
  price: unknown;
  hasDriver: boolean;
  /** A driver has the job, or finished it: the price can't change. */
  locked: boolean;
  onSaved: () => Promise<unknown> | void;
}

/** "$378.00" can be filled in; "$120/hour plus $90" must be worked out by a person. */
function fixedAmount(estimate: string): string {
  return estimate.replace(/,/g, '').match(/^\$?(\d+(?:\.\d{1,2})?)$/)?.[1] ?? '';
}

export function E2BookingPanel({ bookingId, e2, price, hasDriver, locked, onSaved }: Props) {
  const confirmed = typeof price === 'number' && !!e2.price_confirmed_at;
  const [value, setValue] = useState(confirmed ? String(price) : fixedAmount(e2.estimate));
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);

  const save = async (event: React.FormEvent) => {
    event.preventDefault();
    setBusy(true);
    setError('');
    try {
      await api.patch(`/api/bookings?id=${bookingId}`, { price: Number(value) });
      await onSaved();
    } catch (e) {
      setError(e instanceof Error ? e.message : 'The price was not saved');
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="mb-6 space-y-4 rounded border border-gray-200 bg-white p-4">
      {e2.changes.length > 0 && (
        <div role="alert" className="rounded border border-amber-300 bg-amber-50 p-3 text-sm">
          <p className="font-semibold text-amber-900">This booking changed in the E2 Local CRM</p>
          <p className="mt-1 text-amber-900">
            {hasDriver
              ? 'The driver still has the old details. Call them, then cancel the assignment if the job must change. This page updates within a few minutes after that.'
              : 'This page updates within a few minutes.'}
          </p>
          <ul className="mt-2 space-y-1 text-gray-800">
            {e2.changes.map((c) => (
              <li key={c.label}>
                <span className="font-medium">{c.label}:</span> {c.before || 'none'} → {c.after || 'none'}
              </li>
            ))}
          </ul>
        </div>
      )}

      <div>
        <h3 className="font-semibold">Price</h3>
        <p className="mt-1 text-sm text-gray-600">Estimate given to the customer: {e2.estimate || 'none'}</p>
        {e2.late_change_fee && (
          <p className="text-sm text-gray-600">Late change fee: {e2.late_change_fee}</p>
        )}
        {e2.estimate_summary && (
          <p className="mt-1 whitespace-pre-line text-sm text-gray-500">{e2.estimate_summary}</p>
        )}
      </div>

      {confirmed && (
        <p className="text-sm text-green-700">
          {formatDollars(price as number)} confirmed by {e2.price_confirmed_by} on{' '}
          {formatDate(e2.price_confirmed_at)}
        </p>
      )}

      {!locked && (
        <form onSubmit={save} className="flex flex-wrap items-end gap-2">
          <label className="text-sm text-gray-600">
            <span className="mb-1 block">Full job price in dollars. Driver pay is based on this.</span>
            <input
              type="number"
              min="0.01"
              max="100000"
              step="0.01"
              required
              value={value}
              onChange={(e) => setValue(e.target.value)}
            />
          </label>
          <button
            type="submit"
            disabled={busy}
            className="rounded bg-gray-900 px-3 py-1.5 text-sm text-white hover:bg-gray-800 disabled:opacity-50"
          >
            {busy ? 'Saving...' : confirmed ? 'Change price' : 'Confirm price'}
          </button>
        </form>
      )}
      {error && <p className="text-sm text-red-700">{error}</p>}
    </div>
  );
}
