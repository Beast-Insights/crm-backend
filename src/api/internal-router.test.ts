import request from 'supertest';
import { afterAll, describe, expect, it, vi } from 'vitest';

import { appDb } from '../../test/setup/factories.js';
import { createLogger } from '../platform/logger.js';
import { createApp } from './app.js';

const SECRET = 'a'.repeat(40);
const db = appDb();
const logger = createLogger('silent');

afterAll(async () => {
  await db.destroy();
});

describe('POST/GET /internal/jobs/run', () => {
  const run = vi.fn(() => Promise.resolve([{ name: 'partitions', ok: true, ms: 1 }]));
  const app = createApp({ db, logger, jobs: { secret: SECRET, run } });

  it('runs the jobs with the cron secret (GET, as Vercel Cron calls it)', async () => {
    run.mockClear();
    const res = await request(app)
      .get('/internal/jobs/run')
      .set('Authorization', `Bearer ${SECRET}`);
    expect(res.status).toBe(200);
    expect(res.body).toEqual({
      object: 'job_run',
      jobs: [{ name: 'partitions', ok: true, ms: 1 }],
    });
    expect(run).toHaveBeenCalledOnce();
  });

  it('runs them by hand with POST', async () => {
    run.mockClear();
    const res = await request(app)
      .post('/internal/jobs/run')
      .set('Authorization', `Bearer ${SECRET}`);
    expect(res.status).toBe(200);
    expect(run).toHaveBeenCalledOnce();
  });

  it('refuses a wrong or missing secret, and runs nothing', async () => {
    run.mockClear();
    const wrong = await request(app)
      .get('/internal/jobs/run')
      .set('Authorization', `Bearer ${'b'.repeat(40)}`);
    expect(wrong.status).toBe(401);
    expect((wrong.body as { error: { code: string } }).error.code).toBe('UNAUTHENTICATED');
    const missing = await request(app).get('/internal/jobs/run');
    expect(missing.status).toBe(401);
    // an API key is not the cron secret
    const apiKey = await request(app)
      .get('/internal/jobs/run')
      .set('Authorization', `Bearer sk_test_${'c'.repeat(48)}`);
    expect(apiKey.status).toBe(401);
    expect(run).not.toHaveBeenCalled();
  });

  it("doesn't exist without a secret", async () => {
    const res = await request(createApp({ db, logger }))
      .get('/internal/jobs/run')
      .set('Authorization', `Bearer ${SECRET}`);
    expect(res.status).toBe(401); // falls through to API key auth: not a valid key
    expect((res.body as { error: { code: string } }).error.code).toBe('UNAUTHENTICATED');
  });
});

describe('GET /docs and /openapi.yaml', () => {
  it('serves the docs page and the contract without an API key', async () => {
    const app = createApp({ db, logger, openapiYaml: 'openapi: 3.1.0\n' });
    const page = await request(app).get('/docs');
    expect(page.status).toBe(200);
    expect(page.text).toContain("url: '/openapi.yaml'");
    const spec = await request(app).get('/openapi.yaml');
    expect(spec.status).toBe(200);
    expect(spec.text).toBe('openapi: 3.1.0\n');
  });

  it("doesn't serve them when no contract is given", async () => {
    const res = await request(createApp({ db, logger })).get('/docs');
    expect(res.status).toBe(401);
  });
});
