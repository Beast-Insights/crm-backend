import express, { Router } from 'express';

import { requireScope } from '../../api/middleware/auth.js';
import { validate } from '../../api/middleware/validate.js';
import { registry } from '../../api/openapi.js';
import { ctxOf } from '../../api/types.js';
import type { Db } from '../../platform/db.js';
import {
  ListSettlementBatchesQuery,
  SettlementBatchDetailResponse,
  SettlementBatchIdParams,
  SettlementBatchListResponse,
} from './schemas.js';
import { getSettlementBatch, listSettlementBatches, receiveNmiWebhook } from './service.js';

registry.registerPath({
  method: 'get',
  path: '/v1/settlement-batches',
  summary: "List NMI's settlement batches, newest first, each checked against our payments",
  tags: ['Settlements'],
  request: { query: ListSettlementBatchesQuery },
  responses: {
    200: {
      description: 'Settlement batches',
      content: { 'application/json': { schema: SettlementBatchListResponse } },
    },
  },
});

registry.registerPath({
  method: 'get',
  path: '/v1/settlement-batches/{id}',
  summary: 'One settlement batch, with each payment NMI settled in it',
  tags: ['Settlements'],
  request: { params: SettlementBatchIdParams },
  responses: {
    200: {
      description: 'The batch and its payments',
      content: { 'application/json': { schema: SettlementBatchDetailResponse } },
    },
  },
});

export function settlementsRouter(db: Db): Router {
  const router = Router();
  router.get(
    '/v1/settlement-batches',
    requireScope('settlements:read'),
    validate({ query: ListSettlementBatchesQuery }),
    async (req, res) => {
      const batches = await listSettlementBatches(
        db,
        ctxOf(req),
        req.valid.query as ListSettlementBatchesQuery,
      );
      res.json({ object: 'list', data: batches });
    },
  );
  router.get(
    '/v1/settlement-batches/:id',
    requireScope('settlements:read'),
    validate({ params: SettlementBatchIdParams }),
    async (req, res) => {
      const { id } = req.valid.params as { id: string };
      res.json(await getSettlementBatch(db, ctxOf(req), id));
    },
  );
  return router;
}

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
