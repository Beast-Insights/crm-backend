import { pino } from 'pino';

import { redact } from './redact.js';

export type Logger = pino.Logger;

// App logs (stdout → Application Insights). Every object passed to the logger goes
// through the same redaction as the database logs.
export function createLogger(level: string): Logger {
  return pino({
    level,
    base: undefined,
    formatters: {
      log: (object) => redact(object) as Record<string, unknown>,
    },
  });
}
