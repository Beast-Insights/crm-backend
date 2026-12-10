import { sql } from 'kysely';

import { type Db, withClient } from '../../platform/db.js';
import type { Logger } from '../../platform/logger.js';
import { activeClientIds } from '../clients.js';

// Idempotency keys are kept 7 days (SCHEMA-SPEC §11), then deleted: one of the few
// listed delete exceptions, and only the worker role may do it.
export async function cleanupIdempotencyKeys(db: Db, log: Logger, keepDays = 7): Promise<void> {
  for (const clientId of await activeClientIds(db)) {
    const result = await withClient(db, clientId, (tx) =>
      tx
        .deleteFrom('platform.idempotency_keys')
        .where('created_at', '<', sql<Date>`now() - make_interval(days => ${keepDays})`)
        .executeTakeFirst(),
    );
    const deleted = Number(result.numDeletedRows);
    if (deleted > 0) {
      log.info({ clientId, deleted }, 'deleted old idempotency keys');
    }
  }
}
