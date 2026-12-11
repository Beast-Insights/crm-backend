import { createVgs } from '../adapters/vgs/vgs.js';
import { loadConfig } from '../platform/config.js';
import { createDb } from '../platform/db.js';
import { createLogger } from '../platform/logger.js';
import { createApp } from './app.js';

const config = loadConfig();
const logger = createLogger(config.LOG_LEVEL);
const db = createDb(config.DATABASE_URL, config.DATABASE_POOL_MAX, (error) => {
  logger.warn({ err: error }, 'idle database connection dropped');
});
// card payments need VGS; without VGS_VAULT_ID the API still serves everything else
const vgs = config.VGS_VAULT_ID ? createVgs(config) : undefined;
if (!vgs) {
  logger.warn('VGS is not configured: card payments are off');
}
const app = createApp({ db, logger, vgs });

// Express 5 passes a listen error (e.g. port in use) to this callback instead of throwing
const server = app.listen(config.PORT, (error?: Error) => {
  if (error) {
    logger.fatal({ err: error, port: config.PORT }, 'api could not start');
    process.exit(1);
  }
  logger.info({ port: config.PORT, env: config.APP_ENV }, 'api listening');
});

function shutdown(): void {
  logger.info('shutting down');
  server.close(() => {
    void db.destroy();
  });
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);
