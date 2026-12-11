import { setTimeout as sleep } from 'node:timers/promises';

import { loadConfig } from '../platform/config.js';
import { createDb, type Db } from '../platform/db.js';
import { createLogger, type Logger } from '../platform/logger.js';
import { CONSUMERS } from './consumers.js';
import { runConsumers } from './jobs/event-consumers.js';
import { cleanupIdempotencyKeys } from './jobs/idempotency-cleanup.js';
import { ensurePartitions } from './jobs/partitions.js';
import { checkPaymentStatusesForAllClients } from './jobs/payment-status.js';
import { syncProvidersForAllClients } from './jobs/provider-sync.js';

type Job = { name: string; everyMs: number; run: (db: Db, log: Logger) => Promise<void> };

// Every background job, and how often it runs. A new job is added here.
const JOBS: Job[] = [
  { name: 'event-consumers', everyMs: 2_000, run: (db, log) => runConsumers(db, log, CONSUMERS) },
  {
    name: 'partitions',
    everyMs: 60 * 60_000,
    run: async (db, log) => {
      await ensurePartitions(db, log);
    },
  },
  // payments with no answer yet: ask NMI (M6, docs/PAYMENTS.md)
  {
    name: 'payment-status',
    everyMs: 60_000,
    run: (db, log) => checkPaymentStatusesForAllClients(db, log),
  },
  {
    name: 'provider-sync',
    everyMs: 5 * 60_000,
    run: (db, log) => syncProvidersForAllClients(db, log),
  },
  { name: 'idempotency-cleanup', everyMs: 60 * 60_000, run: cleanupIdempotencyKeys },
];

const config = loadConfig();
const log = createLogger(config.LOG_LEVEL).child({ process: 'worker' });
const db = createDb(config.DATABASE_URL, config.DATABASE_POOL_MAX, (error) => {
  log.warn({ err: error }, 'idle database connection dropped');
});

const state = { running: true };
process.on('SIGTERM', () => (state.running = false));
process.on('SIGINT', () => (state.running = false));

const nextRunAt = new Map(JOBS.map((job) => [job.name, 0]));

log.info({ jobs: JOBS.map((job) => job.name) }, 'worker started');
while (state.running) {
  for (const job of JOBS) {
    if (Date.now() < (nextRunAt.get(job.name) ?? 0)) {
      continue;
    }
    try {
      await job.run(db, log.child({ job: job.name }));
    } catch (error) {
      log.error({ err: error, job: job.name }, 'job failed');
    }
    nextRunAt.set(job.name, Date.now() + job.everyMs);
  }
  // a ref'd timer: it is what keeps the process alive while every job is idle
  await sleep(500).catch(() => undefined);
}
await db.destroy();
log.info('worker stopped');
