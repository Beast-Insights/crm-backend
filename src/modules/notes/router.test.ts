import request from 'supertest';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

import { adminDb, appDb, createApiKey, createClient } from '../../../test/setup/factories.js';
import { createApp } from '../../api/app.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { createLogger } from '../../platform/logger.js';
import { fromPublicId, toPublicId } from '../../platform/public-id.js';

describe('notes API', () => {
  let app: ReturnType<typeof createApp>;
  let db: Db;
  let admin: Db;
  let key: string;
  let otherKey: string;
  const customerId = toPublicId('customer', uuidv7());

  beforeAll(async () => {
    db = appDb();
    admin = adminDb();
    app = createApp({ db, logger: createLogger('silent') });
    key = await createApiKey(admin, await createClient(admin));
    otherKey = await createApiKey(admin, await createClient(admin));
  });
  afterAll(async () => {
    await db.destroy();
    await admin.destroy();
  });

  const post = (body: unknown, idemKey = uuidv7(), apiKey = key) =>
    request(app)
      .post('/v1/notes')
      .set('Authorization', `Bearer ${apiKey}`)
      .set('Idempotency-Key', idemKey)
      .send(body as object);

  it('rejects a call without an API key, and still logs it', async () => {
    const res = await request(app).get('/v1/notes');
    expect(res.status).toBe(401);
    expect(res.body.error.code).toBe('UNAUTHENTICATED');
    await expect
      .poll(async () => {
        const row = await admin
          .selectFrom('platform.api_requests')
          .select(['response_code', 'client_id'])
          .where('request_id', '=', res.headers['request-id'] as string)
          .executeTakeFirst();
        return row;
      })
      .toEqual({ response_code: 401, client_id: null });
  });

  it('adds a note and writes its event', async () => {
    const res = await post({
      entity_type: 'customer',
      entity_id: customerId,
      body: 'Called about refund',
    });
    expect(res.status).toBe(201);
    expect(res.body).toMatchObject({ object: 'note', body: 'Called about refund' });
    const event = await admin
      .selectFrom('platform.events')
      .select(['event_type', 'request_id'])
      .where('entity_id', '=', fromPublicId('note', res.body.id as string) ?? '')
      .executeTakeFirst();
    expect(event).toEqual({ event_type: 'note.added', request_id: res.headers['request-id'] });
  });

  it('replays the first result for the same Idempotency-Key and body', async () => {
    const idem = uuidv7();
    const body = { entity_type: 'customer', entity_id: customerId, body: 'once' };
    const first = await post(body, idem);
    const second = await post(body, idem);
    expect(second.status).toBe(201);
    expect(second.headers['idempotent-replayed']).toBe('true');
    expect(second.body.id).toBe(first.body.id);
  });

  it('rejects the same Idempotency-Key with a different body', async () => {
    const idem = uuidv7();
    await post({ entity_type: 'customer', entity_id: customerId, body: 'a' }, idem);
    const res = await post({ entity_type: 'customer', entity_id: customerId, body: 'b' }, idem);
    expect(res.status).toBe(409);
    expect(res.body.error.code).toBe('IDEMPOTENCY_CONFLICT');
  });

  it('rejects unknown fields and bad values', async () => {
    const res = await post({ entity_type: 'customer', entity_id: 'nope', body: 'x', extra: 1 });
    expect(res.status).toBe(400);
    expect(res.body.error.code).toBe('VALIDATION_FAILED');
  });

  it("lists only the caller's own notes", async () => {
    await post(
      { entity_type: 'customer', entity_id: customerId, body: 'other client' },
      uuidv7(),
      otherKey,
    );
    const res = await request(app)
      .get('/v1/notes')
      .query({ entity_type: 'customer', entity_id: customerId })
      .set('Authorization', `Bearer ${key}`);
    expect(res.status).toBe(200);
    expect(res.body.data.length).toBeGreaterThan(0);
    expect(res.body.data.every((n: { body: string }) => n.body !== 'other client')).toBe(true);
  });

  it('logs the full request and response, with secrets redacted', async () => {
    const res = await post({
      entity_type: 'order',
      entity_id: toPublicId('order', uuidv7()),
      body: 'logged note',
    });
    await expect
      .poll(async () => {
        const row = await admin
          .selectFrom('platform.api_requests')
          .select(['request_body', 'response_body', 'request_headers'])
          .where('request_id', '=', res.headers['request-id'] as string)
          .executeTakeFirst();
        return (
          row && {
            body: (row.request_body as { body: string }).body,
            responseId: (row.response_body as { id: string }).id,
            auth: (row.request_headers as { authorization: string }).authorization,
          }
        );
      })
      .toEqual({ body: 'logged note', responseId: res.body.id, auth: '[REDACTED]' });
  });
});
