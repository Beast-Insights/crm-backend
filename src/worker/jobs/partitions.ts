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
  'platform.postback_attempts',
  'platform.import_records',
  'platform.signals',
  'provider.provider_record_actions',
] as const;

// Creating a partition needs a strong lock on the parent table. While it waits, every new
// insert into that table queues behind it, so it waits at most 3 s and otherwise tries again
// on the next run (months are created 3 ahead, so a skipped run never matters).
const LOCK_TIMEOUT = '3s';

// Keeps the current month + 3 ahead created (replaces pg_partman, which Azure doesn't allow).
// Returns the tables that were skipped because their lock was busy.
export async function ensurePartitions(db: Db, log: Logger, monthsAhead = 3): Promise<string[]> {
  const skipped: string[] = [];
  for (const table of PARTITIONED_TABLES) {
    try {
      const created = await db.transaction().execute(async (tx) => {
        await sql`SELECT set_config('lock_timeout', ${LOCK_TIMEOUT}, true)`.execute(tx);
        const { rows } = await sql<{ created: number }>`
          SELECT platform.create_monthly_partitions(${table}::regclass, ${monthsAhead}) AS created`.execute(
          tx,
        );
        return rows[0]?.created ?? 0;
      });
      if (created > 0) {
        log.info({ table, created }, 'created partitions');
      }
    } catch (error) {
      if ((error as { code?: string }).code !== '55P03') {
        throw error;
      }
      skipped.push(table);
      log.warn({ table }, 'partition lock busy, will try again next run');
    }
  }
  return skipped;
}
