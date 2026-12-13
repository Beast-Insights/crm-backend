import { Router } from 'express';

import { requireScope } from '../../api/middleware/auth.js';
import { validate } from '../../api/middleware/validate.js';
import { registry } from '../../api/openapi.js';
import { ctxOf } from '../../api/types.js';
import type { Db } from '../../platform/db.js';
import {
  CancelSubscriptionBody,
  ListSubscriptionsQuery,
  PauseSubscriptionBody,
  RestartSubscriptionBody,
  ResumeSubscriptionBody,
  SubscriptionIdParams,
  SubscriptionListResponse,
  SubscriptionResponse,
} from './schemas.js';
import {
  cancelSubscription,
  getSubscription,
  listSubscriptions,
  pauseSubscription,
  restartSubscription,
  resumeSubscription,
} from './service.js';

// The changes: POST /v1/subscriptions/{id}/<action>, each answering with the subscription
const CHANGES = [
  {
    action: 'cancel',
    summary: 'Cancel: no more rebills',
    body: CancelSubscriptionBody,
    run: cancelSubscription,
  },
  {
    action: 'pause',
    summary: 'Pause: no rebills until resumed (by a call, or at resume_at)',
    body: PauseSubscriptionBody,
    run: pauseSubscription,
  },
  {
    action: 'resume',
    summary: 'Resume a paused subscription',
    body: ResumeSubscriptionBody,
    run: resumeSubscription,
  },
  {
    action: 'restart',
    summary: 'Restart a cancelled or failed subscription',
    body: RestartSubscriptionBody,
    run: restartSubscription,
  },
] as const;

for (const change of CHANGES) {
  registry.registerPath({
    method: 'post',
    path: `/v1/subscriptions/{id}/${change.action}`,
    summary: change.summary,
    tags: ['Subscriptions'],
    request: {
      params: SubscriptionIdParams,
      body: { content: { 'application/json': { schema: change.body } } },
    },
    responses: {
      200: {
        description: 'The subscription after the change',
        content: { 'application/json': { schema: SubscriptionResponse } },
      },
    },
  });
}

registry.registerPath({
  method: 'get',
  path: '/v1/subscriptions',
  summary: 'Subscriptions, newest first',
  tags: ['Subscriptions'],
  request: { query: ListSubscriptionsQuery },
  responses: {
    200: {
      description: 'Subscriptions',
      content: { 'application/json': { schema: SubscriptionListResponse } },
    },
  },
});

registry.registerPath({
  method: 'get',
  path: '/v1/subscriptions/{id}',
  summary: 'One subscription with its billing plan',
  tags: ['Subscriptions'],
  request: { params: SubscriptionIdParams },
  responses: {
    200: {
      description: 'The subscription',
      content: { 'application/json': { schema: SubscriptionResponse } },
    },
  },
});

export function subscriptionsRouter(db: Db): Router {
  const router = Router();

  router.get(
    '/v1/subscriptions',
    requireScope('subscriptions:read'),
    validate({ query: ListSubscriptionsQuery }),
    async (req, res) => {
      const query = req.valid.query as ListSubscriptionsQuery;
      res.json({ object: 'list', data: await listSubscriptions(db, ctxOf(req), query) });
    },
  );

  router.get(
    '/v1/subscriptions/:id',
    requireScope('subscriptions:read'),
    validate({ params: SubscriptionIdParams }),
    async (req, res) => {
      const { id } = req.valid.params as { id: string };
      res.json(await getSubscription(db, ctxOf(req), id));
    },
  );

  for (const change of CHANGES) {
    router.post(
      `/v1/subscriptions/:id/${change.action}`,
      requireScope('subscriptions:write'),
      validate({ params: SubscriptionIdParams, body: change.body }),
      async (req, res) => {
        const { id } = req.valid.params as { id: string };
        // each body was validated by its own schema just above
        const body = req.valid.body as never;
        res.json(await change.run(db, ctxOf(req), id, body));
      },
    );
  }

  return router;
}
