import { createHmac } from 'node:crypto';

import request from 'supertest';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';

import { adminDb, appDb } from '../../../test/setup/factories.js';
import {
  type FakeNmi,
  type FakeRecord,
  fakeVgs,
  type PaymentsClient,
  seedPaymentsClient,
  settleBatch,
  startFakeNmi,
} from '../../../test/setup/payments.js';
import { createApp } from '../../api/app.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { createLogger } from '../../platform/logger.js';
import { fromPublicId } from '../../platform/public-id.js';
import { verifyNmiSignature } from './service.js';

// NMI webhooks: signed messages that make us re-read one transaction from NMI and match it
// as the sync does. Never sends money.

type Txn = { id: string; type: string; status: string };
type Order = { id: string; status: string; transactions: Txn[] };

const KEY_ENV = 'TEST_NMI_WEBHOOK_KEY';
const KEY = 'ABCDEF0123456789ABCDEF0123456789';
const DECLINE = 'response=2&responsetext=DECLINE&response_code=200&transactionid=';

function sign(body: string, key = KEY, nonce = uuidv7()) {
  const s = createHmac('sha256', key).update(`${nonce}.${body}`).digest('hex');
  return `t=${nonce},s=${s}`;
}

describe('NMI webhooks', () => {
  let db: Db;
  let admin: Db;
  let nmi: FakeNmi;
  let app: ReturnType<typeof createApp>;
  let shop: PaymentsClient;
  let otherShop: PaymentsClient;
  const tokens = new Map<number, string>();

  beforeAll(async () => {
    process.env[KEY_ENV] = KEY;
    db = appDb();
    admin = adminDb();
    nmi = await startFakeNmi();
    app = createApp({ db, logger: createLogger('silent'), vgs: fakeVgs(nmi.url) });
    shop = await seedPaymentsClient(admin, nmi.url);
    otherShop = await seedPaymentsClient(admin, nmi.url);
    for (const client of [shop, otherShop]) {
      const token = uuidv7().replace(/-/g, '');
      tokens.set(client.clientId, token);
      await admin
        .updateTable('merchant.provider_accounts')
        .set({ webhook_token: token, webhook_secret_ref: `env:${KEY_ENV}` })
        .where('client_id', '=', client.clientId)
        .execute();
    }
  });
  afterAll(async () => {
    await nmi.close();
    await db.destroy();
    await admin.destroy();
  });
  beforeEach(() => {
    nmi.reset();
  });

  const url = (client = shop, token = tokens.get(client.clientId) ?? '') =>
    `/v1/webhooks/nmi/${String(client.clientId)}/${token}`;
  // posts a webhook and proves no money was sent
  const deliver = async (body: object, options: { path?: string; signature?: string } = {}) => {
    const raw = JSON.stringify(body);
    const sentBefore = nmi.calls.length;
    const res = await request(app)
      .post(options.path ?? url())
      .set('Content-Type', 'application/json')
      .set('Webhook-Signature', options.signature ?? sign(raw))
      .send(raw);
    expect(nmi.calls.length).toBe(sentBefore);
    return res;
  };
  const event = (transactionId: string, eventId = uuidv7()) => ({
    event_id: eventId,
    event_type: 'transaction.sale.success',
    event_body: { transaction_id: transactionId, condition: 'pendingsettlement' },
  });
  // a sale NMI approved but told us declined: the webhook's work is to fix it
  const wronglyDeclined = async () => {
    nmi.answer = (call) => `${DECLINE}${call.orderid ?? ''}x`;
    const res = await request(app)
      .post('/v1/orders')
      .set('Authorization', `Bearer ${shop.key}`)
      .set('Idempotency-Key', uuidv7())
      .send({
        campaign_id: shop.campaignId,
        currency: 'USD',
        items: [{ offer_id: shop.offerId, quantity: 1 }],
        customer: { email: `b+${uuidv7()}@example.com`, first_name: 'T', last_name: 'B' },
        billing_address: {
          line1: '1 Main St',
          city: 'Austin',
          postal_code: '78701',
          country: 'US',
        },
        payment: {
          type: 'card',
          card: {
            number: `tok_sandbox_${uuidv7().replace(/-/g, '')}`,
            exp_month: 10,
            exp_year: 2030,
            cvv: `tok_sandbox_cvv${uuidv7().replace(/-/g, '')}`,
          },
        },
      });
    nmi.reset();
    const order = res.body as Order;
    expect(order.status).toBe('declined');
    const firstTry = order.transactions[0];
    const record = nmi.records.find(
      (r) => r.order_id === fromPublicId('transaction', firstTry?.id ?? ''),
    ) as FakeRecord;
    Object.assign(record.actions[0] ?? {}, { success: '1', response_code: '100' });
    record.condition = 'pendingsettlement';
    return { order, nmiId: record.transaction_id };
  };
  const orderStatus = async (id: string) =>
    (
      (await request(app).get(`/v1/orders/${id}`).set('Authorization', `Bearer ${shop.key}`))
        .body as Order
    ).status;
  const logged = (eventId: string) =>
    admin
      .selectFrom('platform.inbound_messages')
      .select(['client_id', 'signature_verified', 'kind', 'error'])
      .where('provider_event_id', '=', eventId)
      .execute();
  const receipts = (eventId: string) =>
    admin
      .selectFrom('platform.inbound_receipts')
      .select(['status', 'attempt_count', 'error'])
      .where('provider_event_id', '=', eventId)
      .execute();

  it('a signed webhook makes us re-read the transaction from NMI and correct our record', async () => {
    const { order, nmiId } = await wronglyDeclined();
    const body = event(nmiId);
    const res = await deliver(body);
    expect(res.status).toBe(200);
    expect(res.body).toEqual({ received: true, outcome: 'processed' });
    expect(nmi.queries.some((q) => q.transaction_id === nmiId)).toBe(true);
    expect(await orderStatus(order.id)).toBe('approved');
    expect(await logged(body.event_id)).toEqual([
      { client_id: shop.clientId, signature_verified: true, kind: 'webhook', error: null },
    ]);
    expect(await receipts(body.event_id)).toEqual([
      { status: 'processed', attempt_count: 1, error: null },
    ]);
  });

  it('a repeated event is answered and not processed again', async () => {
    const { nmiId } = await wronglyDeclined();
    const body = event(nmiId);
    expect((await deliver(body)).body.outcome).toBe('processed');
    const queriesBefore = nmi.queries.length;
    const again = await deliver(body);
    expect(again.status).toBe(200);
    expect(again.body.outcome).toBe('duplicate');
    expect(nmi.queries.length).toBe(queriesBefore);
    expect(await logged(body.event_id)).toHaveLength(2);
    expect(await receipts(body.event_id)).toHaveLength(1);
  });

  it('refuses a bad signature, logs the message, and changes nothing', async () => {
    const { order, nmiId } = await wronglyDeclined();
    const body = event(nmiId);
    for (const signature of [sign(JSON.stringify(body), 'WRONGKEY'), 't=1,s=zz', '']) {
      const res = await deliver(body, { signature });
      expect(res.status).toBe(401);
    }
    // signed for another body
    const tampered = await deliver(body, { signature: sign(JSON.stringify({ ...body, x: 1 })) });
    expect(tampered.status).toBe(401);
    expect(nmi.queries).toHaveLength(0);
    expect(await orderStatus(order.id)).toBe('declined');
    const rows = await logged(body.event_id);
    expect(rows).toHaveLength(4);
    expect(rows.every((r) => r.signature_verified === false && r.error === 'bad signature')).toBe(
      true,
    );
    expect(await receipts(body.event_id)).toEqual([]);
  });

  it('an unknown URL, or another client’s token, is 404 and logged with no client', async () => {
    const body = event('1');
    for (const path of [
      url(shop, 'not-a-token'),
      url(shop, tokens.get(otherShop.clientId)),
      '/v1/webhooks/nmi/abc/def',
    ]) {
      const res = await deliver(body, { path });
      expect(res.status).toBe(404);
    }
    const rows = await logged(body.event_id);
    expect(rows).toHaveLength(3);
    expect(rows.every((r) => r.client_id === null && r.signature_verified === null)).toBe(true);
    expect(nmi.queries).toHaveLength(0);
  });

  it('when NMI fails while we process, answers 200 and records the failure (the sync catches up)', async () => {
    const { order, nmiId } = await wronglyDeclined();
    nmi.queryAnswer = '<html>502</html>';
    const body = event(nmiId);
    const res = await deliver(body);
    expect(res.status).toBe(200);
    expect(res.body.outcome).toBe('failed');
    expect(await receipts(body.event_id)).toEqual([
      expect.objectContaining({ status: 'failed', attempt_count: 1 }),
    ]);
    expect(await orderStatus(order.id)).toBe('declined');
  });

  it('checks signatures in constant shape: right key and body only', () => {
    const body = Buffer.from('{"a":1}');
    const header = sign('{"a":1}', KEY, 'n1');
    expect(verifyNmiSignature(header, body, KEY)).toBe(true);
    expect(verifyNmiSignature(header, Buffer.from('{"a":2}'), KEY)).toBe(false);
    expect(verifyNmiSignature(header, body, 'OTHER')).toBe(false);
    expect(verifyNmiSignature('t=n1,s=abcd', body, KEY)).toBe(false);
    expect(verifyNmiSignature(undefined, body, KEY)).toBe(false);
  });

  it('a settlement batch event syncs now: the batch is recorded and checked', async () => {
    const { order } = await wronglyDeclined();
    const ref = `b-${uuidv7()}`;
    expect(settleBatch(nmi, ref)).not.toHaveLength(0);
    const body = {
      event_id: uuidv7(),
      event_type: 'settlement.batch.complete',
      event_body: { batch_id: ref },
    };
    const res = await deliver(body);
    expect(res.body.outcome).toBe('processed');
    // the sync it ran fixed the sale it found, then recorded the batch
    expect(await orderStatus(order.id)).toBe('approved');
    const batch = await admin
      .selectFrom('provider.settlement_batches')
      .select(['match_status', 'client_id'])
      .where('batch_ref', '=', ref)
      .executeTakeFirst();
    expect(batch).toEqual({ match_status: 'matched', client_id: shop.clientId });
    expect(await receipts(body.event_id)).toEqual([
      { status: 'processed', attempt_count: 1, error: null },
    ]);
  });
});
