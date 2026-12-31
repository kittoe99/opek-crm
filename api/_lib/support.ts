import type { VercelRequest, VercelResponse } from '@vercel/node';
import { withAdminAuth, parseBody } from './handler.js';
import { getUserClient } from './supabaseAdmin.js';

interface DbError {
  code?: string;
  message: string;
}

const THREAD = '*, driver:drivers(id, full_name, email, phone, status)';

function sendDbError(res: VercelResponse, error: DbError) {
  // Table or function missing: the migration has not been applied.
  if (error.code === 'PGRST202' || error.code === 'PGRST205') {
    res.status(503).json({ error: 'Support needs a database update (driver_support) before it can be used.' });
    return;
  }
  // P0001 is a reason written by our own database functions.
  const status = error.code === '42501' ? 403 : error.code === 'P0001' ? 400 : 500;
  res.status(status).json({ error: error.message });
}

const isUnread = (t: { last_driver_message_id: number; staff_read_id: number }) =>
  t.last_driver_message_id > t.staff_read_id;

/** Served by api/records.ts: Vercel's Hobby plan allows only 12 functions, and all are used. */
export async function handleSupport(req: VercelRequest, res: VercelResponse) {
  await withAdminAuth(req, res, async (req, res, user) => {
    // Always the admin's own login: the database checks who is asking.
    const db = getUserClient(user.accessToken);
    const id = typeof req.query.id === 'string' ? req.query.id : undefined;

    if (req.method === 'GET' && id) {
      const [thread, messages] = await Promise.all([
        db.from('support_threads').select(THREAD).eq('id', id).maybeSingle(),
        db.from('support_messages').select('*').eq('thread_id', id).order('id', { ascending: false }).limit(300),
      ]);
      const error = thread.error ?? messages.error;
      if (error) return sendDbError(res, error);
      if (!thread.data) {
        res.status(404).json({ error: 'Conversation not found' });
        return;
      }
      res.status(200).json({ thread: thread.data, messages: (messages.data ?? []).reverse() });
      return;
    }

    if (req.method === 'GET') {
      const countOnly = req.query.count === '1';
      const { data, error } = await db
        .from('support_threads')
        .select(countOnly ? 'last_driver_message_id, staff_read_id' : THREAD)
        .order('last_message_at', { ascending: false })
        .limit(500);
      if (error) return sendDbError(res, error);
      const items = (data ?? []) as unknown as Array<{ last_driver_message_id: number; staff_read_id: number }>;
      const unread = items.filter(isUnread).length;
      res.status(200).json(countOnly ? { unread } : { items, unread });
      return;
    }

    if (!id) {
      res.status(400).json({ error: 'id is required' });
      return;
    }

    if (req.method === 'POST') {
      const body = parseBody<{ body?: string; client_id?: string }>(req);
      const { data, error } = await db.rpc('staff_send_support_message', {
        p_thread_id: id,
        p_body: body.body ?? '',
        p_client_id: body.client_id ?? null,
      });
      if (error) return sendDbError(res, error);
      res.status(200).json({ message: data });
      return;
    }

    if (req.method === 'PATCH') {
      const body = parseBody<{ read_id?: number; status?: string }>(req);
      if (body.status === 'open' || body.status === 'resolved') {
        const { error } = await db.rpc('staff_set_support_status', { p_thread_id: id, p_status: body.status });
        if (error) return sendDbError(res, error);
      } else if (Number.isSafeInteger(body.read_id)) {
        const { error } = await db.rpc('staff_read_support', { p_thread_id: id, p_message_id: body.read_id });
        if (error) return sendDbError(res, error);
      } else {
        res.status(400).json({ error: 'Send read_id, or status open or resolved' });
        return;
      }
      res.status(200).json({ ok: true });
      return;
    }

    res.status(405).json({ error: 'Method not allowed' });
  });
}
