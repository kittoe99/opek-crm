import { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { DataTable } from '../components/DataTable';
import { FetchError } from '../components/FetchError';
import { StatusBadge } from '../components/StatusBadge';
import { BOOKING_STATUSES, formatDate } from '../lib/constants';
import { api } from '../lib/api';
import { useFetch } from '../lib/useFetch';

interface BookingRow {
  id: string;
  order_number: string;
  name: string;
  email: string;
  phone: string;
  status: string;
  preferred_date: string;
  service_type: string;
  created_at: string;
  e2?: { changed: boolean; price_confirmed: boolean } | null;
}

interface E2Link {
  last_ok_at: string | null;
  last_error: string | null;
  failed: number;
}

export function BookingsPage() {
  const navigate = useNavigate();
  const [status, setStatus] = useState('');
  const [search, setSearch] = useState('');

  const { data, error, loading, setError } = useFetch(
    () => {
      const params = new URLSearchParams();
      if (status) params.set('status', status);
      if (search) params.set('search', search);
      const q = params.toString() ? `?${params}` : '';
      return api.get<{ items: BookingRow[]; e2_link?: E2Link | null }>(`/api/bookings${q}`);
    },
    [status, search]
  );

  const items = data?.items ?? [];
  const link = data?.e2_link;

  return (
    <div>
      <div className="mb-4 flex flex-wrap items-center gap-3">
        <h2 className="page-title">Bookings</h2>
        <select value={status} onChange={(e) => setStatus(e.target.value)}>
          <option value="">All statuses</option>
          {BOOKING_STATUSES.map((s) => (
            <option key={s} value={s}>
              {s}
            </option>
          ))}
        </select>
        <input
          type="search"
          placeholder="Search order, email, phone..."
          value={search}
          onChange={(e) => setSearch(e.target.value)}
        />
      </div>
      <FetchError message={error} onDismiss={() => setError('')} />
      {link && <E2LinkLine link={link} />}
      {loading && items.length === 0 ? (
        <p className="text-gray-500">Loading...</p>
      ) : (
        <DataTable
          rows={items}
          onRowClick={(row) => navigate(`/bookings/${row.id}`)}
          columns={[
            { key: 'order_number', label: 'Order', render: (r) => <OrderCell row={r} /> },
            { key: 'name', label: 'Customer' },
            { key: 'email', label: 'Email' },
            { key: 'service_type', label: 'Service' },
            { key: 'preferred_date', label: 'Date' },
            { key: 'status', label: 'Status', render: (r) => <StatusBadge status={r.status} /> },
            { key: 'created_at', label: 'Created', render: (r) => formatDate(r.created_at) },
          ]}
        />
      )}
    </div>
  );
}

function OrderCell({ row }: { row: BookingRow }) {
  const flag = row.e2?.changed
    ? 'Changed in E2'
    : row.e2 && !row.e2.price_confirmed && row.status !== 'cancelled'
      ? 'Needs price'
      : '';
  return (
    <>
      {row.order_number}
      {flag && (
        <span className="ml-2 whitespace-nowrap rounded-full bg-amber-100 px-2 py-0.5 text-xs font-medium text-amber-800">
          {flag}
        </span>
      )}
    </>
  );
}

const E2_LATE_AFTER_MS = 15 * 60 * 1000;

function E2LinkLine({ link }: { link: E2Link }) {
  const late = !link.last_ok_at || Date.now() - new Date(link.last_ok_at).getTime() > E2_LATE_AFTER_MS;
  return (
    <div className="mb-4 space-y-1 text-sm">
      <p className={late ? 'text-red-700' : 'text-gray-500'}>
        {late ? 'New bookings are not coming in from the E2 Local CRM. ' : ''}
        E2 Local CRM last checked: {link.last_ok_at ? formatDate(link.last_ok_at) : 'none yet'}
        {late && link.last_error ? ` (${link.last_error})` : ''}
      </p>
      {link.failed > 0 && (
        <p className="text-red-700">
          {link.failed} {link.failed === 1 ? 'record' : 'records'} from the E2 Local CRM could not be copied.
        </p>
      )}
    </div>
  );
}
