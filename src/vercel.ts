import { readFileSync } from 'node:fs';

import { createVgs } from './adapters/vgs/vgs.js';
import { createApp } from './api/app.js';
import { loadConfig } from './platform/config.js';
import { createDb, type Db } from './platform/db.js';
import { createLogger } from './platform/logger.js';
import { runJobsOnce, workerJobs } from './worker/job-list.js';

// The API as one Vercel function (api/index.js exports it; docs/DEPLOY.md). It lives outside
// src/api because it wires the API and the worker's jobs together. Vercel has no
// long-running worker: Vercel Cron calls /internal/jobs/run, which runs every job once as the
// worker login. Keep DATABASE_POOL_MAX small (1–2): each function instance has its own pool.
const config = loadConfig();
const logger = createLogger(config.LOG_LEVEL);
const onDrop = (error: Error): void => {
  logger.warn({ err: error }, 'idle database connection dropped');
};
const db = createDb(config.DATABASE_URL, config.DATABASE_POOL_MAX, onDrop);
const vgs = config.VGS_VAULT_ID ? createVgs(config) : undefined;
if (!vgs) {
  logger.warn('VGS is not configured: card payments and rebills are off');
}

// the jobs' own pool, opened on the first cron call
let workerDb: Db | undefined;
const workerUrl = config.WORKER_DATABASE_URL;
const jobs =
  config.CRON_SECRET && workerUrl
    ? {
        secret: config.CRON_SECRET,
        run: () => {
          workerDb ??= createDb(workerUrl, 1, onDrop);
          return runJobsOnce(workerDb, logger.child({ process: 'cron' }), workerJobs(vgs));
        },
      }
    : undefined;

// openapi/ is shipped with the function (vercel.json includeFiles)
const openapiYaml = readFileSync('openapi/openapi.yaml', 'utf8');

export const app = createApp({ db, logger, vgs, openapiYaml, jobs });
