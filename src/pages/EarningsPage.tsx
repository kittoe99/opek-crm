import { useState } from 'react';
import { Link } from 'react-router-dom';
import { DataTable } from '../components/DataTable';
import { FetchError } from '../components/FetchError';
import { formatCents, formatDate } from '../lib/constants';
import { api } from '../lib/api';
import { useFetch } from '../lib/useFetch';

interface EarningRow {
  id: string;
  status: string;
  amount_cents: number;
  platform_fee_cents: number;
  description: string | null;
  created_at: string;
  driver_id: string;
  driver_name: string;
  payouts_enabled: boolean;
  booking_id: string | null;
  order_number: string | null;
  customer_paid_cents: number;
}

const FILTERS = [
  { value: 'pending', label: 'Waiting for approval' },
  { value: 'available', label: 'Approved' },
  { value: 'processing', label: 'Paying out' },
  { value: 'paid_out', label: 'Paid' },
  { value: 'cancelled', label: 'Cancelled' },
];

const jobPrice = (row: EarningRow) => row.amount_cents + row.platform_fee_cents;

export function EarningsPage() {
  const [filter, setFilter] = useState('pending');
  const [confirming, setConfirming] = useState('');
  const [busy, setBusy] = useState('');
  const [message, setMessage] = useState('');

  const { data, error, loading, setError, reload } = useFetch(
    () => api.get<{ items: EarningRow[] }>('/api/payments?resource=earnings').then((d) => d.items ?? []),
    []
  );

  const items = data ?? [];
  const rows = items.filter((e) => e.status === filter);
  const total = rows.reduce((sum, e) => sum + e.amount_cents, 0);

  const approve = async (row: EarningRow) => {
    setBusy(row.id);
    setMessage('');
    let failure = '';
    try {
      await api.patch(`/api/payments?resource=earnings&id=${row.id}`, { action: 'approve' });
      setMessage(`Approved ${formatCents(row.amount_cents)} for ${row.driver_name}.`);
    } catch (e) {
      failure = e instanceof Error ? e.message : 'Approval failed';
    }
    // Show what the database says now, whether or not the approval worked.
    await reload().catch(() => {});
    if (failure) setError(failure);
    setConfirming('');
    setBusy('');
  };

  return (
    <div>
      <h2 className="page-title">Driver earnings</h2>
      <p className="mb-4 mt-1 text-sm text-gray-500">
        Approving an earning lets the driver cash it out. It does not send money by itself.
      </p>
      <FetchError message={error} onDismiss={() => setError('')} />
      {message && <p className="mb-4 rounded bg-green-50 px-3 py-2 text-sm text-green-700">{message}</p>}

      <div className="mb-4 flex flex-wrap gap-2">
        {FILTERS.map((f) => (
          <button
            key={f.value}
            type="button"
            aria-pressed={filter === f.value}
            onClick={() => {
              setFilter(f.value);
              setConfirming('');
            }}
            className={`rounded-md border px-3 py-1.5 text-sm ${
              filter === f.value
                ? 'border-gray-900 bg-gray-900 text-white'
                : 'border-gray-300 bg-white text-gray-600 hover:bg-gray-50'
            }`}
          >
            {f.label} ({items.filter((e) => e.status === f.value).length})
          </button>
        ))}
      </div>

      {loading && !data ? (
        <p className="text-gray-500">Loading...</p>
      ) : !data ? null : (
        <>
          {rows.length > 0 && (
            <p className="mb-2 text-sm text-gray-600">
              Total for drivers: <strong>{formatCents(total)}</strong>
            </p>
          )}
          <DataTable
            rows={rows}
            emptyMessage="No earnings here."
            columns={[
              {
                key: 'driver_name',
                label: 'Driver',
                render: (r) => (
                  <>
                    <Link to={`/drivers/${r.driver_id}`} className="text-blue-600 hover:underline">
                      {r.driver_name}
                    </Link>
                    {!r.payouts_enabled && (
                      <span className="block text-xs text-amber-700">Payout account not ready</span>
                    )}
                  </>
                ),
              },
              {
                key: 'order_number',
                label: 'Job',
                render: (r) => (
                  <>
                    {r.booking_id ? (
                      <Link to={`/bookings/${r.booking_id}`} className="text-blue-600 hover:underline">
                        {r.order_number ?? 'View'}
                      </Link>
                    ) : (
                      '—'
                    )}
                    <span className="block text-xs text-gray-500">{r.description?.replace(/_/g, ' ')}</span>
                  </>
                ),
              },
              {
                key: 'customer_paid_cents',
                label: 'Customer paid',
                render: (r) => (
                  <span className={r.customer_paid_cents < jobPrice(r) ? 'text-amber-700' : ''}>
                    {formatCents(r.customer_paid_cents)} of {formatCents(jobPrice(r))}
                  </span>
                ),
              },
              { key: 'platform_fee_cents', label: 'Opek keeps', render: (r) => formatCents(r.platform_fee_cents) },
              {
                key: 'amount_cents',
                label: 'Driver gets',
                render: (r) => <strong className="text-gray-900">{formatCents(r.amount_cents)}</strong>,
              },
              { key: 'created_at', label: 'Created', render: (r) => formatDate(r.created_at) },
              ...(filter === 'pending'
                ? [
                    {
                      key: 'id',
                      label: 'Action',
                      render: (r: EarningRow) =>
                        confirming === r.id ? (
                          <div className="min-w-44 space-y-2">
                            <p className="text-xs text-gray-700">
                              Let {r.driver_name} cash out {formatCents(r.amount_cents)}?
                              {r.customer_paid_cents < jobPrice(r) && (
                                <span className="block text-amber-700">
                                  Recorded payments don't cover the full price.
                                </span>
                              )}
                            </p>
                            <div className="flex gap-2">
                              <button
                                type="button"
                                disabled={busy !== ''}
                                onClick={() => approve(r)}
                                className="rounded bg-gray-900 px-2.5 py-1 text-xs text-white hover:bg-gray-700 disabled:opacity-50"
                              >
                                {busy === r.id ? 'Approving...' : 'Yes, approve'}
                              </button>
                              <button
                                type="button"
                                disabled={busy !== ''}
                                onClick={() => setConfirming('')}
                                className="rounded border border-gray-300 px-2.5 py-1 text-xs hover:bg-gray-50 disabled:opacity-50"
                              >
                                Go back
                              </button>
                            </div>
                          </div>
                        ) : (
                          <button
                            type="button"
                            disabled={busy !== ''}
                            onClick={() => setConfirming(r.id)}
                            className="rounded border border-gray-300 px-2.5 py-1 text-xs hover:bg-gray-50 disabled:opacity-50"
                          >
                            Approve
                          </button>
                        ),
                    },
                  ]
                : []),
            ]}
          />
        </>
      )}
    </div>
  );
}
