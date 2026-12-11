import request from 'supertest';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

import { adminDb, appDb, createApiKey } from '../../../test/setup/factories.js';
import {
  type FakeNmi,
  fakeVgs,
  type PaymentsClient,
  seedPaymentsClient,
  startFakeNmi,
} from '../../../test/setup/payments.js';
import { createApp } from '../../api/app.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { createLogger } from '../../platform/logger.js';
import { fromPublicId, toPublicId } from '../../platform/public-id.js';

type Entities = { customer: string; order: string; subscription: string; transaction: string };

// One paid order through the fake NMI gives a customer, an order and a sale; a subscription row
// is added for it by hand (nothing creates subscriptions yet). Public ids.
async function seedEntities(app: ReturnType<typeof createApp>, admin: Db, shop: PaymentsClient) {
  const res = await request(app)
    .post('/v1/orders')
    .set('Authorization', `Bearer ${shop.key}`)
    .set('Idempotency-Key', uuidv7())
    .send({
      campaign_id: shop.campaignId,
      currency: 'USD',
      items: [{ offer_id: shop.offerId, quantity: 1 }],
      customer: { email: `buyer+${uuidv7()}@example.com`, first_name: 'Test', last_name: 'Buyer' },
      billing_address: { line1: '1 Main St', city: 'Austin', postal_code: '78701', country: 'US' },
      payment: {
        type: 'card',
        card: {
          number: `tok_sandbox_${uuidv7().replace(/-/g, '')}`,
          exp_month: 10,
          exp_year: 2030,
          cvv: `tok_sandbox_cvv${uuidv7().replace(/-/g, '')}`,
        },
      },
      context: { ip: '198.51.100.20' },
    });
  expect(res.status).toBe(201);
  const order = res.body as {
    id: string;
    customer: { id: string };
    transactions: { id: string }[];
  };
  const orderId = fromPublicId('order', order.id) ?? '';
  const row = await admin
    .selectFrom('sales.orders as o')
    .innerJoin('sales.order_items as i', 'i.order_id', 'o.id')
    .innerJoin('sales.transactions as t', 't.order_id', 'o.id')
    .select([
      'o.customer_id',
      'o.campaign_id',
      'i.id as item_id',
      'i.offer_id',
      't.payment_method_id',
    ])
    .where('o.id', '=', orderId)
    .executeTakeFirstOrThrow();
  const subscriptionId = uuidv7();
  await admin
    .insertInto('sales.subscriptions')
    .values({
      client_id: shop.clientId,
      id: subscriptionId,
      customer_id: row.customer_id,
      campaign_id: row.campaign_id,
      offer_id: row.offer_id,
      origin_order_id: orderId,
      origin_order_item_id: row.item_id,
      payment_method_id: row.payment_method_id ?? '',
      currency: 'USD',
      offer_snapshot: JSON.stringify({}),
    })
    .execute();
  return {
    customer: order.customer.id,
    order: order.id,
    subscription: toPublicId('subscription', subscriptionId),
    transaction: order.transactions[0]?.id ?? '',
  };
}

describe('notes API', () => {
  let app: ReturnType<typeof createApp>;
  let db: Db;
  let admin: Db;
  let nmi: FakeNmi;
  let key: string;
  let otherKey: string;
  let customerId: string;
  let entities: Entities;
  let otherEntities: Entities;

  beforeAll(async () => {
    db = appDb();
    admin = adminDb();
    nmi = await startFakeNmi();
    app = createApp({ db, logger: createLogger('silent'), vgs: fakeVgs(nmi.url) });
    const shop = await seedPaymentsClient(admin, nmi.url);
    const otherShop = await seedPaymentsClient(admin, nmi.url);
    key = await createApiKey(admin, shop.clientId);
    otherKey = await createApiKey(admin, otherShop.clientId);
    entities = await seedEntities(app, admin, shop);
    otherEntities = await seedEntities(app, admin, otherShop);
    customerId = entities.customer;
  });
  afterAll(async () => {
    await nmi.close();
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

  const list = (entityType: string, entityId: string, apiKey = key) =>
    request(app)
      .get('/v1/notes')
      .query({ entity_type: entityType, entity_id: entityId })
      .set('Authorization', `Bearer ${apiKey}`);

  it.each(['customer', 'order', 'subscription', 'transaction'] as const)(
    'adds and lists a note on a %s',
    async (entityType) => {
      const created = await post({
        entity_type: entityType,
        entity_id: entities[entityType],
        body: `on the ${entityType}`,
      });
      expect(created.status).toBe(201);
      expect(created.body.entity_id).toBe(entities[entityType]);
      const res = await list(entityType, entities[entityType]);
      expect(res.status).toBe(200);
      expect(res.body.data.map((n: { id: string }) => n.id)).toContain(created.body.id);
    },
  );

  it.each([
    ['customer', 'CUSTOMER_NOT_FOUND'],
    ['order', 'ORDER_NOT_FOUND'],
    ['subscription', 'SUBSCRIPTION_NOT_FOUND'],
    ['transaction', 'TRANSACTION_NOT_FOUND'],
  ] as const)('refuses a note on a %s that does not exist', async (entityType, code) => {
    const entityId = toPublicId(entityType, uuidv7());
    const res = await post({ entity_type: entityType, entity_id: entityId, body: 'nowhere' });
    expect(res.status).toBe(404);
    expect(res.body.error).toMatchObject({ code, details: { field: 'entity_id' } });
    expect((await list(entityType, entityId)).status).toBe(404);
  });

  it("can't add or read notes on another client's records", async () => {
    for (const entityType of ['customer', 'order', 'subscription', 'transaction'] as const) {
      const res = await post({
        entity_type: entityType,
        entity_id: otherEntities[entityType],
        body: 'not mine',
      });
      expect(res.status).toBe(404);
      expect((await list(entityType, otherEntities[entityType])).status).toBe(404);
    }
    const stored = await admin
      .selectFrom('crm.notes')
      .select('id')
      .where('body', '=', 'not mine')
      .execute();
    expect(stored).toEqual([]);
  });

  it("lists only the caller's own notes", async () => {
    // the other client notes its own customer; ours shows none of it
    await post(
      { entity_type: 'customer', entity_id: otherEntities.customer, body: 'other client' },
      uuidv7(),
      otherKey,
    );
    const res = await list('customer', customerId);
    expect(res.status).toBe(200);
    expect(res.body.data.length).toBeGreaterThan(0);
    expect(res.body.data.every((n: { body: string }) => n.body !== 'other client')).toBe(true);
  });

  it('logs the full request and response, with secrets redacted', async () => {
    const res = await post({
      entity_type: 'order',
      entity_id: entities.order,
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
