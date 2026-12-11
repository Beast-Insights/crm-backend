import request from 'supertest';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';

import { adminDb, appDb } from '../../../test/setup/factories.js';
import {
  DROP,
  type FakeNmi,
  type FakeRecord,
  fakeVgs,
  nmiDate,
  type PaymentsClient,
  seedPaymentsClient,
  startFakeNmi,
} from '../../../test/setup/payments.js';
import { createApp } from '../../api/app.js';
import type { Ctx } from '../../platform/context.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { createLogger } from '../../platform/logger.js';
import { fromPublicId } from '../../platform/public-id.js';
import { type SyncOptions, syncProviderAccounts } from './service.js';

// The provider sync (M6): NMI's records are stored and compared with ours. It never sends
// money: after every run the fake NMI must have had no new transact call.

type Txn = { id: string; type: string; status: string; corrects?: string | null };
type Item = { status: string };
type Order = { id: string; status: string; items: Item[]; transactions: Txn[] };

function must<T>(value: T | undefined, what: string): T {
  if (value === undefined) {
    throw new Error(`expected ${what}`);
  }
  return value;
}

const OPTIONS: SyncOptions = {
  firstRunLookbackMs: 60 * 60_000,
  lagMs: 0,
  pageSize: 500,
  maxPages: 20,
};
const DECLINE = 'response=2&responsetext=DECLINE&response_code=200&transactionid=';

describe('provider sync', () => {
  let db: Db;
  let admin: Db;
  let nmi: FakeNmi;
  let app: ReturnType<typeof createApp>;
  let shop: PaymentsClient;
  let nextId = 70_000_000;

  beforeAll(async () => {
    db = appDb();
    admin = adminDb();
    nmi = await startFakeNmi();
    app = createApp({ db, logger: createLogger('silent'), vgs: fakeVgs(nmi.url) });
    shop = await seedPaymentsClient(admin, nmi.url);
  });
  afterAll(async () => {
    await nmi.close();
    await db.destroy();
    await admin.destroy();
  });
  beforeEach(() => {
    nmi.reset();
  });

  const ctx = (): Ctx => ({
    clientId: shop.clientId,
    actor: { type: 'system' },
    requestId: uuidv7(),
    log: createLogger('silent'),
  });
  // runs the sync and proves it sent no money
  const sync = async (options = OPTIONS) => {
    const sentBefore = nmi.calls.length;
    const summary = await syncProviderAccounts({ db }, ctx(), options);
    expect(nmi.calls.length).toBe(sentBefore);
    return summary;
  };
  const send = (path: string, body: object) =>
    request(app)
      .post(path)
      .set('Authorization', `Bearer ${shop.key}`)
      .set('Idempotency-Key', uuidv7())
      .send(body);
  const placeOrder = async () => {
    const res = await send('/v1/orders', {
      campaign_id: shop.campaignId,
      currency: 'USD',
      items: [{ offer_id: shop.offerId, quantity: 1 }],
      customer: { email: `buyer+${uuidv7()}@example.com`, first_name: 'T', last_name: 'B' },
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
    });
    return res.body as Order;
  };
  const reverse = async (kind: 'refund' | 'void', txnId: string) =>
    (await send(`/v1/transactions/${txnId}/${kind}`, { reason_code: 'customer_request' }))
      .body as Order;
  const getOrder = async (id: string) =>
    (await request(app).get(`/v1/orders/${id}`).set('Authorization', `Bearer ${shop.key}`))
      .body as Order;
  const sales = (order: Order) => order.transactions.filter((t) => t.type === 'sale');
  const internal = (txn: Txn) => fromPublicId('transaction', txn.id);
  // NMI's record for one of our payments (a sale or refund: its own record)
  const recordOf = (txn: Txn): FakeRecord =>
    must(
      nmi.records.find((r) => r.order_id === internal(txn)),
      `NMI's record of ${txn.id}`,
    );
  // what NMI really did differs from what it told us (the parser bug behind order 100003)
  const nmiActuallyApproved = (record: FakeRecord, type: string) => {
    const action = must(
      record.actions.find((a) => a.action_type === type),
      `a ${type} action`,
    );
    Object.assign(action, { success: '1', response_code: '100', response_text: 'SUCCESS' });
    record.condition = type === 'void' ? 'canceled' : 'pendingsettlement';
    if (record.transaction_id === '') {
      nextId += 1;
      record.transaction_id = String(nextId);
    }
  };
  const providerRecord = (providerTxnId: string) =>
    admin
      .selectFrom('provider.provider_records')
      .selectAll()
      .where('client_id', '=', shop.clientId)
      .where('provider_txn_id', '=', providerTxnId)
      .executeTakeFirstOrThrow();
  const corrections = (wrongPublicId: string) =>
    admin
      .selectFrom('sales.transactions')
      .select(['id', 'status', 'transaction_type', 'source', 'resolved_by', 'provider_txn_id'])
      .where('corrects_transaction_id', '=', fromPublicId('transaction', wrongPublicId))
      .execute();
  const events = (orderPublicId: string, eventType: string) =>
    admin
      .selectFrom('platform.events')
      .select(['payload'])
      .where('order_id', '=', fromPublicId('order', orderPublicId))
      .where('event_type', '=', eventType)
      .execute();

  it('stores NMI records and actions and matches a clean history, with no corrections', async () => {
    const order = await placeOrder();
    const sale = must(sales(order)[0], 'sale');
    const refunded = await reverse('refund', sale.id);
    const refund = must(
      refunded.transactions.find((t) => t.type === 'refund'),
      'refund',
    );

    const summary = await sync();
    expect(summary.failed).toBe(0);
    const saleRecord = await providerRecord(recordOf(sale).transaction_id);
    expect(saleRecord).toMatchObject({
      transaction_id: internal(sale),
      match_status: 'matched',
      amount: 4999,
      mid_ref_raw: 'ccprocessora',
      card_last4: '1111',
    });
    expect(saleRecord.mid_id).not.toBeNull();
    const refundRecord = await providerRecord(recordOf(refund).transaction_id);
    expect(refundRecord).toMatchObject({
      transaction_id: internal(refund),
      match_status: 'matched',
    });
    const actions = await admin
      .selectFrom('provider.provider_record_actions')
      .select(['action_type', 'amount', 'success'])
      .where('provider_record_id', '=', refundRecord.id)
      .execute();
    expect(actions).toEqual([{ action_type: 'refund', amount: -4999, success: true }]);
    expect(await corrections(sale.id)).toEqual([]);

    // a second run stores nothing twice
    await sync();
    const again = await admin
      .selectFrom('provider.provider_record_actions')
      .select('id')
      .where('provider_record_id', '=', refundRecord.id)
      .execute();
    expect(again).toHaveLength(1);
  });

  it('order 100003: a void NMI approved but we recorded failed gets a correction; the order is voided', async () => {
    const order = await placeOrder();
    const sale = must(sales(order)[0], 'sale');
    nmi.answer = () =>
      'response=3&responsetext=Unreadable to the old parser&response_code=300&transactionid=';
    await reverse('void', sale.id); // refused: an error, so read the order
    const first = await getOrder(order.id);
    const wrongVoid = must(
      first.transactions.find((t) => t.type === 'void'),
      'void',
    );
    expect(wrongVoid.status).toBe('failed');
    const saleRecord = must(
      nmi.records.find(
        (r) =>
          r.actions.some((a) => a.action_type === 'void') && r.order_id === internal(wrongVoid),
      ),
      'the voided sale at NMI',
    );
    nmiActuallyApproved(saleRecord, 'void');
    // a second void, refused, rewrites the sale's order_id at NMI (as in the sandbox)
    nmi.answer = () =>
      'response=3&responsetext=Only transactions pending settlement can be voided&response_code=300&transactionid=';
    await new Promise((resolve) => setTimeout(resolve, 1100));
    await reverse('void', sale.id);
    const second = await getOrder(order.id);
    const secondVoid = must(second.transactions.filter((t) => t.type === 'void')[1], 'second void');
    expect(saleRecord.order_id).toBe(internal(secondVoid));
    nmi.reset();

    const summary = await sync();
    expect(summary.corrected).toBeGreaterThanOrEqual(1);
    const fixed = await corrections(wrongVoid.id);
    expect(fixed).toEqual([
      expect.objectContaining({
        status: 'approved',
        transaction_type: 'void',
        source: 'reconciliation',
        resolved_by: 'sync',
        provider_txn_id: saleRecord.transaction_id,
      }),
    ]);
    expect(await corrections(secondVoid.id)).toEqual([]);
    const after = await getOrder(order.id);
    expect(after.status).toBe('voided');
    expect(after.transactions).toContainEqual(
      expect.objectContaining({ type: 'void', status: 'approved', corrects: wrongVoid.id }),
    );
    expect(after.items[0]?.status).toBe('cancelled');
    expect(await events(order.id, 'transaction.corrected')).toHaveLength(1);
    expect(await providerRecord(saleRecord.transaction_id)).toMatchObject({
      transaction_id: internal(sale),
      match_status: 'matched',
    });

    // again: nothing more
    await sync();
    expect(await corrections(wrongVoid.id)).toHaveLength(1);
    expect(await events(order.id, 'transaction.corrected')).toHaveLength(1);
  });

  it('a sale NMI approved but we recorded declined: corrected, and the order is paid', async () => {
    nmi.answer = (call) => `${DECLINE}${call.orderid ?? ''}x`;
    const order = await placeOrder();
    expect(order.status).toBe('declined');
    nmi.reset();
    const [firstTry] = sales(order);
    nmiActuallyApproved(recordOf(must(firstTry, 'first try')), 'sale');

    await sync();
    expect(await corrections(must(firstTry, 'first try').id)).toEqual([
      expect.objectContaining({ status: 'approved', transaction_type: 'sale' }),
    ]);
    const after = await getOrder(order.id);
    expect(after.status).toBe('approved');
    expect(after.items[0]?.status).toBe('paid');
  });

  it('a cascade NMI shows charged on both MIDs: the correction is recorded and a person is asked', async () => {
    let call = 0;
    nmi.answer = (c) => {
      call += 1;
      return call === 1
        ? `${DECLINE}${c.orderid ?? ''}x`
        : `response=1&responsetext=SUCCESS&authcode=1&response_code=100&transactionid=${String(80_000_000 + call)}&orderid=${c.orderid ?? ''}`;
    };
    const order = await placeOrder();
    expect(order.status).toBe('approved');
    const [declinedTry] = sales(order);
    nmi.reset();
    nmiActuallyApproved(recordOf(must(declinedTry, 'declined try')), 'sale');

    const summary = await sync();
    expect(summary.review).toBeGreaterThanOrEqual(1);
    expect(await corrections(must(declinedTry, 'declined try').id)).toHaveLength(1);
    const mismatch = await events(order.id, 'provider_record.mismatch');
    expect(mismatch).toHaveLength(1);
    expect(JSON.stringify(mismatch[0]?.payload)).toContain('charged twice');
    expect((await getOrder(order.id)).status).toBe('approved');
  });

  it('we recorded approved and NMI did not: nothing changes, a person is asked once', async () => {
    const order = await placeOrder();
    const sale = must(sales(order)[0], 'sale');
    const record = recordOf(sale);
    Object.assign(must(record.actions[0], 'sale action'), { success: '0', response_code: '300' });

    await sync();
    await sync();
    expect(await corrections(sale.id)).toEqual([]);
    expect(await providerRecord(record.transaction_id)).toMatchObject({ match_status: 'mismatch' });
    expect(await events(order.id, 'provider_record.mismatch')).toHaveLength(1);
    expect((await getOrder(order.id)).status).toBe('approved');
  });

  it('leaves a payment still waiting for an answer to the status checker', async () => {
    nmi.answer = () => DROP;
    const order = await placeOrder();
    nmi.reset();
    const sale = must(sales(order)[0], 'sale');
    expect(sale.status).toBe('unknown');

    await sync();
    expect((await getOrder(order.id)).transactions[0]?.status).toBe('unknown');
    expect(await corrections(sale.id)).toEqual([]);
    expect(await providerRecord(recordOf(sale).transaction_id)).toMatchObject({
      match_status: 'unmatched',
    });
  });

  it('records a charge made outside the CRM as unmatched', async () => {
    nextId += 1;
    const id = String(nextId);
    nmi.records.push({
      transaction_id: id,
      order_id: 'typed-in-the-nmi-portal',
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
          amount: '12.00',
          success: '1',
          response_code: '100',
          response_text: 'SUCCESS',
          date: nmiDate(),
          batch_id: '0',
        },
      ],
    });
    await sync();
    expect(await providerRecord(id)).toMatchObject({
      transaction_id: null,
      match_status: 'unmatched',
    });
  });

  it('reads every page, and keeps its place when NMI fails', async () => {
    await placeOrder();
    await placeOrder();
    await placeOrder();
    const paged = await sync({ ...OPTIONS, pageSize: 2 });
    const all = await sync();
    expect(paged.records).toBe(all.records);

    const cursor = () =>
      admin
        .selectFrom('provider.sync_cursors')
        .select(['last_modified_until', 'last_status'])
        .where('client_id', '=', shop.clientId)
        .executeTakeFirstOrThrow();
    const before = await cursor();
    expect(before.last_status).toBe('ok');
    nmi.queryAnswer = '<html>502 Bad Gateway</html>';
    await sync();
    const failed = await cursor();
    expect(failed.last_status).toBe('failed');
    expect(failed.last_modified_until).toEqual(before.last_modified_until);
  });
});
