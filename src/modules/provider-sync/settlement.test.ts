import request from 'supertest';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';

import { adminDb, appDb, createApiKey } from '../../../test/setup/factories.js';
import {
  type FakeNmi,
  fakeVgs,
  nmiDate,
  type PaymentsClient,
  seedPaymentsClient,
  settleBatch,
  startFakeNmi,
} from '../../../test/setup/payments.js';
import { createApp } from '../../api/app.js';
import type { Ctx } from '../../platform/context.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { createLogger } from '../../platform/logger.js';
import { fromPublicId } from '../../platform/public-id.js';
import { type SyncOptions, syncProviderAccounts } from './service.js';

// Settlement batches: built from NMI's settle actions by the provider sync, and checked
// against our payments (docs/PAYMENTS.md, "Settlement batches").

type Txn = { id: string; type: string; status: string };
type Order = { id: string; status: string; transactions: Txn[] };
type Batch = {
  id: string;
  batch_ref: string;
  mid_id: string | null;
  processor_id: string | null;
  settled_on: string;
  txn_count: number;
  gross_amount: string;
  refund_amount: string;
  net_amount: string;
  our_net_amount: string | null;
  match_status: string;
  problems: string[];
  items?: {
    provider_txn_id: string;
    type: string;
    amount: string;
    transaction_id: string | null;
    order_id: string | null;
    match_status: string;
  }[];
};

const OPTIONS: SyncOptions = {
  firstRunLookbackMs: 60 * 60_000,
  lagMs: 0,
  pageSize: 500,
  maxPages: 20,
};

describe('settlement batches', () => {
  let db: Db;
  let admin: Db;
  let nmi: FakeNmi;
  let app: ReturnType<typeof createApp>;
  let shop: PaymentsClient;
  let otherShop: PaymentsClient;

  beforeAll(async () => {
    db = appDb();
    admin = adminDb();
    nmi = await startFakeNmi();
    app = createApp({ db, logger: createLogger('silent'), vgs: fakeVgs(nmi.url) });
    shop = await seedPaymentsClient(admin, nmi.url);
    otherShop = await seedPaymentsClient(admin, nmi.url);
  });
  afterAll(async () => {
    await nmi.close();
    await db.destroy();
    await admin.destroy();
  });
  beforeEach(() => {
    nmi.reset();
    // each test settles only what it placed: anything left over is settled away first
    settleBatch(nmi, `old-${uuidv7()}`);
  });

  const ctx = (client = shop): Ctx => ({
    clientId: client.clientId,
    actor: { type: 'system' },
    requestId: uuidv7(),
    log: createLogger('silent'),
  });
  const sync = async (client = shop) => {
    const sent = nmi.calls.length;
    await syncProviderAccounts({ db }, ctx(client), OPTIONS);
    expect(nmi.calls.length).toBe(sent);
  };
  const send = (path: string, body: object, client = shop) =>
    request(app)
      .post(path)
      .set('Authorization', `Bearer ${client.key}`)
      .set('Idempotency-Key', uuidv7())
      .send(body);
  const get = (path: string, key = shop.key) =>
    request(app).get(path).set('Authorization', `Bearer ${key}`);
  const placeOrder = async (client = shop) => {
    const res = await send(
      '/v1/orders',
      {
        campaign_id: client.campaignId,
        currency: 'USD',
        items: [{ offer_id: client.offerId, quantity: 1 }],
        customer: { email: `buyer+${uuidv7()}@example.com`, first_name: 'T', last_name: 'B' },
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
      },
      client,
    );
    expect((res.body as Order).status).toBe('approved');
    return res.body as Order;
  };
  const sale = (order: Order) => order.transactions.find((t) => t.type === 'sale') as Txn;
  const nmiIdOf = (txn: Txn) =>
    nmi.records.find((r) => r.order_id === fromPublicId('transaction', txn.id))?.transaction_id ??
    '';
  const batchByRef = async (ref: string, key = shop.key) => {
    const list = (await get('/v1/settlement-batches?limit=200', key)).body as { data: Batch[] };
    return list.data.find((b) => b.batch_ref === ref);
  };
  const events = (batchId: string) =>
    admin
      .selectFrom('platform.events')
      .select('event_type')
      .where('entity_id', '=', fromPublicId('settlement_batch', batchId) ?? '')
      .execute();

  it('builds a batch from settled sales and refunds, and it matches our payments', async () => {
    const one = await placeOrder();
    const two = await placeOrder();
    const voided = await placeOrder();
    await send(`/v1/transactions/${sale(two).id}/refund`, {
      amount: '10.00',
      reason_code: 'customer_request',
    });
    await send(`/v1/transactions/${sale(voided).id}/void`, { reason_code: 'customer_request' });
    const ref = `b-${uuidv7()}`;
    const settled = settleBatch(nmi, ref);
    expect(settled).toHaveLength(3); // two sales and the refund; the voided sale never settles
    await sync();

    const batch = await batchByRef(ref);
    expect(batch).toMatchObject({
      txn_count: 3,
      gross_amount: '99.98',
      refund_amount: '10.00',
      net_amount: '89.98',
      our_net_amount: '89.98',
      match_status: 'matched',
      problems: [],
      settled_on: new Date().toISOString().slice(0, 10),
      processor_id: 'ccprocessora',
    });
    expect(batch?.mid_id).toMatch(/^mid_/);

    const detail = (await get(`/v1/settlement-batches/${batch?.id ?? ''}`)).body as Batch;
    expect(detail.items?.map((i) => [i.type, i.amount, i.match_status]).sort()).toEqual([
      ['refund', '10.00', 'matched'],
      ['sale', '49.99', 'matched'],
      ['sale', '49.99', 'matched'],
    ]);
    expect(detail.items?.find((i) => i.provider_txn_id === nmiIdOf(sale(one)))).toMatchObject({
      transaction_id: sale(one).id,
      order_id: one.id,
    });
    expect(await events(batch?.id ?? '')).toEqual([{ event_type: 'settlement_batch.recorded' }]);

    // the next run changes nothing and writes no second event
    await sync();
    expect(await events(batch?.id ?? '')).toHaveLength(1);
  });

  it('flags a batch with a payment that is not ours', async () => {
    await placeOrder();
    // a charge made at NMI directly (the virtual terminal), not through the CRM
    nmi.records.push({
      transaction_id: String(80_000_000 + Math.floor(Math.random() * 1_000_000)),
      order_id: '',
      condition: 'pendingsettlement',
      authorization_code: '1',
      avs_response: '',
      csc_response: '',
      processor_id: 'ccprocessora',
      currency: 'USD',
      cc_number: '4xxxxxxxxxxx1111',
      actions: [
        {
          action_type: 'sale',
          amount: '5.00',
          success: '1',
          response_code: '100',
          response_text: 'SUCCESS',
          date: nmiDate(),
          batch_id: '0',
        },
      ],
    });
    const ref = `b-${uuidv7()}`;
    settleBatch(nmi, ref);
    await sync();

    const batch = await batchByRef(ref);
    expect(batch).toMatchObject({
      match_status: 'mismatch',
      net_amount: '54.99',
      our_net_amount: '49.99',
    });
    expect(batch?.problems).toEqual(
      expect.arrayContaining([
        expect.stringMatching(/not one of our payments$/),
        'net: NMI 54.99, ours 49.99',
      ]),
    );
    expect(await events(batch?.id ?? '')).toEqual([{ event_type: 'settlement_batch.mismatch' }]);
    // a batch with problems is checked again on every run, without a second event
    await sync();
    expect(await events(batch?.id ?? '')).toHaveLength(1);
    const filtered = (await get('/v1/settlement-batches?match_status=mismatch')).body as {
      data: Batch[];
    };
    expect(filtered.data.map((b) => b.batch_ref)).toContain(ref);
  });

  it('flags a payment NMI settled for a different amount', async () => {
    const order = await placeOrder();
    const ref = `b-${uuidv7()}`;
    settleBatch(nmi, ref, { amount: () => '40.00' });
    await sync();
    const batch = await batchByRef(ref);
    expect(batch?.match_status).toBe('mismatch');
    expect(batch?.problems).toEqual([
      `NMI ${nmiIdOf(sale(order))}: settled 40.00, ours 49.99`,
      'net: NMI 40.00, ours 49.99',
    ]);
  });

  it('settles on the day NMI did, and filters by day', async () => {
    await placeOrder();
    const ref = `b-${uuidv7()}`;
    settleBatch(nmi, ref, { at: new Date(Date.now() - 30 * 60_000) });
    await sync();
    const batch = await batchByRef(ref);
    const day = batch?.settled_on ?? '';
    const sameDay = (await get(`/v1/settlement-batches?settled_from=${day}&settled_to=${day}`))
      .body as { data: Batch[] };
    expect(sameDay.data.map((b) => b.batch_ref)).toContain(ref);
    const before = (await get('/v1/settlement-batches?settled_to=2000-01-01')).body as {
      data: Batch[];
    };
    expect(before.data).toEqual([]);
  });

  it("never shows another client's batches", async () => {
    await placeOrder(otherShop);
    const ref = `b-${uuidv7()}`;
    settleBatch(nmi, ref);
    await sync(otherShop);
    const theirs = await batchByRef(ref, otherShop.key);
    expect(theirs?.match_status).toBe('matched');
    expect(await batchByRef(ref)).toBeUndefined();
    const res = await get(`/v1/settlement-batches/${theirs?.id ?? ''}`);
    expect(res.status).toBe(404);
    expect(res.body.error.code).toBe('SETTLEMENT_BATCH_NOT_FOUND');
  });

  it('needs the settlements:read scope, and rejects bad filters', async () => {
    const noScope = await createApiKey(admin, shop.clientId, ['orders:read']);
    expect((await get('/v1/settlement-batches', noScope)).status).toBe(403);
    const bad = await get('/v1/settlement-batches?settled_from=12-12-2026&extra=1');
    expect(bad.status).toBe(400);
    expect(bad.body.error.code).toBe('VALIDATION_FAILED');
  });
});
