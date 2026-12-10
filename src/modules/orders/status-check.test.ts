import { sql } from 'kysely';
import request from 'supertest';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';

import { adminDb, appDb } from '../../../test/setup/factories.js';
import {
  DROP,
  type FakeNmi,
  fakeVgs,
  NEVER_ARRIVED,
  type PaymentsClient,
  seedPaymentsClient,
  startFakeNmi,
} from '../../../test/setup/payments.js';
import { createApp } from '../../api/app.js';
import type { Ctx } from '../../platform/context.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { createLogger } from '../../platform/logger.js';
import { fromPublicId, toPublicId } from '../../platform/public-id.js';
import { checkPaymentStatuses, type StatusCheckOptions } from './service.js';

// The status checker (M6): payments with no answer are looked up in NMI and recorded.
// It never sends money: after every check, the fake NMI must have had no new transact call.

type Txn = {
  id: string;
  type: string;
  status: string;
  decline_code: string | null;
  refundable_amount: string | null;
};
type Order = { id: string; status: string; transactions: Txn[] };

function must<T>(value: T | undefined, what: string): T {
  if (value === undefined) {
    throw new Error(`expected ${what}`);
  }
  return value;
}

// no waiting: every unresolved row is checked now; nothing found counts as never sent
const NOW: StatusCheckOptions = {
  unknownAfterMs: 0,
  pendingAfterMs: 0,
  notSentAfterMs: 0,
  limit: 50,
};

describe('payment status checker', () => {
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
  });

  const ctxFor = (client: PaymentsClient): Ctx => ({
    clientId: client.clientId,
    actor: { type: 'system' },
    requestId: uuidv7(),
    log: createLogger('silent'),
  });
  // runs the checker and proves it sent no money
  const check = async (client = shop, options = NOW) => {
    const sentBefore = nmi.calls.length;
    const summary = await checkPaymentStatuses({ db }, ctxFor(client), options);
    expect(nmi.calls.length).toBe(sentBefore);
    return summary;
  };
  const card = () => ({
    number: `tok_sandbox_${uuidv7().replace(/-/g, '')}`,
    exp_month: 10,
    exp_year: 2030,
    cvv: `tok_sandbox_cvv${uuidv7().replace(/-/g, '')}`,
  });
  const placeOrder = (quantity = 1, client = shop) =>
    request(app)
      .post('/v1/orders')
      .set('Authorization', `Bearer ${client.key}`)
      .set('Idempotency-Key', uuidv7())
      .send({
        campaign_id: client.campaignId,
        currency: 'USD',
        items: [{ offer_id: client.offerId, quantity }],
        customer: { email: `buyer+${uuidv7()}@example.com`, first_name: 'T', last_name: 'B' },
        billing_address: {
          line1: '1 Main St',
          city: 'Austin',
          postal_code: '78701',
          country: 'US',
        },
        payment: { type: 'card', card: card() },
      });
  const reverse = (kind: 'refund' | 'void', txnId: string, body: object = {}) =>
    request(app)
      .post(`/v1/transactions/${txnId}/${kind}`)
      .set('Authorization', `Bearer ${shop.key}`)
      .set('Idempotency-Key', uuidv7())
      .send({ reason_code: 'customer_request', ...body });
  const getOrder = async (id: string, client = shop) => {
    const res = await request(app)
      .get(`/v1/orders/${id}`)
      .set('Authorization', `Bearer ${client.key}`);
    expect(res.status).toBe(200);
    return res.body as Order;
  };
  const ofType = (order: Order, type: string) =>
    must(
      order.transactions.find((t) => t.type === type),
      `a ${type}`,
    );
  // a sale whose answer was lost (NMI did it), for the shop
  const unknownOrder = async (quantity = 1) => {
    nmi.answer = () => DROP;
    const res = await placeOrder(quantity);
    expect(res.status).toBe(202);
    nmi.reset();
    return res.body as Order;
  };
  const approvedOrder = async () => {
    const res = await placeOrder();
    expect(res.status).toBe(201);
    nmi.reset();
    return res.body as Order;
  };
  const row = (publicId: string) =>
    admin
      .selectFrom('sales.transactions')
      .select(['status', 'provider_txn_id', 'failure_source', 'resolved_by'])
      .where('id', '=', fromPublicId('transaction', publicId))
      .executeTakeFirstOrThrow();
  const events = (orderPublicId: string) =>
    admin
      .selectFrom('platform.events')
      .select('event_type')
      .where('order_id', '=', fromPublicId('order', orderPublicId))
      .orderBy('seq')
      .execute()
      .then((rows) => rows.map((r) => r.event_type));

  describe('sales', () => {
    it('records a sale NMI approved after the answer was lost, and approves the order', async () => {
      const order = await unknownOrder();
      const txn = ofType(order, 'sale');
      expect(txn.status).toBe('unknown');

      const summary = await check();
      expect(summary).toMatchObject({ resolved: 1, needsReview: 0, errors: 0 });
      // looked up by our id, which is NMI's order_id
      expect(nmi.queries).toEqual([
        expect.objectContaining({ order_id: fromPublicId('transaction', txn.id) }),
      ]);
      const after = await getOrder(order.id);
      expect(after.status).toBe('approved');
      expect(ofType(after, 'sale').status).toBe('approved');
      expect(await row(txn.id)).toMatchObject({
        provider_txn_id: expect.stringMatching(/^\d+$/) as unknown,
        resolved_by: 'reconciliation',
      });
      expect(await events(order.id)).toEqual(
        expect.arrayContaining(['transaction.unknown', 'transaction.approved', 'order.approved']),
      );
    });

    it('records a lost decline as declined, and never cascades it', async () => {
      nmi.answer = () => DROP;
      const res = await placeOrder();
      expect(res.status).toBe(202);
      // in NMI's ledger, the bank declined it
      const order = res.body as Order;
      const record = must(
        nmi.records.find(
          (r) => r.order_id === fromPublicId('transaction', ofType(order, 'sale').id),
        ),
        'the NMI record',
      );
      record.condition = 'failed';
      record.actions[0] = {
        ...must(record.actions[0], 'the sale action'),
        success: '0',
        response_code: '200',
        response_text: 'DECLINE',
      };
      nmi.reset();

      await check();
      const after = await getOrder(order.id);
      expect(after.status).toBe('declined');
      expect(after.transactions).toHaveLength(1);
      expect(ofType(after, 'sale')).toMatchObject({
        status: 'declined',
        decline_code: 'generic_decline',
      });
    });

    it('waits while NMI has no record, then records it as never sent', async () => {
      nmi.answer = () => NEVER_ARRIVED;
      const res = await placeOrder();
      expect(res.status).toBe(202);
      const order = res.body as Order;
      nmi.reset();

      const early = await check(shop, { ...NOW, notSentAfterMs: 60 * 60_000 });
      expect(early).toMatchObject({ resolved: 0, waiting: 1 });
      expect(ofType(await getOrder(order.id), 'sale').status).toBe('unknown');

      await check();
      const after = await getOrder(order.id);
      expect(after.status).toBe('failed');
      expect(await row(ofType(order, 'sale').id)).toMatchObject({
        status: 'failed',
        failure_source: 'not_sent',
      });
    });

    it('leaves a payment with two NMI records for a person to look at', async () => {
      const order = await unknownOrder();
      const ours = fromPublicId('transaction', ofType(order, 'sale').id);
      const record = must(
        nmi.records.find((r) => r.order_id === ours),
        'the NMI record',
      );
      nmi.records.push({ ...record, transaction_id: '99999999' });

      const summary = await check();
      expect(summary).toMatchObject({ resolved: 0, needsReview: 1 });
      expect(ofType(await getOrder(order.id), 'sale').status).toBe('unknown');
      // tidy: without the duplicate, it resolves
      nmi.records.pop();
      expect(await check()).toMatchObject({ resolved: 1 });
    });

    it('leaves the payment as it is when NMI answers something it cannot read', async () => {
      const order = await unknownOrder();
      nmi.queryAnswer = '<html>502 Bad Gateway</html>';

      const summary = await check();
      expect(summary).toMatchObject({ resolved: 0, errors: 1 });
      expect(ofType(await getOrder(order.id), 'sale').status).toBe('unknown');
      nmi.queryAnswer = null;
      expect(await check()).toMatchObject({ resolved: 1 });
    });

    it('resolves a payment left pending when the database failed after NMI approved it', async () => {
      // the database refuses to record this one order's answer (7 items: a unique amount)
      await sql`
        CREATE OR REPLACE FUNCTION public.test_fail_after_answer() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN RAISE EXCEPTION 'database down'; END $$`.execute(admin);
      await sql`
        CREATE TRIGGER fail_after_answer BEFORE UPDATE ON sales.transactions
        FOR EACH ROW WHEN (OLD.status = 'pending' AND OLD.amount = 34993)
        EXECUTE FUNCTION public.test_fail_after_answer()`.execute(admin);
      let res;
      try {
        res = await placeOrder(7);
      } finally {
        await sql`DROP TRIGGER IF EXISTS fail_after_answer ON sales.transactions`.execute(admin);
      }
      expect(res.status).toBe(500);
      expect(nmi.calls).toHaveLength(1); // NMI approved it; we never recorded the answer
      const stuck = await admin
        .selectFrom('sales.transactions')
        .select(['id', 'order_id', 'status'])
        .where('amount', '=', 34993)
        .executeTakeFirstOrThrow();
      expect(stuck.status).toBe('pending');
      nmi.reset();

      // a live call may still be running: not checked before pendingAfterMs
      expect(await check(shop, { ...NOW, pendingAfterMs: 60 * 60_000 })).toMatchObject({
        checked: 0,
      });
      expect(await check()).toMatchObject({ resolved: 1 });
      const order = await getOrder(toPublicId('order', stuck.order_id));
      expect(order.status).toBe('approved');
    });

    it('changes nothing when a late live answer is recorded while it asks NMI', async () => {
      const order = await unknownOrder();
      const txnId = fromPublicId('transaction', ofType(order, 'sale').id);
      // meanwhile, the row gets its answer another way (recorded as declined)
      nmi.beforeQuery = async () => {
        await admin
          .updateTable('sales.transactions')
          .set({ status: 'declined', failure_source: 'issuer', decline_code: 'generic_decline' })
          .where('id', '=', txnId)
          .execute();
      };
      const before = (await events(order.id)).length;

      expect(await check()).toMatchObject({ checked: 1, resolved: 0 });
      expect(ofType(await getOrder(order.id), 'sale').status).toBe('declined');
      expect(await events(order.id)).toHaveLength(before);
    });

    it("never touches another client's payments", async () => {
      const order = await unknownOrder();
      const summary = await check(otherShop);
      expect(summary.checked).toBe(0);
      expect(nmi.queries).toHaveLength(0);
      expect(ofType(await getOrder(order.id), 'sale').status).toBe('unknown');
      await check(); // tidy: resolve it for the shop
    });
  });

  describe('refunds and voids', () => {
    it('records a lost refund NMI made, and the order becomes refunded', async () => {
      const order = await approvedOrder();
      nmi.answer = () => DROP;
      const res = await reverse('refund', ofType(order, 'sale').id);
      expect(res.status).toBe(202);
      nmi.reset();

      await check();
      const after = await getOrder(order.id);
      expect(after.status).toBe('refunded');
      expect(ofType(after, 'refund').status).toBe('approved');
      expect(ofType(after, 'sale').refundable_amount).toBe('0.00');
    });

    it('frees the refund amount when the refund never reached NMI', async () => {
      const order = await approvedOrder();
      const saleId = ofType(order, 'sale').id;
      nmi.answer = () => NEVER_ARRIVED;
      expect((await reverse('refund', saleId, { amount: '10.00' })).status).toBe(202);
      nmi.reset();

      await check();
      const after = await getOrder(order.id);
      expect(ofType(after, 'refund').status).toBe('failed');
      expect(after.status).toBe('approved');
      expect(ofType(after, 'sale').refundable_amount).toBe('49.99');
      // the whole amount can be refunded again
      expect((await reverse('refund', saleId)).status).toBe(201);
    });

    it("records a lost void, found as an action on the sale's NMI record", async () => {
      const order = await approvedOrder();
      const sale = ofType(order, 'sale');
      nmi.answer = () => DROP;
      expect((await reverse('void', sale.id)).status).toBe(202);
      nmi.reset();

      await check();
      // a void is looked up by the sale's NMI id, not by its own id
      const saleRow = await row(sale.id);
      expect(nmi.queries).toEqual([
        expect.objectContaining({ transaction_id: saleRow.provider_txn_id }),
      ]);
      const after = await getOrder(order.id);
      expect(after.status).toBe('voided');
      const voidTxn = ofType(after, 'void');
      expect(voidTxn.status).toBe('approved');
      expect((await row(voidTxn.id)).provider_txn_id).toBe(saleRow.provider_txn_id);
    });

    it('records a void NMI refused (answer lost) as failed, and the sale stays refundable', async () => {
      const order = await approvedOrder();
      const sale = ofType(order, 'sale');
      nmi.answer = () => DROP;
      expect((await reverse('void', sale.id)).status).toBe(202);
      // NMI refused it: in its ledger the void action failed and the sale is untouched
      const providerTxnId = (await row(sale.id)).provider_txn_id;
      const record = must(
        nmi.records.find((r) => r.transaction_id === providerTxnId),
        'the NMI record',
      );
      record.condition = 'pendingsettlement';
      const voidAction = must(record.actions.at(-1), 'the void action');
      Object.assign(voidAction, {
        success: '0',
        response_code: '300',
        response_text: 'Only transactions pending settlement can be voided',
      });
      nmi.reset();

      await check();
      const after = await getOrder(order.id);
      expect(ofType(after, 'void').status).toBe('failed');
      expect(after.status).toBe('approved');
      expect(ofType(after, 'sale').refundable_amount).toBe('49.99');
    });
  });
});
