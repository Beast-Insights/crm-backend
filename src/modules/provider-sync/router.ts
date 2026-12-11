import express, { Router } from 'express';

import type { Db } from '../../platform/db.js';
import { receiveNmiWebhook } from './service.js';

// NMI webhooks: POST /v1/webhooks/nmi/{client id}/{token}. No API key: the random token in
// the URL finds the NMI account, and NMI's signature proves the message. Mounted before
// body parsing and auth (the signature is over the raw body). Not in the public API docs.
// Answers 200 unless the URL or signature is wrong, so NMI doesn't resend what we have.
export function webhooksRouter(deps: { db: Db; env?: NodeJS.ProcessEnv }): Router {
  const router = Router();
  router.post(
    '/v1/webhooks/nmi/:clientId/:token',
    express.raw({ type: () => true, limit: '1mb' }),
    async (req, res) => {
      const { clientId, token } = req.params;
      const headers = Object.fromEntries(
        Object.entries(req.headers).map(([name, value]) => [
          name,
          Array.isArray(value) ? value.join(', ') : (value ?? ''),
        ]),
      );
      const outcome = await receiveNmiWebhook(deps, {
        clientId: /^\d{1,15}$/.test(clientId) ? Number(clientId) : null,
        token,
        rawBody: Buffer.isBuffer(req.body) ? req.body : Buffer.alloc(0),
        signatureHeader: req.get('webhook-signature'),
        headers,
        remoteIp: req.ip,
        requestId: req.requestId,
        log: req.log,
      });
      const status =
        outcome.kind === 'unknown_account' ? 404 : outcome.kind === 'bad_signature' ? 401 : 200;
      res.status(status).json({ received: status === 200, outcome: outcome.kind });
    },
  );
  return router;
}
