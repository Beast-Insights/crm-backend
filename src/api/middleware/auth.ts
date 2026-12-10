import { createHash } from 'node:crypto';

import type { RequestHandler } from 'express';
import { sql } from 'kysely';

import type { Db } from '../../platform/db.js';
import { AppError } from '../../platform/errors.js';

export function hashApiKey(key: string): string {
  return createHash('sha256').update(key).digest('hex');
}

// API key auth: "Authorization: Bearer sk_test_…". The key is looked up by its hash
// through platform.find_api_key (SECURITY DEFINER), because the client isn't known yet.
export function apiKeyAuth(db: Db): RequestHandler {
  return async (req, _res, next) => {
    const header = req.get('Authorization') ?? '';
    const match = /^Bearer (sk_(?:test|live)_[A-Za-z0-9]{20,})$/.exec(header);
    if (!match?.[1]) {
      throw new AppError('UNAUTHENTICATED', 401, 'A valid API key is required');
    }
    const { rows } = await sql<{
      client_id: number;
      api_key_id: string;
      scopes: string[];
      environment: 'sandbox' | 'live';
    }>`SELECT client_id, api_key_id, scopes, environment FROM platform.find_api_key(${hashApiKey(match[1])})`.execute(
      db,
    );
    const key = rows[0];
    if (!key) {
      throw new AppError('UNAUTHENTICATED', 401, 'A valid API key is required');
    }
    req.auth = {
      clientId: key.client_id,
      apiKeyId: key.api_key_id,
      scopes: key.scopes,
      environment: key.environment,
    };
    req.log = req.log.child({ clientId: key.client_id });
    next();
  };
}

export function requireScope(scope: string): RequestHandler {
  return (req, _res, next) => {
    if (!req.auth?.scopes.includes(scope)) {
      throw new AppError('FORBIDDEN', 403, `This API key needs the ${scope} scope`);
    }
    next();
  };
}
