import { useEffect, useRef, useState, type FormEvent } from 'react';
import { Link, useParams } from 'react-router-dom';
import { FetchError } from '../components/FetchError';
import { api } from '../lib/api';
import { SUPPORT_LOADED, useSupportChanges } from '../lib/useSupport';

interface Thread {
  id: string;
  kind: 'chat' | 'ticket';
  ticket_number: number | null;
  category: string | null;
  subject: string | null;
  status: 'open' | 'resolved';
  last_message: string;
  last_message_at: string;
  last_driver_message_id: number;
  staff_read_id: number;
  driver: { id: string; full_name: string | null; email: string | null; phone: string | null; status: string } | null;
}

interface Message {
  id: number;
  sender: 'driver' | 'staff';
  body: string;
  created_at: string;
}

const CATEGORIES: Record<string, string> = {
  job: 'A job',
  payment: 'Pay or payouts',
  account: 'Account',
  app: 'The app',
  other: 'Something else',
};

const FILTERS = [
  { value: 'chat', label: 'Live chat', match: (t: Thread) => t.kind === 'chat' && t.status === 'open' },
  { value: 'ticket', label: 'Tickets', match: (t: Thread) => t.kind === 'ticket' && t.status === 'open' },
  { value: 'resolved', label: 'Resolved', match: (t: Thread) => t.status === 'resolved' },
];

const isUnread = (t: Thread) => t.last_driver_message_id > t.staff_read_id;
const driverName = (t: Thread) => t.driver?.full_name || t.driver?.email || 'Driver';
const title = (t: Thread) => (t.kind === 'chat' ? 'Live chat' : `#${t.ticket_number} ${t.subject}`);
const when = (iso: string) =>
  new Date(iso).toLocaleString('en-US', { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
const messageOf = (e: unknown, fallback: string) => (e instanceof Error ? e.message : fallback);

export function SupportPage() {
  const { id } = useParams();
  const [threads, setThreads] = useState<Thread[] | null>(null);
  const [error, setError] = useState('');
  const [filter, setFilter] = useState('');

  const load = () =>
    api
      .get<{ items: Thread[] }>('/api/records?type=support')
      .then((d) => {
        setThreads(d.items);
        setError('');
        window.dispatchEvent(new Event(SUPPORT_LOADED));
      })
      .catch((e) => setError(messageOf(e, 'Could not load support')));

  useEffect(() => {
    load();
  }, []);
  useSupportChanges(load);

  // Until a tab is picked, show the one holding the open conversation,
  // or tickets when they are all that is waiting.
  const items = threads ?? [];
  const has = (value: string) => items.some(FILTERS.find((f) => f.value === value)!.match);
  const current = items.find((t) => t.id === id);
  const shown =
    filter ||
    (current && FILTERS.find((f) => f.match(current))?.value) ||
    (!has('chat') && has('ticket') ? 'ticket' : 'chat');
  const rows = items.filter(FILTERS.find((f) => f.value === shown)!.match);

  return (
    <div>
      <h2 className="page-title">Driver support</h2>
      <p className="mb-4 mt-1 text-sm text-gray-500">
        Messages from the driver app. New ones appear here while this page is open.
      </p>
      <FetchError message={error} onDismiss={() => setError('')} />

      <div className="mb-4 flex flex-wrap gap-2">
        {FILTERS.map((f) => {
          const matching = items.filter(f.match);
          const unread = matching.filter(isUnread).length;
          return (
            <button
              key={f.value}
              type="button"
              aria-pressed={shown === f.value}
              onClick={() => setFilter(f.value)}
              className={`rounded-md border px-3 py-1.5 text-sm ${
                shown === f.value
                  ? 'border-gray-900 bg-gray-900 text-white'
                  : 'border-gray-300 bg-white text-gray-600 hover:bg-gray-50'
              }`}
            >
              {f.label} ({matching.length}){unread > 0 && ` · ${unread} new`}
            </button>
          );
        })}
      </div>

      {!threads ? (
        !error && <p className="text-gray-500">Loading...</p>
      ) : (
        <div className="grid gap-4 lg:grid-cols-[20rem_minmax(0,1fr)]">
          <div className="card max-h-[32rem] divide-y divide-gray-100 overflow-y-auto lg:max-h-[calc(100vh-13rem)]">
            {rows.length === 0 && <p className="p-4 text-sm text-gray-500">Nothing here.</p>}
            {rows.map((t) => (
              <Link
                key={t.id}
                to={`/support/${t.id}`}
                aria-current={t.id === id ? 'true' : undefined}
                className={`block p-3 hover:bg-gray-50 ${t.id === id ? 'bg-gray-100' : ''}`}
              >
                <span className="flex items-baseline justify-between gap-2">
                  <span className={`truncate text-sm ${isUnread(t) ? 'font-semibold' : ''}`}>{driverName(t)}</span>
                  <span className="shrink-0 text-xs text-gray-500">{when(t.last_message_at)}</span>
                </span>
                {t.kind === 'ticket' && <span className="block truncate text-sm text-gray-700">{title(t)}</span>}
                <span className="flex items-center gap-2">
                  <span className="min-w-0 flex-1 truncate text-xs text-gray-500">{t.last_message}</span>
                  {isUnread(t) && (
                    <span className="shrink-0 rounded bg-blue-100 px-1.5 text-xs font-medium text-blue-800">New</span>
                  )}
                </span>
              </Link>
            ))}
          </div>
          {id ? (
            <Conversation key={id} id={id} onChanged={load} />
          ) : (
            <div className="card flex items-center justify-center p-10 text-sm text-gray-500">
              Pick a conversation to read and answer it.
            </div>
          )}
        </div>
      )}
    </div>
  );
}

function Conversation({ id, onChanged }: { id: string; onChanged: () => void }) {
  const [thread, setThread] = useState<Thread | null>(null);
  const [messages, setMessages] = useState<Message[]>([]);
  const [error, setError] = useState('');
  const [text, setText] = useState('');
  const [busy, setBusy] = useState(false);
  const end = useRef<HTMLDivElement>(null);
  const alive = useRef(true);
  // Kept until the message goes through, so sending again never posts it twice.
  const attempt = useRef<{ text: string; id: string } | null>(null);
  const url = `/api/records?type=support&id=${id}`;

  const load = async () => {
    try {
      const d = await api.get<{ thread: Thread; messages: Message[] }>(url);
      if (!alive.current) return;
      setThread(d.thread);
      setMessages(d.messages);
      const newest = Math.max(0, ...d.messages.filter((m) => m.sender === 'driver').map((m) => m.id));
      // A tab in the background has not been read by anyone.
      if (newest > d.thread.staff_read_id && document.visibilityState === 'visible') {
        await api.patch(url, { read_id: newest });
        onChanged();
      }
    } catch (e) {
      if (alive.current) setError(messageOf(e, 'Could not load this conversation'));
    }
  };

  useEffect(() => {
    alive.current = true;
    load();
    return () => {
      alive.current = false;
    };
  }, []);
  useSupportChanges(load);

  const newestId = messages.at(-1)?.id;
  useEffect(() => {
    end.current?.scrollIntoView?.({ block: 'nearest' });
  }, [newestId]);

  const run = async (work: () => Promise<unknown>, fallback: string) => {
    setBusy(true);
    setError('');
    try {
      await work();
      await load();
      onChanged();
    } catch (e) {
      if (alive.current) setError(messageOf(e, fallback));
    }
    if (alive.current) setBusy(false);
  };

  const send = (e?: FormEvent) => {
    e?.preventDefault();
    const body = text.trim();
    if (!body || busy) return;
    if (attempt.current?.text !== body) attempt.current = { text: body, id: crypto.randomUUID() };
    run(async () => {
      await api.post(url, { body, client_id: attempt.current!.id });
      attempt.current = null;
      setText('');
    }, 'Could not send');
  };

  if (!thread) {
    return (
      <div className="card p-4">
        <FetchError message={error} onDismiss={() => setError('')} />
        {!error && <p className="text-gray-500">Loading...</p>}
      </div>
    );
  }

  const resolved = thread.status === 'resolved';
  return (
    <section className="card flex h-[36rem] flex-col lg:h-[calc(100vh-13rem)]" aria-label={title(thread)}>
      <header className="flex flex-wrap items-start justify-between gap-3 border-b border-gray-200 p-4">
        <div className="min-w-0">
          <h3 className="font-semibold">{title(thread)}</h3>
          <p className="text-sm text-gray-600">
            {thread.driver ? (
              <Link to={`/drivers/${thread.driver.id}`} className="text-blue-600 hover:underline">
                {driverName(thread)}
              </Link>
            ) : (
              'Driver'
            )}
            {thread.driver?.phone && ` · ${thread.driver.phone}`}
            {thread.category && ` · ${CATEGORIES[thread.category] ?? thread.category}`}
          </p>
        </div>
        <button
          type="button"
          disabled={busy}
          onClick={() =>
            run(() => api.patch(url, { status: resolved ? 'open' : 'resolved' }), 'Could not update this conversation')
          }
          className="rounded border border-gray-300 px-2.5 py-1 text-sm hover:bg-gray-50 disabled:opacity-50"
        >
          {resolved ? 'Open again' : 'Mark resolved'}
        </button>
      </header>

      <div className="flex-1 space-y-3 overflow-y-auto p-4">
        {messages.map((m) => (
          <div key={m.id} className={`flex flex-col ${m.sender === 'staff' ? 'items-end' : 'items-start'}`}>
            <p
              className={`max-w-[80%] whitespace-pre-wrap break-words rounded-lg px-3 py-2 text-sm ${
                m.sender === 'staff' ? 'bg-gray-900 text-white' : 'bg-gray-100 text-gray-900'
              }`}
            >
              {m.body}
            </p>
            <span className="mt-0.5 text-xs text-gray-500">
              {m.sender === 'staff' ? 'Opek team' : driverName(thread)} · {when(m.created_at)}
            </span>
          </div>
        ))}
        <div ref={end} />
      </div>

      <form onSubmit={send} className="border-t border-gray-200 p-4">
        <FetchError message={error} onDismiss={() => setError('')} />
        <div className="flex items-end gap-2">
          <textarea
            aria-label="Reply"
            rows={2}
            maxLength={4000}
            value={text}
            onChange={(e) => setText(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent.isComposing) {
                e.preventDefault();
                send();
              }
            }}
            placeholder="Write a reply. Enter sends, Shift+Enter starts a new line."
            className="flex-1 resize-none"
          />
          <button
            type="submit"
            disabled={busy || !text.trim()}
            className="rounded-md bg-gray-900 px-4 py-2 text-sm text-white hover:bg-gray-700 disabled:opacity-50"
          >
            Send
          </button>
        </div>
      </form>
    </section>
  );
}
