import { setTimeout as sleep } from 'node:timers/promises';

import { createVgs } from '../adapters/vgs/vgs.js';
import { loadConfig } from '../platform/config.js';
import { createDb } from '../platform/db.js';
import { createLogger } from '../platform/logger.js';
import { workerJobs } from './job-list.js';

const config = loadConfig();
const log = createLogger(config.LOG_LEVEL).child({ process: 'worker' });
// rebills charge saved cards through the VGS outbound proxy; without VGS they don't run
const vgs = config.VGS_VAULT_ID ? createVgs(config) : undefined;
// every job and how often it runs: src/worker/job-list.ts
const JOBS = workerJobs(vgs);
if (!vgs) {
  log.warn('VGS is not configured: rebills are off');
}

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
