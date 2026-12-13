import request from 'supertest';
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it } from 'vitest';

import { adminDb, appDb } from '../../../test/setup/factories.js';
import {
  addRecurringCampaign,
  defaultNmiAnswer,
  DROP,
  type FakeNmi,
  type FakeRecord,
  fakeVgs,
  type NmiCall,
  type PaymentsClient,
  seedPaymentsClient,
  startFakeNmi,
  type TestCycle,
} from '../../../test/setup/payments.js';
import { NMI_DECLINES } from '../../adapters/nmi/map-response.js';
import { createApp } from '../../api/app.js';
import type { Ctx } from '../../platform/context.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { createLogger } from '../../platform/logger.js';
import { fromPublicId } from '../../platform/public-id.js';
import { syncProviderAccounts } from '../provider-sync/service.js';
import { checkPaymentStatuses, REBILL_RETRY_DAYS, runRebills } from './service.js';

// The rebill engine (M7 step 3): due subscriptions billed on the saved card, one order per
// cycle, as merchant-initiated recurring charges. Never twice.

type Txn = { id: string; type: string; status: string };
type Order = {
  id: string;
  order_type?: string;
  status: string;
  total_amount: string;
  customer: { id: string };
  transactions: Txn[];
};
type Subscription = {
  id: string;
  status: string;
  retry: { attempt_no: number; run_at: string } | null;
  current_cycle_no: number;
  next_bill_at: string | null;
  next_amount: string | null;
  last_mid_id: string | null;
  cancelled_by: string | null;
};

const DAY = 24 * 60 * 60_000;
const TRIAL_THEN_MONTHLY: TestCycle[] = [
  { price: 495, daysToNext: 14, trial: true },
  { price: 4999, daysToNext: 30, repeating: true },
];
const rebillCalls = (nmi: FakeNmi) => nmi.calls.filter((c) => c.initiated_by === 'merchant');

describe('rebills', () => {
  let db: Db;
  let admin: Db;
  let nmi: FakeNmi;
  let vgs: ReturnType<typeof fakeVgs>;
  let app: ReturnType<typeof createApp>;
  let shop: PaymentsClient;
  let club: { campaignId: string; offerId: string };

  beforeAll(async () => {
    db = appDb();
    admin = adminDb();
    nmi = await startFakeNmi();
    vgs = fakeVgs(nmi.url);
    app = createApp({ db, logger: createLogger('silent'), vgs });
    shop = await seedPaymentsClient(admin, nmi.url);
    club = await addRecurringCampaign(admin, shop, TRIAL_THEN_MONTHLY, 'trial_then_recurring');
  });
  afterAll(async () => {
    await nmi.close();
    await db.destroy();
    await admin.destroy();
  });
  beforeEach(async () => {
    nmi.reset();
    // every test starts with nothing due: earlier tests' subscriptions are moved far ahead
    await admin
      .updateTable('sales.subscriptions')
      .set({ next_bill_at: new Date(Date.now() + 365 * DAY) })
      .where('client_id', '=', shop.clientId)
      .where('status', '=', 'active')
      .execute();
  });

  const ctx = (): Ctx => ({
    clientId: shop.clientId,
    actor: { type: 'system' },
    requestId: uuidv7(),
    log: createLogger('silent'),
  });
  const rebill = () => runRebills({ db, vgs }, ctx());
  const api = (path: string) => request(app).get(path).set('Authorization', `Bearer ${shop.key}`);
  const newSubscription = async (campaign = club) => {
    const res = await request(app)
      .post('/v1/orders')
      .set('Authorization', `Bearer ${shop.key}`)
      .set('Idempotency-Key', uuidv7())
      .send({
        campaign_id: campaign.campaignId,
        currency: 'USD',
        items: [{ offer_id: campaign.offerId, quantity: 1 }],
        customer: { email: `buyer+${uuidv7()}@example.com`, first_name: 'Ann', last_name: 'Lee' },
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
    const order = res.body as Order;
    expect(order.status).toBe('approved');
    const list = await api(`/v1/subscriptions?customer_id=${order.customer.id}`);
    const sub = (list.body as { data: Subscription[] }).data[0] as Subscription;
    return { order, sub, internalId: fromPublicId('subscription', sub.id) ?? '' };
  };
  const makeDue = (internalId: string) =>
    admin
      .updateTable('sales.subscriptions')
      .set({ next_bill_at: new Date(Date.now() - 60_000) })
      .where('id', '=', internalId)
      .execute();
  const subscription = async (id: string) =>
    (await api(`/v1/subscriptions/${id}`)).body as Subscription;
  const cycleOrders = (internalId: string) =>
    admin
      .selectFrom('sales.orders')
      .select(['id', 'order_type', 'cycle_no', 'status', 'total_amount', 'parent_order_id'])
      .where('subscription_id', '=', internalId)
      .orderBy('cycle_no')
      .execute();
  // the rebill charges (the first order's sale has no subscription_id)
  const rebillTxns = (internalId: string) =>
    admin
      .selectFrom('sales.transactions')
      .selectAll()
      .where('subscription_id', '=', internalId)
      .orderBy('created_at')
      .execute();
  const subEvents = async (internalId: string) =>
    (
      await admin
        .selectFrom('platform.events')
        .select('event_type')
        .where('entity_id', '=', internalId)
        .orderBy('seq')
        .execute()
    ).map((e) => e.event_type);
  // answers every rebill (merchant-initiated) with a decline (NMI's response_code: 200 a
  // plain decline, 202 insufficient funds, 261 stop recurring, 264 retry in a few days, …)
  const declineRebills = (code = '200') => {
    nmi.answer = (call: NmiCall) =>
      call.initiated_by === 'merchant'
        ? `response=2&responsetext=DECLINE&response_code=${code}&transactionid=9${call.orderid ?? ''}`
        : defaultNmiAnswer(call);
  };
  const retries = (internalId: string) =>
    admin
      .selectFrom('sales.retry_schedules as r')
      .innerJoin('sales.orders as o', 'o.id', 'r.order_id')
      .select(['r.attempt_no', 'r.status', 'r.skip_reason', 'r.result_transaction_id', 'r.run_at'])
      .where('o.subscription_id', '=', internalId)
      .orderBy('r.attempt_no')
      .execute();
  const daysAhead = (iso: string | null | undefined) =>
    Math.round((Date.parse(iso ?? '') - Date.now()) / DAY);

  it('bills a due subscription on the saved card as a recurring merchant charge, and moves it on', async () => {
    const { order, sub, internalId } = await newSubscription();
    await makeDue(internalId);
    const before = Date.now();
    const summary = await rebill();
    expect(summary).toMatchObject({ due: 1, approved: 1 });

    // what NMI was sent: the saved card, no CVV, linked to the first sale, flagged recurring
    const [call] = rebillCalls(nmi);
    const firstSale = nmi.records.find(
      (r) => r.order_id === fromPublicId('transaction', order.transactions[0]?.id ?? ''),
    ) as FakeRecord;
    expect(call).toMatchObject({
      type: 'sale',
      amount: '49.99',
      initiated_by: 'merchant',
      stored_credential_indicator: 'used',
      billing_method: 'recurring',
      initial_transaction_id: firstSale.transaction_id,
      processor_id: 'ccprocessora',
      first_name: 'Ann',
      zip: '78701',
    });
    expect(call?.cvv).toBeUndefined();
    expect(call?.ccnumber).toMatch(/^tok_sandbox_/);
    // the subscription's first sale (customer-initiated, at checkout) started the sequence
    const checkout = nmi.calls.find((c) => c.orderid === firstSale.order_id);
    expect(checkout).toMatchObject({
      initiated_by: 'customer',
      stored_credential_indicator: 'stored',
      billing_method: 'initial_recurring',
    });

    // one order for cycle 1, paid, linked to the first order
    const orders = await cycleOrders(internalId);
    expect(orders).toEqual([
      expect.objectContaining({ cycle_no: 0, order_type: 'subscription_initial' }),
      expect.objectContaining({
        cycle_no: 1,
        order_type: 'rebill',
        status: 'approved',
        total_amount: 4999,
        parent_order_id: fromPublicId('order', order.id),
      }),
    ]);
    const [txn] = await rebillTxns(internalId);
    expect(txn).toMatchObject({
      charge_role: 'rebill',
      initiated_by: 'merchant',
      cof_type: 'mit_recurring',
      is_cvv_sent: false,
      source: 'scheduler',
      attempt_no: 1,
      status: 'approved',
      initial_provider_txn_id_sent: firstSale.transaction_id,
    });

    // the subscription is on cycle 1; the next bill is 30 days from now, same price
    const after = await subscription(sub.id);
    expect(after).toMatchObject({ status: 'active', current_cycle_no: 1, next_amount: '49.99' });
    const next = Date.parse(after.next_bill_at ?? '');
    expect(next).toBeGreaterThanOrEqual(before + 30 * DAY - 60_000);
    expect(next).toBeLessThanOrEqual(Date.now() + 30 * DAY + 60_000);
    expect(await subEvents(internalId)).toEqual(['subscription.created', 'subscription.rebilled']);

    // the rebill order shows in the API like any order
    const rebillOrderId = orders[1]?.id ?? '';
    const shown = await api(`/v1/orders?customer_id=${order.customer.id}`);
    expect((shown.body as { data: Order[] }).data).toHaveLength(2);
    expect(rebillOrderId).not.toBe('');

    // nothing more is due: the next run sends nothing
    nmi.reset();
    expect(await rebill()).toMatchObject({ due: 0 });
    expect(nmi.calls).toHaveLength(0);
  });

  it('bills a repeating cycle again and again, and completes after the last cycle', async () => {
    const { internalId, sub } = await newSubscription();
    for (const cycle of [1, 2, 3]) {
      await makeDue(internalId);
      await rebill();
      expect((await subscription(sub.id)).current_cycle_no).toBe(cycle);
    }
    expect((await cycleOrders(internalId)).map((o) => [o.cycle_no, o.total_amount])).toEqual([
      [0, 495],
      [1, 4999],
      [2, 4999],
      [3, 4999],
    ]);

    const prepaid = await addRecurringCampaign(
      admin,
      shop,
      [{ price: 9900, daysToNext: 90 }, { price: 8900 }],
      'prepaid',
    );
    const last = await newSubscription(prepaid);
    await makeDue(last.internalId);
    await rebill();
    expect(await subscription(last.sub.id)).toMatchObject({
      status: 'completed',
      current_cycle_no: 1,
      next_bill_at: null,
      next_amount: null,
    });
    expect(await subEvents(last.internalId)).toEqual([
      'subscription.created',
      'subscription.rebilled',
      'subscription.completed',
    ]);
  });

  it('bills nothing that is not due, paused or cancelled', async () => {
    const notDue = await newSubscription();
    const paused = await newSubscription();
    const cancelled = await newSubscription();
    for (const s of [paused, cancelled]) {
      await makeDue(s.internalId);
    }
    await admin
      .updateTable('sales.subscriptions')
      .set({ status: 'paused', paused_at: new Date() })
      .where('id', '=', paused.internalId)
      .execute();
    await admin
      .updateTable('sales.subscriptions')
      .set({ status: 'cancelled', cancelled_at: new Date(), next_bill_at: null })
      .where('id', '=', cancelled.internalId)
      .execute();
    expect(await rebill()).toMatchObject({ due: 0 });
    expect(rebillCalls(nmi)).toHaveLength(0);
    expect((await subscription(notDue.sub.id)).current_cycle_no).toBe(0);
  });

  it('a paused subscription resumes by itself at resume_at, and is billed if due', async () => {
    const { internalId, sub } = await newSubscription();
    await admin
      .updateTable('sales.subscriptions')
      .set({
        status: 'paused',
        paused_at: new Date(Date.now() - DAY),
        paused_until: new Date(Date.now() - 60_000),
        next_bill_at: new Date(Date.now() - 2 * DAY),
      })
      .where('id', '=', internalId)
      .execute();
    expect(await rebill()).toMatchObject({ resumed: 1, due: 1, approved: 1 });
    expect(await subscription(sub.id)).toMatchObject({ status: 'active', current_cycle_no: 1 });
    expect(await subEvents(internalId)).toEqual([
      'subscription.created',
      'subscription.resumed',
      'subscription.rebilled',
    ]);
  });

  it('a rebill with no answer is never sent again; the status checker settles it later', async () => {
    const { internalId, sub } = await newSubscription();
    await makeDue(internalId);
    nmi.answer = (call: NmiCall) =>
      call.initiated_by === 'merchant' ? DROP : defaultNmiAnswer(call);
    expect(await rebill()).toMatchObject({ unknown: 1 });
    expect((await cycleOrders(internalId))[1]?.status).toBe('pending');

    // still due, but its cycle has an order waiting: nothing is sent, however often it runs
    nmi.reset();
    for (let i = 0; i < 3; i += 1) {
      expect(await rebill()).toMatchObject({ due: 1, skipped: 1 });
    }
    expect(nmi.calls).toHaveLength(0);
    expect((await subscription(sub.id)).current_cycle_no).toBe(0);

    // NMI did charge it: the status checker finds it, and the subscription moves on
    await checkPaymentStatuses({ db }, ctx(), {
      unknownAfterMs: 0,
      pendingAfterMs: 0,
      notSentAfterMs: 0,
      limit: 50,
    });
    expect(nmi.calls).toHaveLength(0);
    expect(await subscription(sub.id)).toMatchObject({ status: 'active', current_cycle_no: 1 });
    expect((await cycleOrders(internalId))[1]?.status).toBe('approved');
  });

  it('two runs at the same moment charge a subscription once', async () => {
    const { internalId } = await newSubscription();
    await makeDue(internalId);
    const [a, b] = await Promise.all([rebill(), rebill()]);
    expect(a.approved + b.approved).toBe(1);
    expect(rebillCalls(nmi)).toHaveLength(1);
    expect((await cycleOrders(internalId)).filter((o) => o.cycle_no === 1)).toHaveLength(1);
  });

  it('a blocked customer is not charged: the order is rejected and the subscription cancelled', async () => {
    const { order, internalId, sub } = await newSubscription();
    await admin
      .updateTable('crm.customers')
      .set({ status: 'blocked' })
      .where('id', '=', fromPublicId('customer', order.customer.id) ?? '')
      .execute();
    await makeDue(internalId);
    expect(await rebill()).toMatchObject({ rejected: 1 });
    expect(rebillCalls(nmi)).toHaveLength(0);
    expect((await cycleOrders(internalId))[1]?.status).toBe('rejected');
    expect(await subscription(sub.id)).toMatchObject({
      status: 'cancelled',
      cancelled_by: 'blocklist',
      next_bill_at: null,
    });
  });

  it('a saved card that can no longer be charged fails the rebill without sending it', async () => {
    const { internalId, sub } = await newSubscription();
    const { payment_method_id } = await admin
      .selectFrom('sales.subscriptions')
      .select('payment_method_id')
      .where('id', '=', internalId)
      .executeTakeFirstOrThrow();
    await admin
      .updateTable('crm.payment_methods')
      .set({ status: 'expired' })
      .where('id', '=', payment_method_id)
      .execute();
    await makeDue(internalId);
    expect(await rebill()).toMatchObject({ failed: 1 });
    expect(rebillCalls(nmi)).toHaveLength(0);
    expect((await cycleOrders(internalId))[1]?.status).toBe('failed');
    expect((await subscription(sub.id)).status).toBe('failed');
  });

  it('charges the last MID while it is active, else another active MID of the campaign', async () => {
    const { internalId, sub } = await newSubscription();
    const lastMid = (await subscription(sub.id)).last_mid_id;
    await admin
      .updateTable('merchant.mids')
      .set({ status: 'inactive' })
      .where('id', '=', fromPublicId('mid', lastMid ?? '') ?? '')
      .execute();
    try {
      await makeDue(internalId);
      expect(await rebill()).toMatchObject({ approved: 1 });
      expect(rebillCalls(nmi)[0]?.processor_id).toBe('ccprocessorb');
      const after = await subscription(sub.id);
      expect(after.last_mid_id).not.toBe(lastMid);
    } finally {
      await admin
        .updateTable('merchant.mids')
        .set({ status: 'active' })
        .where('id', '=', fromPublicId('mid', lastMid ?? '') ?? '')
        .execute();
    }
  });

  describe('retries', () => {
    it('a declined rebill is retried on the same order after 1, 3 and 5 days, then stops', async () => {
      expect(REBILL_RETRY_DAYS).toEqual([1, 3, 5]);
      const { internalId, sub } = await newSubscription();
      await makeDue(internalId);
      declineRebills('202');

      for (const [i, days] of REBILL_RETRY_DAYS.entries()) {
        expect(await rebill()).toMatchObject({ declined: 1 });
        const now = await subscription(sub.id);
        expect(now).toMatchObject({
          status: 'active',
          current_cycle_no: 0,
          retry: { attempt_no: i + 2 },
        });
        expect(daysAhead(now.retry?.run_at)).toBe(days);
        expect(now.next_bill_at).toBe(now.retry?.run_at);
        // not due before its day
        expect(await rebill()).toMatchObject({ due: 0 });
        await makeDue(internalId);
      }
      expect(await rebill()).toMatchObject({ declined: 1 });
      expect(await subscription(sub.id)).toMatchObject({
        status: 'failed',
        retry: null,
        next_bill_at: null,
      });

      // four attempts, all on the one order of cycle 1, each linked to the one before
      const txns = await rebillTxns(internalId);
      expect(txns.map((t) => [t.attempt_no, t.status, t.decline_code])).toEqual([
        [1, 'declined', 'insufficient_funds'],
        [2, 'declined', 'insufficient_funds'],
        [3, 'declined', 'insufficient_funds'],
        [4, 'declined', 'insufficient_funds'],
      ]);
      expect(new Set(txns.map((t) => t.order_id)).size).toBe(1);
      expect(txns.slice(1).map((t) => t.retry_of_transaction_id)).toEqual(
        txns.slice(0, 3).map((t) => t.id),
      );
      expect((await retries(internalId)).map((r) => [r.attempt_no, r.status])).toEqual([
        [2, 'done'],
        [3, 'done'],
        [4, 'done'],
      ]);
      expect((await retries(internalId))[0]?.result_transaction_id).toBe(txns[1]?.id);
      expect(rebillCalls(nmi)).toHaveLength(4);
      const events = await subEvents(internalId);
      expect(events.filter((e) => e === 'subscription.retry_scheduled')).toHaveLength(3);
      expect(events.at(-1)).toBe('subscription.failed');
    });

    it('a retry that is approved moves the subscription on', async () => {
      const { internalId, sub } = await newSubscription();
      await makeDue(internalId);
      declineRebills();
      await rebill();
      nmi.reset();
      await makeDue(internalId);
      expect(await rebill()).toMatchObject({ approved: 1 });
      const after = await subscription(sub.id);
      expect(after).toMatchObject({ status: 'active', current_cycle_no: 1, retry: null });
      expect(daysAhead(after.next_bill_at)).toBe(30);
      expect((await cycleOrders(internalId))[1]?.status).toBe('approved');
    });

    it.each([
      ['261', 'stop_recurring'],
      ['252', 'lost_or_stolen_card'],
      ['223', 'expired_card'],
    ])('never retries NMI decline %s (%s): the subscription stops', async (code, declineCode) => {
      const { internalId, sub } = await newSubscription();
      await makeDue(internalId);
      declineRebills(code);
      expect(await rebill()).toMatchObject({ declined: 1 });
      expect(await subscription(sub.id)).toMatchObject({ status: 'failed', retry: null });
      expect(await retries(internalId)).toEqual([]);
      const failed = await admin
        .selectFrom('platform.events')
        .select('payload')
        .where('entity_id', '=', internalId)
        .where('event_type', '=', 'subscription.failed')
        .executeTakeFirstOrThrow();
      expect(failed.payload).toMatchObject({ reason: `declined: never retried: ${declineCode}` });
    });

    it('a "retry in a few days" decline waits at least 3 days, even for the first retry', async () => {
      const { internalId, sub } = await newSubscription();
      await makeDue(internalId);
      declineRebills('264');
      await rebill();
      expect(daysAhead((await subscription(sub.id)).retry?.run_at)).toBe(3);
    });

    it('a restart after the subscription stopped charges the same order again', async () => {
      const { internalId, sub } = await newSubscription();
      await makeDue(internalId);
      declineRebills('261');
      await rebill();
      nmi.reset();
      const restart = await request(app)
        .post(`/v1/subscriptions/${sub.id}/restart`)
        .set('Authorization', `Bearer ${shop.key}`)
        .set('Idempotency-Key', uuidv7())
        .send({ reason_code: 'customer_request', next_bill_at: new Date().toISOString() });
      expect(restart.status).toBe(200);
      expect(await rebill()).toMatchObject({ approved: 1 });
      const [first, second] = await rebillTxns(internalId);
      expect(second).toMatchObject({
        status: 'approved',
        attempt_no: 2,
        retry_of_transaction_id: first?.id,
        order_id: first?.order_id,
      });
      expect(await subscription(sub.id)).toMatchObject({ status: 'active', current_cycle_no: 1 });
    });

    it('cancelling while a retry waits: the retry is cancelled and nothing more is charged', async () => {
      const { internalId, sub } = await newSubscription();
      await makeDue(internalId);
      declineRebills();
      await rebill();
      const cancel = await request(app)
        .post(`/v1/subscriptions/${sub.id}/cancel`)
        .set('Authorization', `Bearer ${shop.key}`)
        .set('Idempotency-Key', uuidv7())
        .send({ reason_code: 'customer_request' });
      expect(cancel.body).toMatchObject({ status: 'cancelled', retry: null });
      expect(await retries(internalId)).toEqual([
        expect.objectContaining({ attempt_no: 2, status: 'cancelled' }),
      ]);
      nmi.reset();
      expect(await rebill()).toMatchObject({ due: 0 });
      expect(rebillCalls(nmi)).toHaveLength(0);
    });

    it('a decline NMI corrects to approved: the retry is dropped and the subscription moves on', async () => {
      const { internalId, sub } = await newSubscription();
      await makeDue(internalId);
      declineRebills();
      await rebill();
      const [txn] = await rebillTxns(internalId);
      const record = nmi.records.find((r) => r.order_id === txn?.id) as FakeRecord;
      Object.assign(record.actions[0] ?? {}, { success: '1', response_code: '100' });
      record.condition = 'pendingsettlement';
      nmi.reset();
      await syncProviderAccounts({ db }, ctx(), {
        firstRunLookbackMs: 60 * 60_000,
        lagMs: 0,
        pageSize: 500,
        maxPages: 20,
      });
      expect(nmi.calls).toHaveLength(0);
      expect(await subscription(sub.id)).toMatchObject({
        status: 'active',
        current_cycle_no: 1,
        retry: null,
      });
      expect(await retries(internalId)).toEqual([
        expect.objectContaining({ status: 'cancelled', skip_reason: 'paid meanwhile' }),
      ]);
    });

    describe('card network limits', () => {
      // a strict test limit on Visa (the fake card's brand), removed after each test
      let limitId = '';
      const addLimit = async (maxCount: number, counts: 'declines' | 'attempts') => {
        limitId = uuidv7();
        await admin
          .insertInto('ref.retry_limits')
          .values({
            id: limitId,
            network: 'visa',
            scope: 'card',
            window: '30 days',
            max_count: maxCount,
            counts,
            effective_on: new Date(Date.now() - DAY),
          })
          .execute();
      };
      afterEach(async () => {
        await admin.deleteFrom('ref.retry_limits').where('id', '=', limitId).execute();
      });

      it('no retry is scheduled when it would go past a limit', async () => {
        await addLimit(1, 'declines');
        const { internalId, sub } = await newSubscription();
        await makeDue(internalId);
        declineRebills();
        await rebill();
        expect(await subscription(sub.id)).toMatchObject({ status: 'failed', retry: null });
        const failed = await admin
          .selectFrom('platform.events')
          .select('payload')
          .where('entity_id', '=', internalId)
          .where('event_type', '=', 'subscription.failed')
          .executeTakeFirstOrThrow();
        expect(failed.payload).toMatchObject({
          reason: 'declined: visa limit: 1 declines in 30 days',
        });
      });

      it('a waiting retry is not sent if the card reached a limit meanwhile', async () => {
        const { internalId, sub } = await newSubscription();
        await makeDue(internalId);
        declineRebills();
        await rebill();
        expect((await subscription(sub.id)).retry).toMatchObject({ attempt_no: 2 });
        // meanwhile the card's attempts used up the limit (the first sale and the decline)
        await addLimit(2, 'attempts');
        nmi.reset();
        await makeDue(internalId);
        expect(await rebill()).toMatchObject({ failed: 1 });
        expect(rebillCalls(nmi)).toHaveLength(0);
        expect(await subscription(sub.id)).toMatchObject({ status: 'failed', retry: null });
        expect(await retries(internalId)).toEqual([
          expect.objectContaining({
            status: 'skipped',
            skip_reason: 'visa limit: 2 attempts in 30 days',
          }),
        ]);
      });
    });
  });

  it('every NMI decline maps to a decline code the database knows', async () => {
    const known = await admin.selectFrom('ref.decline_codes').select('code').execute();
    const codes = new Set(known.map((k) => k.code));
    for (const code of new Set(Object.values(NMI_DECLINES))) {
      expect(codes.has(code), code).toBe(true);
    }
  });
});
