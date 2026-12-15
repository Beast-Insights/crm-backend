import express, { type Express } from 'express';

import type { Vgs } from '../adapters/vgs/vgs.js';
import { catalogRouter } from '../modules/catalog/router.js';
import { customersRouter } from '../modules/customers/router.js';
import { notesRouter } from '../modules/notes/router.js';
import { ordersRouter } from '../modules/orders/router.js';
import { settlementsRouter, webhooksRouter } from '../modules/provider-sync/router.js';
import { subscriptionsRouter } from '../modules/subscriptions/router.js';
import type { Db } from '../platform/db.js';
import { AppError } from '../platform/errors.js';
import type { Logger } from '../platform/logger.js';
import { docsRouter, jobsRouter, type JobsRunner } from './internal-router.js';
import { apiKeyAuth } from './middleware/auth.js';
import { errorHandler, notFoundRoute } from './middleware/errors.js';
import { idempotency } from './middleware/idempotency.js';
import { requestId } from './middleware/request-id.js';
import { requestLog } from './middleware/request-log.js';

// vgs: the card vault; left out where cards aren't charged (tests of other modules).
// openapiYaml: serves /docs and /openapi.yaml when given. jobs: /internal/jobs/run, for hosts
// without a long-running worker (Vercel).
export type AppDeps = {
  db: Db;
  logger: Logger;
  vgs?: Vgs;
  openapiYaml?: string;
  jobs?: JobsRunner;
};

const notConfigured = (): never => {
  throw new AppError(
    'PAYMENTS_NOT_CONFIGURED',
    503,
    'Card payments are not configured on this server',
  );
};
const VGS_MISSING: Vgs = {
  get outbound(): never {
    return notConfigured();
  },
  cardDetails: () => Promise.resolve().then(notConfigured),
};

// Middleware order matters (docs/ARCHITECTURE.md):
// docs (no logging) → request id → request log → internal jobs (cron secret) → webhooks (own raw body, no API key) → body parsing → auth → idempotency → module routers → errors
export function createApp({ db, logger, vgs, openapiYaml, jobs }: AppDeps): Express {
  const app = express();
  app.disable('x-powered-by');
  app.set('trust proxy', true);

  app.get('/health', (_req, res) => {
    res.json({ status: 'ok' });
  });
  app.use(docsRouter(openapiYaml));

  app.use(requestId(logger));
  app.use(requestLog(db));
  app.use(jobsRouter(jobs));
  // before body parsing and auth: signed by NMI over the raw body, no API key
  app.use(webhooksRouter({ db }));
  app.use(express.json({ limit: '1mb' }));
  app.use(apiKeyAuth(db));
  app.use(idempotency(db));

  app.use(notesRouter(db));
  app.use(catalogRouter(db));
  app.use(customersRouter(db));
  app.use(settlementsRouter(db));
  app.use(subscriptionsRouter(db));
  app.use(ordersRouter({ db, vgs: vgs ?? VGS_MISSING }));

  app.use(notFoundRoute);
  app.use(errorHandler);
  return app;
}
