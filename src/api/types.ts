import type { Request } from 'express';

import type { Ctx } from '../platform/context.js';
import type { Logger } from '../platform/logger.js';

export type AuthInfo = {
  clientId: number;
  apiKeyId: string;
  scopes: string[];
  environment: 'sandbox' | 'live';
};

declare global {
  // Express's Request type can only be extended through interface merging.
  // eslint-disable-next-line @typescript-eslint/no-namespace
  namespace Express {
    // eslint-disable-next-line @typescript-eslint/consistent-type-definitions
    interface Request {
      requestId: string;
      receivedAt: Date;
      log: Logger;
      auth?: AuthInfo;
      valid: { body?: unknown; query?: unknown; params?: unknown };
    }
  }
}

// The service context for an authenticated request.
export function ctxOf(req: Request): Ctx {
  if (!req.auth) {
    throw new Error('ctxOf called on an unauthenticated request');
  }
  return {
    clientId: req.auth.clientId,
    actor: { type: 'api_key', id: req.auth.apiKeyId },
    requestId: req.requestId,
    log: req.log,
    idempotencyKey: req.method === 'POST' ? req.get('Idempotency-Key') : undefined,
  };
}
