import { createHash } from 'node:crypto';

import type { RequestHandler, Response } from 'express';

import { type Db, withClient } from '../../platform/db.js';
import { AppError } from '../../platform/errors.js';

const STALE_LOCK_MS = 60_000;

// ORDERS-API A1: Idempotency-Key is required on every POST. The same key + same body
// returns the first result; the same key + a different body is 409.
// Money modules also move recovery_point to charge_sent and set current_transaction_id.
export function idempotency(db: Db): RequestHandler {
  return async (req, res, next) => {
    if (req.method !== 'POST') {
      next();
      return;
    }
    const auth = req.auth;
    const key = req.get('Idempotency-Key');
    if (!auth) {
      throw new Error('idempotency must run after auth');
    }
    if (!key || key.length > 255) {
      throw new AppError('IDEMPOTENCY_KEY_REQUIRED', 400, 'Send an Idempotency-Key header');
    }
    const requestHash = createHash('sha256')
      .update(`${req.method} ${req.path} ${JSON.stringify(req.body ?? null)}`)
      .digest('hex');

    const existing = await withClient(db, auth.clientId, async (tx) => {
      const inserted = await tx
        .insertInto('platform.idempotency_keys')
        .values({
          client_id: auth.clientId,
          idempotency_key: key,
          api_key_id: auth.apiKeyId,
          request_method: req.method,
          request_path: req.path,
          request_hash: requestHash,
          locked_at: new Date(),
        })
        .onConflict((oc) => oc.columns(['client_id', 'idempotency_key']).doNothing())
        .returning('idempotency_key')
        .executeTakeFirst();
      if (inserted) {
        return undefined;
      }
      // Take over a key whose first attempt failed or crashed before any charge was sent:
      // still 'started', and either unlocked (a 5xx released it) or locked for too long.
      const takenOver = await tx
        .updateTable('platform.idempotency_keys')
        .set({ locked_at: new Date() })
        .where('idempotency_key', '=', key)
        .where('request_hash', '=', requestHash)
        .where('recovery_point', '=', 'started')
        .where((eb) =>
          eb.or([
            eb('locked_at', 'is', null),
            eb('locked_at', '<', new Date(Date.now() - STALE_LOCK_MS)),
          ]),
        )
        .returning('idempotency_key')
        .executeTakeFirst();
      if (takenOver) {
        return undefined;
      }
      return tx
        .selectFrom('platform.idempotency_keys')
        .select(['request_hash', 'recovery_point', 'response_code', 'response_body'])
        .where('idempotency_key', '=', key)
        .executeTakeFirstOrThrow();
    });

    if (existing) {
      if (existing.request_hash !== requestHash) {
        throw new AppError(
          'IDEMPOTENCY_CONFLICT',
          409,
          'This Idempotency-Key was already used with a different request',
        );
      }
      // 'charge_sent' never re-runs: the charge result is unknown until it is resolved
      if (existing.recovery_point !== 'finished' || existing.response_code === null) {
        throw new AppError(
          'IDEMPOTENCY_IN_PROGRESS',
          409,
          'A request with this Idempotency-Key is still being processed',
        );
      }
      res.setHeader('Idempotent-Replayed', 'true');
      res.status(existing.response_code).json(existing.response_body);
      return;
    }

    const originalJson = res.json.bind(res) as Response['json'];
    res.json = (body: unknown) => {
      const finish =
        res.statusCode < 500
          ? withClient(db, auth.clientId, (tx) =>
              tx
                .updateTable('platform.idempotency_keys')
                .set({
                  recovery_point: 'finished',
                  response_code: res.statusCode,
                  response_body: JSON.stringify(body),
                  locked_at: null,
                })
                .where('idempotency_key', '=', key)
                .execute(),
            )
          : // a server error before any charge unlocks the key, so the client can retry it
            withClient(db, auth.clientId, (tx) =>
              tx
                .updateTable('platform.idempotency_keys')
                .set({ locked_at: null })
                .where('idempotency_key', '=', key)
                .where('recovery_point', '=', 'started')
                .execute(),
            );
      finish
        .catch((error: unknown) => {
          req.log.error({ err: error }, 'failed to finish idempotency key');
        })
        .finally(() => originalJson(body));
      return res;
    };
    next();
  };
}
