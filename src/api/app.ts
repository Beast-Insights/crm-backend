import express, { type Express } from 'express';

import { notesRouter } from '../modules/notes/router.js';
import type { Db } from '../platform/db.js';
import type { Logger } from '../platform/logger.js';
import { apiKeyAuth } from './middleware/auth.js';
import { errorHandler, notFoundRoute } from './middleware/errors.js';
import { idempotency } from './middleware/idempotency.js';
import { requestId } from './middleware/request-id.js';
import { requestLog } from './middleware/request-log.js';

export type AppDeps = { db: Db; logger: Logger };

// Middleware order matters (docs/ARCHITECTURE.md):
// request id → request log → body parsing → auth → idempotency → module routers → errors
export function createApp({ db, logger }: AppDeps): Express {
  const app = express();
  app.disable('x-powered-by');
  app.set('trust proxy', true);

  app.get('/health', (_req, res) => {
    res.json({ status: 'ok' });
  });

  app.use(requestId(logger));
  app.use(requestLog(db));
  app.use(express.json({ limit: '1mb' }));
  app.use(apiKeyAuth(db));
  app.use(idempotency(db));

  app.use(notesRouter(db));

  app.use(notFoundRoute);
  app.use(errorHandler);
  return app;
}
