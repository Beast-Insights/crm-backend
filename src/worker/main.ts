import { setTimeout as sleep } from 'node:timers/promises';

import { loadConfig } from '../platform/config.js';
import { createDb } from '../platform/db.js';
import { createLogger } from '../platform/logger.js';
import { ensurePartitions } from './jobs/partitions.js';

const config = loadConfig();
const log = createLogger(config.LOG_LEVEL).child({ process: 'worker' });
const db = createDb(config.DATABASE_URL, config.DATABASE_POOL_MAX);

const state = { running: true };
process.on('SIGTERM', () => (state.running = false));
process.on('SIGINT', () => (state.running = false));

// The workflow runner (platform.workflow_runs) is added with the first module that needs it.
// For now the worker keeps partitions ahead, once an hour.
log.info('worker started');
while (state.running) {
  try {
    await ensurePartitions(db, log);
  } catch (error) {
    log.error({ err: error }, 'partition job failed');
  }
  await sleep(60 * 60 * 1000, undefined, { ref: false }).catch(() => undefined);
}
await db.destroy();
