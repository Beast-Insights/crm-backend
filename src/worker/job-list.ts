import type { Vgs } from '../adapters/vgs/vgs.js';
import type { Db } from '../platform/db.js';
import type { Logger } from '../platform/logger.js';
import { CONSUMERS } from './consumers.js';
import { runConsumers } from './jobs/event-consumers.js';
import { cleanupIdempotencyKeys } from './jobs/idempotency-cleanup.js';
import { ensurePartitions } from './jobs/partitions.js';
import { checkPaymentStatusesForAllClients } from './jobs/payment-status.js';
import { syncProvidersForAllClients } from './jobs/provider-sync.js';
import { runRebillsForAllClients } from './jobs/rebills.js';

export type Job = { name: string; everyMs: number; run: (db: Db, log: Logger) => Promise<void> };

export type JobResult = { name: string; ok: boolean; ms: number };

// Every background job, and how often the long-running worker runs it. A new job is added here.
// The worker (src/worker/main.ts) loops over them; on Vercel, a cron call runs each once
// (src/api/internal-router.ts).
export function workerJobs(vgs: Vgs | undefined): Job[] {
  return [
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
    // due subscriptions billed (M7): moves money. Rebills charge saved cards through the VGS
    // outbound proxy; without VGS they don't run
    ...(vgs
      ? [
          {
            name: 'rebills',
            everyMs: 60_000,
            run: (db: Db, log: Logger) => runRebillsForAllClients(db, vgs, log),
          },
        ]
      : []),
  ];
}

// Runs every job once, in order. A failed job is logged and the next one still runs.
export async function runJobsOnce(db: Db, log: Logger, jobs: Job[]): Promise<JobResult[]> {
  const results: JobResult[] = [];
  for (const job of jobs) {
    const started = Date.now();
    try {
      await job.run(db, log.child({ job: job.name }));
      results.push({ name: job.name, ok: true, ms: Date.now() - started });
    } catch (error) {
      log.error({ err: error, job: job.name }, 'job failed');
      results.push({ name: job.name, ok: false, ms: Date.now() - started });
    }
  }
  return results;
}
