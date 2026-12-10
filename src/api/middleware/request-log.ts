import type { Request, RequestHandler, Response } from 'express';

import { type Db, withClient } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { redact } from '../../platform/redact.js';

type LoggedResponse = Response & { loggedBody?: unknown };

// Logs every call to platform.api_requests with every parameter, redacted
// (SCHEMA-V4-CHANGES §8). Registered before auth, so rejected calls are logged too.
export function requestLog(db: Db): RequestHandler {
  return (req, res, next) => {
    const logged = res as LoggedResponse;
    const originalJson = res.json.bind(res);
    res.json = (body: unknown) => {
      logged.loggedBody = body;
      return originalJson(body);
    };

    res.on('finish', () => {
      const clientId = req.auth?.clientId ?? null;
      const row = {
        client_id: clientId,
        id: uuidv7(),
        received_at: req.receivedAt,
        request_id: req.requestId,
        api_key_id: req.auth?.apiKeyId ?? null,
        user_id: null,
        method: req.method,
        path: req.path,
        route: routeOf(req),
        api_version: req.get('Beast-Version') ?? null,
        ip: req.ip ?? null,
        idempotency_key: req.get('Idempotency-Key') ?? null,
        query: JSON.stringify(redact(req.query)),
        request_headers: JSON.stringify(redact(req.headers)),
        request_body: req.body === undefined ? null : JSON.stringify(redact(req.body)),
        response_code: res.statusCode,
        response_headers: JSON.stringify(redact(res.getHeaders())),
        response_body:
          logged.loggedBody === undefined ? null : JSON.stringify(redact(logged.loggedBody)),
        error_code: res.statusCode >= 400 ? errorCodeOf(logged.loggedBody) : null,
        latency_ms: Date.now() - req.receivedAt.getTime(),
      };
      const write =
        clientId === null
          ? db.insertInto('platform.api_requests').values(row).execute()
          : withClient(db, clientId, (tx) =>
              tx.insertInto('platform.api_requests').values(row).execute(),
            );
      write.catch((error: unknown) => {
        req.log.error({ err: error }, 'failed to write api request log');
      });
    });
    next();
  };
}

function routeOf(req: Request): string | null {
  const path = (req.route as { path?: unknown } | undefined)?.path;
  return typeof path === 'string' ? `${req.baseUrl}${path}` : null;
}

function errorCodeOf(body: unknown): string | null {
  if (body !== null && typeof body === 'object' && 'error' in body) {
    const error = (body as { error?: { code?: unknown } }).error;
    return typeof error?.code === 'string' ? error.code : null;
  }
  return null;
}
