import request from 'supertest';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';

import { adminDb, appDb } from '../../../test/setup/factories.js';
import {
  DROP,
  type FakeNmi,
  fakeVgs,
  GARBAGE,
  type PaymentsClient,
  seedPaymentsClient,
  startFakeNmi,
} from '../../../test/setup/payments.js';
import { createApp } from '../../api/app.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { createLogger } from '../../platform/logger.js';
import { fromPublicId } from '../../platform/public-id.js';

// The money path end to end: API → service → NMI adapter → (fake) NMI, against the real
// database. The rules under test are in docs/PAYMENTS.md and CLAUDE.md rule 5.

type Txn = {
  id: string;
  type: string;
  status: string;
  amount: string;
  attempt_no: number;
  retry_kind: string | null;
  decline_code: string | null;
  cvv_sent: boolean;
  customer_message: string | null;
  refundable_amount: string | null;
};
type Order = { id: string; order_no: number; status: string; transactions: Txn[] };

// The value, or a clear test failure (no non-null assertions)
function must<T>(value: T | undefined, what: string): T {
  if (value === undefined) {
    throw new Error(`expected ${what}`);
  }
  return value;
}

describe('orders API: the money path', () => {
  let db: Db;
  let admin: Db;
  let nmi: FakeNmi;
  let vgs: ReturnType<typeof fakeVgs>;
  let app: ReturnType<typeof createApp>;
  let shop: PaymentsClient;
  let otherShop: PaymentsClient;

  beforeAll(async () => {
    db = appDb();
    admin = adminDb();
    nmi = await startFakeNmi();
    vgs = fakeVgs(nmi.url);
    app = createApp({ db, logger: createLogger('silent'), vgs });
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
  });

  const card = (overrides: Record<string, unknown> = {}) => ({
    number: `tok_sandbox_${uuidv7().replace(/-/g, '')}`,
    exp_month: 10,
    exp_year: 2030,
    cvv: `tok_sandbox_cvv${uuidv7().replace(/-/g, '')}`,
    ...overrides,
  });
  const orderBody = (overrides: Record<string, unknown> = {}, quantity = 1) => ({
    campaign_id: shop.campaignId,
    currency: 'USD',
    items: [{ offer_id: shop.offerId, quantity }],
    customer: { email: `buyer+${uuidv7()}@example.com`, first_name: 'Test', last_name: 'Buyer' },
    billing_address: { line1: '1 Main St', city: 'Austin', postal_code: '78701', country: 'US' },
    payment: { type: 'card', card: card() },
    ...overrides,
  });
  const placeOrder = (body: object, key = shop.key, idem = uuidv7()) =>
    request(app)
      .post('/v1/orders')
      .set('Authorization', `Bearer ${key}`)
      .set('Idempotency-Key', idem)
      .send(body);
  const reverse = (
    kind: 'refund' | 'void',
    txnId: string,
    body: object,
    key = shop.key,
    idem = uuidv7(),
  ) =>
    request(app)
      .post(`/v1/transactions/${txnId}/${kind}`)
      .set('Authorization', `Bearer ${key}`)
      .set('Idempotency-Key', idem)
      .send(body);
  const approvedOrder = async (quantity = 1): Promise<Order> => {
    const res = await placeOrder(orderBody({}, quantity));
    expect(res.status).toBe(201);
    expect((res.body as Order).status).toBe('approved');
    nmi.reset();
    return res.body as Order;
  };
  const sale = (order: Order) =>
    must(
      order.transactions.find((t) => t.type === 'sale'),
      'a sale',
    );
  const events = (orderPublicId: string) =>
    admin
      .selectFrom('platform.events')
      .select(['event_type', 'reason_code'])
      .where('order_id', '=', fromPublicId('order', orderPublicId))
      .orderBy('seq')
      .execute()
      .then((rows) => rows.map((r) => r.event_type));

  describe('sales', () => {
    it('charges once on the first MID, with our id as orderid and the CVV, and records it', async () => {
      const body = orderBody();
      const res = await placeOrder(body);
      expect(res.status).toBe(201);
      const order = res.body as Order;
      expect(order.status).toBe('approved');
      expect(order.transactions).toHaveLength(1);
      const [txn] = order.transactions;
      expect(txn).toMatchObject({
        type: 'sale',
        status: 'approved',
        amount: '49.99',
        cvv_sent: true,
      });

      expect(nmi.calls).toHaveLength(1);
      const [call] = nmi.calls;
      expect(call).toMatchObject({
        type: 'sale',
        amount: '49.99',
        processor_id: 'ccprocessora',
        orderid: fromPublicId('transaction', must(txn, 'a transaction').id),
        ccnumber: (body.payment as { card: { number: string } }).card.number,
        security_key: 'test-security-key',
      });
      expect(must(call, 'the NMI call').cvv).toMatch(/^tok_/);
      // a one-time offer: not the start of a recurring sequence
      expect(must(call, 'the NMI call').billing_method).toBeUndefined();
      expect(await events(order.id)).toEqual(
        expect.arrayContaining(['order.created', 'transaction.approved', 'order.approved']),
      );
      // the card facts from VGS are kept with the saved card
      const saved = await admin
        .selectFrom('sales.transactions as t')
        .innerJoin('crm.payment_methods as pm', (join) =>
          join.onRef('pm.client_id', '=', 't.client_id').onRef('pm.id', '=', 't.payment_method_id'),
        )
        .select(['pm.funding', 'pm.issuer_country', 'pm.details'])
        .where('t.id', '=', fromPublicId('transaction', must(txn, 'a transaction').id))
        .executeTakeFirstOrThrow();
      expect(saved).toMatchObject({
        funding: 'credit',
        issuer_country: 'US',
        details: { card_segment: 'personal', card_product: 'standard' },
      });
    });

    it('cascades a decline once to the next MID, without the CVV, and stops', async () => {
      nmi.answer = (call) =>
        `response=2&responsetext=DECLINE&response_code=200&transactionid=9${String(nmi.calls.length)}&orderid=${call.orderid ?? ''}`;
      const res = await placeOrder(orderBody());
      expect(res.status).toBe(201);
      const order = res.body as Order;
      expect(order.status).toBe('declined');
      expect(
        order.transactions.map((t) => [t.attempt_no, t.status, t.retry_kind, t.cvv_sent]),
      ).toEqual([
        [1, 'declined', null, true],
        [2, 'declined', 'cascade', false],
      ]);
      expect(must(order.transactions[0], 'order.transactions[0]').customer_message).toMatch(
        /declined/i,
      );

      expect(nmi.calls.map((c) => c.processor_id)).toEqual(['ccprocessora', 'ccprocessorb']);
      expect(must(nmi.calls[1], 'nmi.calls[1]').cvv).toBeUndefined();
      // each attempt is its own transaction id
      expect(new Set(nmi.calls.map((c) => c.orderid)).size).toBe(2);
    });

    it.each([
      ['252', 'lost_or_stolen_card'],
      ['261', 'stop_recurring'],
      ['223', 'expired_card'],
      ['225', 'invalid_card_data'],
      ['204', 'transaction_not_allowed'],
    ])(
      'never cascades a decline the bank says not to retry (%s, %s)',
      async (code, declineCode) => {
        nmi.answer = (call) =>
          `response=2&responsetext=DECLINE&response_code=${code}&transactionid=91&orderid=${call.orderid ?? ''}`;
        const order = (await placeOrder(orderBody())).body as Order;
        expect(order.status).toBe('declined');
        expect(order.transactions).toEqual([
          expect.objectContaining({ attempt_no: 1, status: 'declined', decline_code: declineCode }),
        ]);
        expect(nmi.calls).toHaveLength(1);
      },
    );

    it('still cascades a decline that may be retried (insufficient funds)', async () => {
      nmi.answer = (call) =>
        `response=2&responsetext=DECLINE&response_code=202&transactionid=9${String(nmi.calls.length)}&orderid=${call.orderid ?? ''}`;
      const order = (await placeOrder(orderBody())).body as Order;
      expect(order.transactions.map((t) => [t.attempt_no, t.decline_code])).toEqual([
        [1, 'insufficient_funds'],
        [2, 'insufficient_funds'],
      ]);
      expect(nmi.calls.map((c) => c.processor_id)).toEqual(['ccprocessora', 'ccprocessorb']);
    });

    it('never cascades past a card network limit', async () => {
      // a strict test limit on Visa (the test card's brand): one attempt per card
      const limitId = uuidv7();
      await admin
        .insertInto('ref.retry_limits')
        .values({
          id: limitId,
          network: 'visa',
          scope: 'card',
          window: '24 hours',
          max_count: 1,
          counts: 'attempts',
          effective_on: new Date(Date.now() - 86_400_000),
        })
        .execute();
      try {
        nmi.answer = (call) =>
          `response=2&responsetext=DECLINE&response_code=200&transactionid=91&orderid=${call.orderid ?? ''}`;
        const order = (await placeOrder(orderBody())).body as Order;
        expect(order.transactions).toHaveLength(1);
        expect(nmi.calls).toHaveLength(1);
      } finally {
        await admin.deleteFrom('ref.retry_limits').where('id', '=', limitId).execute();
      }
    });

    it('never cascades an NMI duplicate rejection, and records it as a gateway rule', async () => {
      nmi.answer = () =>
        'response=3&responsetext=Duplicate transaction REFID:123&response_code=300';
      const res = await placeOrder(orderBody());
      const order = res.body as Order;
      expect(order.transactions).toHaveLength(1);
      expect(order.transactions[0]).toMatchObject({
        status: 'failed',
        decline_code: 'duplicate_transaction',
      });
      expect(nmi.calls).toHaveLength(1);
    });

    it('never cascades a provider error', async () => {
      nmi.answer = () => 'response=3&responsetext=Gateway is down&response_code=300';
      const order = (await placeOrder(orderBody())).body as Order;
      expect(order.transactions).toHaveLength(1);
      expect(must(order.transactions[0], 'order.transactions[0]').status).toBe('failed');
      expect(nmi.calls).toHaveLength(1);
    });

    it('leaves a charge with no answer unknown (202), and never sends it again', async () => {
      nmi.answer = () => DROP;
      const idem = uuidv7();
      const body = orderBody();
      const res = await placeOrder(body, shop.key, idem);
      expect(res.status).toBe(202);
      const order = res.body as Order;
      expect(order.transactions).toHaveLength(1);
      expect(must(order.transactions[0], 'order.transactions[0]').status).toBe('unknown');
      expect(nmi.calls).toHaveLength(1);
      expect(await events(order.id)).toContain('transaction.unknown');

      // the same request again: the same answer (202, same order), and no second charge
      nmi.answer = () => 'response=1&responsetext=SUCCESS&transactionid=1';
      const again = await placeOrder(body, shop.key, idem);
      expect(again.status).toBe(202);
      expect((again.body as Order).id).toBe(order.id);
      expect(nmi.calls).toHaveLength(1);
    });

    it('treats an answer it cannot read as unknown, never as failed', async () => {
      nmi.answer = () => GARBAGE;
      const res = await placeOrder(orderBody());
      expect(res.status).toBe(202);
      expect(must((res.body as Order).transactions[0], 'transactions[0]').status).toBe('unknown');
      expect(nmi.calls).toHaveLength(1);
    });

    it('returns the first result for a repeated request, without charging again', async () => {
      const idem = uuidv7();
      const body = orderBody();
      const first = await placeOrder(body, shop.key, idem);
      const second = await placeOrder(body, shop.key, idem);
      expect(second.status).toBe(first.status);
      expect((second.body as Order).id).toBe((first.body as Order).id);
      expect(nmi.calls).toHaveLength(1);
    });

    it('refuses the same key with a different body', async () => {
      const idem = uuidv7();
      await placeOrder(orderBody(), shop.key, idem);
      const res = await placeOrder(orderBody(), shop.key, idem);
      expect(res.status).toBe(409);
      expect(res.body.error.code).toBe('IDEMPOTENCY_CONFLICT');
      expect(nmi.calls).toHaveLength(1);
    });

    it('rejects a raw card number before anything is charged or looked up', async () => {
      const lookups = vgs.lookups.length;
      const res = await placeOrder(
        orderBody({ payment: { type: 'card', card: card({ number: '4111111111111111' }) } }),
      );
      expect(res.status).toBe(400);
      expect(JSON.stringify(res.body)).not.toContain('4111111111111111');
      expect(nmi.calls).toHaveLength(0);
      expect(vgs.lookups).toHaveLength(lookups);
    });

    it("can't charge on another client's campaign", async () => {
      const res = await placeOrder(
        orderBody({
          campaign_id: otherShop.campaignId,
          items: [{ offer_id: otherShop.offerId, quantity: 1 }],
        }),
      );
      expect(res.status).toBe(404);
      expect(nmi.calls).toHaveLength(0);
    });
  });

  describe('refunds and voids', () => {
    const reason = { reason_code: 'customer_request' };

    it('refunds part of a sale, then refuses more than what is left without calling NMI', async () => {
      const order = await approvedOrder();
      const saleTxn = sale(order);

      const partial = await reverse('refund', saleTxn.id, { ...reason, amount: '10.00' });
      expect(partial.status).toBe(201);
      expect((partial.body as Order).status).toBe('partially_refunded');
      expect(nmi.calls).toHaveLength(1);
      expect(nmi.calls[0]).toMatchObject({ type: 'refund', amount: '10.00' });
      // the refund is its own transaction, and NMI gets ITS id as orderid
      const refund = must(
        (partial.body as Order).transactions.find((t) => t.type === 'refund'),
        'a refund',
      );
      expect(must(nmi.calls[0], 'nmi.calls[0]').orderid).toBe(
        fromPublicId('transaction', refund.id),
      );

      const over = await reverse('refund', saleTxn.id, { ...reason, amount: '40.00' });
      expect(over.status).toBe(409);
      expect(over.body.error.code).toBe('REFUND_EXCEEDS_SALE');
      expect(nmi.calls).toHaveLength(1);

      const rest = await reverse('refund', saleTxn.id, reason);
      expect(rest.status).toBe(201);
      expect((rest.body as Order).status).toBe('refunded');
      expect(nmi.calls[1]).toMatchObject({ type: 'refund', amount: '39.99' });
      expect(await events(order.id)).toEqual(expect.arrayContaining(['refund.approved']));
    });

    it('refunds once for a repeated request', async () => {
      const order = await approvedOrder();
      const idem = uuidv7();
      await reverse('refund', sale(order).id, { ...reason, amount: '5.00' }, shop.key, idem);
      const again = await reverse(
        'refund',
        sale(order).id,
        { ...reason, amount: '5.00' },
        shop.key,
        idem,
      );
      expect(again.status).toBe(201);
      expect((again.body as Order).transactions.filter((t) => t.type === 'refund')).toHaveLength(1);
      expect(nmi.calls).toHaveLength(1);
    });

    it('needs a known reason', async () => {
      const order = await approvedOrder();
      const res = await reverse('refund', sale(order).id, { reason_code: 'because_i_said_so' });
      expect(res.status).toBe(400);
      expect(res.body.error.code).toBe('REASON_CODE_NOT_FOUND');
      expect(nmi.calls).toHaveLength(0);
    });

    it('voids a sale (NMI answers with the sale id), then refuses a second void or a refund', async () => {
      const order = await approvedOrder(2);
      const saleTxn = sale(order);

      const voided = await reverse('void', saleTxn.id, reason);
      expect(voided.status).toBe(201);
      expect((voided.body as Order).status).toBe('voided');
      const voidTxn = must(
        (voided.body as Order).transactions.find((t) => t.type === 'void'),
        'a void',
      );
      expect(voidTxn.status).toBe('approved');
      expect(nmi.calls[0]).toMatchObject({ type: 'void' });

      const again = await reverse('void', saleTxn.id, reason);
      expect(again.status).toBe(409);
      expect(again.body.error.code).toBe('NOT_VOIDABLE');
      const refund = await reverse('refund', saleTxn.id, reason);
      expect(refund.status).toBe(409);
      expect(nmi.calls).toHaveLength(1);
    });

    it("won't void a sale that was partly refunded", async () => {
      const order = await approvedOrder();
      await reverse('refund', sale(order).id, { ...reason, amount: '1.00' });
      const res = await reverse('void', sale(order).id, reason);
      expect(res.status).toBe(409);
      expect(res.body.error.code).toBe('NOT_VOIDABLE');
      expect(nmi.calls).toHaveLength(1);
    });

    it("records a refused void as failed, with NMI's message", async () => {
      const order = await approvedOrder();
      nmi.answer = () =>
        'response=3&responsetext=Only transactions pending settlement can be voided REFID:1&response_code=300';
      const res = await reverse('void', sale(order).id, reason);
      expect(res.status).toBe(409);
      expect(res.body.error.code).toBe('VOID_FAILED');
      expect(res.body.error.message).toMatch(/pending settlement/);
    });

    it('leaves a refund with no answer unknown (202), writes its event, and never re-sends it', async () => {
      const order = await approvedOrder();
      nmi.answer = () => DROP;
      const idem = uuidv7();
      const res = await reverse(
        'refund',
        sale(order).id,
        { ...reason, amount: '5.00' },
        shop.key,
        idem,
      );
      expect(res.status).toBe(202);
      const refund = must(
        (res.body as Order).transactions.find((t) => t.type === 'refund'),
        'a refund',
      );
      expect(refund.status).toBe('unknown');
      expect(await events(order.id)).toContain('transaction.unknown');

      // the unknown refund still counts against the cap: at most 44.99 can be refunded now
      const tooMuch = await reverse('refund', sale(order).id, { ...reason, amount: '45.00' });
      expect(tooMuch.status).toBe(409);
      const again = await reverse(
        'refund',
        sale(order).id,
        { ...reason, amount: '5.00' },
        shop.key,
        idem,
      );
      expect(again.status).toBe(202);
      expect(nmi.calls).toHaveLength(1);
    });

    it("can't see, refund or void another client's sale", async () => {
      const order = await approvedOrder();
      const theirKey = otherShop.key;
      const read = await request(app)
        .get(`/v1/orders/${order.id}`)
        .set('Authorization', `Bearer ${theirKey}`);
      expect(read.status).toBe(404);
      for (const kind of ['refund', 'void'] as const) {
        const res = await reverse(kind, sale(order).id, reason, theirKey);
        expect(res.status).toBe(404);
      }
      expect(nmi.calls).toHaveLength(0);
    });
  });
});
