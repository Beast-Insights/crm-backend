import { afterAll, describe, expect, it } from 'vitest';

import { appDb } from '../../test/setup/factories.js';
import { createLogger } from '../platform/logger.js';
import { type Job, runJobsOnce } from './job-list.js';

const db = appDb();
const logger = createLogger('silent');

afterAll(async () => {
  await db.destroy();
});

describe('runJobsOnce', () => {
  it('runs every job in order and keeps going after one fails', async () => {
    const order: string[] = [];
    const jobs: Job[] = [
      { name: 'first', everyMs: 1, run: () => Promise.resolve(void order.push('first')) },
      { name: 'broken', everyMs: 1, run: () => Promise.reject(new Error('boom')) },
      { name: 'last', everyMs: 1, run: () => Promise.resolve(void order.push('last')) },
    ];
    const results = await runJobsOnce(db, logger, jobs);
    expect(order).toEqual(['first', 'last']);
    expect(results.map((r) => [r.name, r.ok])).toEqual([
      ['first', true],
      ['broken', false],
      ['last', true],
    ]);
  });
});
