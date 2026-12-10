import { sql } from 'kysely';

import type { Db } from '../../platform/db.js';
import type { Logger } from '../../platform/logger.js';

// Every monthly-partitioned table. A new partitioned table must be added here.
export const PARTITIONED_TABLES = [
  'platform.events',
  'platform.api_requests',
  'platform.outbound_requests',
  'platform.inbound_messages',
  'platform.webhook_delivery_attempts',
] as const;

// Keeps the current month + 3 ahead created (replaces pg_partman, which Azure doesn't allow).
export async function ensurePartitions(db: Db, log: Logger, monthsAhead = 3): Promise<void> {
  for (const table of PARTITIONED_TABLES) {
    const { rows } = await sql<{ created: number }>`
      SELECT platform.create_monthly_partitions(${table}::regclass, ${monthsAhead}) AS created`.execute(
      db,
    );
    const created = rows[0]?.created ?? 0;
    if (created > 0) {
      log.info({ table, created }, 'created partitions');
    }
  }
}
