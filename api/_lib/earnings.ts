import type { VercelRequest, VercelResponse } from '@vercel/node';
import { withAdminAuth, parseBody } from './handler.js';
import { getUserClient } from './supabaseAdmin.js';

interface DbError {
  code?: string;
  message: string;
}

function sendDbError(res: VercelResponse, error: DbError) {
  if (error.code === 'PGRST202') {
    res.status(503).json({
      error: 'The earnings page needs a database update (list_driver_earnings) before it can be used.',
    });
    return;
  }
  const notAdmin = error.code === '42501' || error.message.startsWith('Only CRM admins');
  res.status(notAdmin ? 403 : 500).json({ error: error.message });
}

/** Served by api/payments.ts: Vercel's Hobby plan allows only 12 functions, and all are used. */
export async function handleEarnings(req: VercelRequest, res: VercelResponse) {
  await withAdminAuth(req, res, async (req, res, user) => {
    // Always the admin's own login: the database checks who is asking.
    const db = getUserClient(user.accessToken);

    if (req.method === 'GET') {
      const { data, error } = await db.rpc('list_driver_earnings');
      if (error) return sendDbError(res, error);
      res.status(200).json({ items: data ?? [] });
      return;
    }

    if (req.method === 'PATCH') {
      const id = typeof req.query.id === 'string' ? req.query.id : undefined;
      if (!id) {
        res.status(400).json({ error: 'id is required' });
        return;
      }
      if (parseBody<{ action?: string }>(req).action !== 'approve') {
        res.status(400).json({ error: 'action must be approve' });
        return;
      }

      const { error } = await db.rpc('approve_driver_earnings', { p_earning_ids: [id] });
      if (error) return sendDbError(res, error);

      // The database function skips earnings that aren't pending without
      // saying so, so check what the earning looks like now.
      const { data, error: listError } = await db.rpc('list_driver_earnings');
      if (listError) return sendDbError(res, listError);
      const earning = (data as Array<{ id: string; status: string }>).find((e) => e.id === id);
      if (!earning) {
        res.status(404).json({ error: 'Earning not found' });
        return;
      }
      if (earning.status === 'pending' || earning.status === 'cancelled') {
        res.status(409).json({ error: `This earning was not approved. It is ${earning.status}.` });
        return;
      }
      res.status(200).json({ earning });
      return;
    }

    res.status(405).json({ error: 'Method not allowed' });
  });
}
