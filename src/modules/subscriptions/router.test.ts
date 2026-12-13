import { sql } from 'kysely';
import request from 'supertest';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';

import { adminDb, appDb, createApiKey } from '../../../test/setup/factories.js';
import {
  addRecurringCampaign,
  type FakeNmi,
  type FakeRecord,
  fakeVgs,
  type PaymentsClient,
  seedPaymentsClient,
  startFakeNmi,
} from '../../../test/setup/payments.js';
import { createApp } from '../../api/app.js';
import type { Ctx } from '../../platform/context.js';
import type { Db } from '../../platform/db.js';
import { withClient } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { createLogger } from '../../platform/logger.js';
import { fromPublicId } from '../../platform/public-id.js';
import { syncProviderAccounts } from '../provider-sync/service.js';
import { nextCycleAfter, startSubscriptionInTx, stepForCycle } from './service.js';

// Subscriptions (M7, step 1): a paid first order of a recurring offer starts one.

type Order = {
  id: string;
  status: string;
  customer: { id: string };
  transactions: { id: string; type: string }[];
};
type Subscription = {
  id: string;
  status: string;
  customer_id: string;
  campaign_id: string;
  offer_id: string;
  origin_order_id: string;
  payment_method_id: string;
  quantity: number;
  current_cycle_no: number;
  next_bill_at: string | null;
  next_amount: string | null;
  last_mid_id: string | null;
  billing_plan: { cycle_no: number; price_amount: string; days_to_next: number | null }[];
  paused_at: string | null;
  resume_at: string | null;
  pause_reason_code: string | null;
  cancelled_at: string | null;
  cancelled_by: string | null;
  cancel_reason_code: string | null;
};

const DAY = 24 * 60 * 60_000;
const DECLINE = 'response=2&responsetext=DECLINE&response_code=200&transactionid=';
const TRIAL_THEN_MONTHLY = [
  { price: 495, daysToNext: 14, trial: true },
  { price: 4999, daysToNext: 30, repeating: true },
];

describe('subscriptions', () => {
  let db: Db;
  let admin: Db;
  let nmi: FakeNmi;
  let app: ReturnType<typeof createApp>;
  let shop: PaymentsClient;
  let otherShop: PaymentsClient;
  let club: { campaignId: string; offerId: string };

  beforeAll(async () => {
    db = appDb();
    admin = adminDb();
    nmi = await startFakeNmi();
    app = createApp({ db, logger: createLogger('silent'), vgs: fakeVgs(nmi.url) });
    shop = await seedPaymentsClient(admin, nmi.url);
    otherShop = await seedPaymentsClient(admin, nmi.url);
    club = await addRecurringCampaign(admin, shop, TRIAL_THEN_MONTHLY, 'trial_then_recurring');
  });
  afterAll(async () => {
    await nmi.close();
    await db.destroy();
    await admin.destroy();
  });
  beforeEach(() => {
    nmi.reset();
  });

  const get = (path: string, key = shop.key) =>
    request(app).get(path).set('Authorization', `Bearer ${key}`);
  const placeOrder = async (
    campaign: { campaignId: string; offerId: string },
    options: { client?: PaymentsClient; quantity?: number; email?: string } = {},
  ) => {
    const client = options.client ?? shop;
    const res = await request(app)
      .post('/v1/orders')
      .set('Authorization', `Bearer ${client.key}`)
      .set('Idempotency-Key', uuidv7())
      .send({
        campaign_id: campaign.campaignId,
        currency: 'USD',
        items: [{ offer_id: campaign.offerId, quantity: options.quantity ?? 1 }],
        customer: {
          email: options.email ?? `buyer+${uuidv7()}@example.com`,
          first_name: 'T',
          last_name: 'B',
        },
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
    return res.body as Order;
  };
  const subscriptionsOf = async (customerId: string, key = shop.key) =>
    (
      (await get(`/v1/subscriptions?customer_id=${customerId}`, key)).body as {
        data: Subscription[];
      }
    ).data;
  const createdEvents = (subscriptionId: string) =>
    admin
      .selectFrom('platform.events')
      .select('event_type')
      .where('entity_id', '=', fromPublicId('subscription', subscriptionId) ?? '')
      .execute();
  const originRow = (orderId: string) =>
    admin
      .selectFrom('sales.orders')
      .select(['subscription_id', 'cycle_no'])
      .where('id', '=', fromPublicId('order', orderId) ?? '')
      .executeTakeFirstOrThrow();

  it('a paid trial order starts its subscription: next bill after the trial, at the full price', async () => {
    const before = Date.now();
    const order = await placeOrder(club);
    expect(order.status).toBe('approved');

    const [sub] = await subscriptionsOf(order.customer.id);
    expect(sub).toMatchObject({
      status: 'active',
      campaign_id: club.campaignId,
      offer_id: club.offerId,
      origin_order_id: order.id,
      quantity: 1,
      current_cycle_no: 0,
      next_amount: '49.99',
    });
    expect(sub?.payment_method_id).toMatch(/^pm_/);
    expect(sub?.last_mid_id).toMatch(/^mid_/);
    const due = Date.parse(sub?.next_bill_at ?? '');
    expect(due).toBeGreaterThanOrEqual(before + 14 * DAY - 60_000);
    expect(due).toBeLessThanOrEqual(Date.now() + 14 * DAY + 60_000);
    expect(sub?.billing_plan).toEqual([
      { cycle_no: 0, price_amount: '4.95', days_to_next: 14, is_repeating: false, is_trial: true },
      { cycle_no: 1, price_amount: '49.99', days_to_next: 30, is_repeating: true, is_trial: false },
    ]);

    // the first order is cycle 0 of it
    expect(await originRow(order.id)).toEqual({
      subscription_id: fromPublicId('subscription', sub?.id ?? ''),
      cycle_no: 0,
    });
    expect(await createdEvents(sub?.id ?? '')).toEqual([{ event_type: 'subscription.created' }]);
    expect((await get(`/v1/subscriptions/${sub?.id ?? ''}`)).body).toEqual(sub);
  });

  it('charges the next amount for the quantity bought', async () => {
    const order = await placeOrder(club, { quantity: 2 });
    const [sub] = await subscriptionsOf(order.customer.id);
    expect(sub).toMatchObject({ quantity: 2, next_amount: '99.98' });
  });

  it('starts nothing for a one-time offer, or an offer with no next cycle', async () => {
    const oneTime = await placeOrder({ campaignId: shop.campaignId, offerId: shop.offerId });
    expect(oneTime.status).toBe('approved');
    expect(await subscriptionsOf(oneTime.customer.id)).toEqual([]);

    const single = await addRecurringCampaign(admin, shop, [{ price: 2500 }]);
    const order = await placeOrder(single);
    expect(order.status).toBe('approved');
    expect(await subscriptionsOf(order.customer.id)).toEqual([]);
    expect((await originRow(order.id)).subscription_id).toBeNull();
  });

  it('starts nothing for a declined order, and starts it once when NMI turns out to have approved it', async () => {
    nmi.answer = (call) => `${DECLINE}${call.orderid ?? ''}x`;
    const order = await placeOrder(club);
    nmi.reset(); // default answers again; the records stay
    expect(order.status).toBe('declined');
    expect(await subscriptionsOf(order.customer.id)).toEqual([]);

    // NMI actually approved the first try: the provider sync corrects it
    const record = nmi.records.find(
      (r) => r.order_id === fromPublicId('transaction', order.transactions[0]?.id ?? ''),
    ) as FakeRecord;
    Object.assign(record.actions[0] ?? {}, { success: '1', response_code: '100' });
    record.condition = 'pendingsettlement';
    const ctx: Ctx = {
      clientId: shop.clientId,
      actor: { type: 'system' },
      requestId: uuidv7(),
      log: createLogger('silent'),
    };
    const options = { firstRunLookbackMs: 60 * 60_000, lagMs: 0, pageSize: 500, maxPages: 20 };
    await syncProviderAccounts({ db }, ctx, options);
    await syncProviderAccounts({ db }, ctx, options);

    const subs = await subscriptionsOf(order.customer.id);
    expect(subs).toHaveLength(1);
    expect(subs[0]).toMatchObject({ status: 'active', origin_order_id: order.id });
    expect(await createdEvents(subs[0]?.id ?? '')).toHaveLength(1);
  });

  it('a second start for the same order returns the same subscription, without a second event', async () => {
    const order = await placeOrder(club);
    const [sub] = await subscriptionsOf(order.customer.id);
    const row = await admin
      .selectFrom('sales.subscriptions')
      .selectAll()
      .where('id', '=', fromPublicId('subscription', sub?.id ?? '') ?? '')
      .executeTakeFirstOrThrow();
    const ctx: Ctx = {
      clientId: shop.clientId,
      actor: { type: 'system' },
      requestId: uuidv7(),
      log: createLogger('silent'),
    };
    const again = await withClient(db, shop.clientId, (tx) =>
      startSubscriptionInTx(tx, ctx, {
        orderId: row.origin_order_id,
        orderItemId: row.origin_order_item_id,
        customerId: row.customer_id,
        campaignId: row.campaign_id,
        offerId: row.offer_id,
        quantity: row.quantity,
        paymentMethodId: row.payment_method_id,
        midId: row.last_mid_id,
      }),
    );
    expect(again).toBe(row.id);
    expect(await subscriptionsOf(order.customer.id)).toHaveLength(1);
    expect(await createdEvents(sub?.id ?? '')).toHaveLength(1);
  });

  it('keeps the price it was bought at when the offer changes later', async () => {
    const offer = await addRecurringCampaign(admin, shop, TRIAL_THEN_MONTHLY);
    const order = await placeOrder(offer);
    await admin
      .updateTable('catalog.offer_cycles')
      .set({ price_amount: 9999 })
      .where('offer_id', '=', fromPublicId('offer', offer.offerId) ?? '')
      .execute();
    const [sub] = await subscriptionsOf(order.customer.id);
    expect(sub?.next_amount).toBe('49.99');
    expect(sub?.billing_plan[1]?.price_amount).toBe('49.99');
  });

  it('filters by status; never shows another client’s subscription', async () => {
    const theirs = await placeOrder(
      await addRecurringCampaign(admin, otherShop, TRIAL_THEN_MONTHLY),
      { client: otherShop },
    );
    const [their] = await subscriptionsOf(theirs.customer.id, otherShop.key);
    expect(their?.status).toBe('active');

    expect(await subscriptionsOf(theirs.customer.id)).toEqual([]);
    const res = await get(`/v1/subscriptions/${their?.id ?? ''}`);
    expect(res.status).toBe(404);
    expect(res.body.error.code).toBe('SUBSCRIPTION_NOT_FOUND');

    const active = (await get('/v1/subscriptions?status=active&limit=200')).body as {
      data: Subscription[];
    };
    expect(active.data.length).toBeGreaterThan(0);
    expect(active.data.every((s) => s.status === 'active')).toBe(true);
    expect((await get('/v1/subscriptions?status=paused')).body.data).toEqual([]);
  });

  it('needs the subscriptions:read scope, and rejects bad input', async () => {
    const noScope = await createApiKey(admin, shop.clientId, ['orders:read']);
    expect((await get('/v1/subscriptions', noScope)).status).toBe(403);
    const bad = await get('/v1/subscriptions?status=gone&customer_id=ord_1');
    expect(bad.status).toBe(400);
    expect(bad.body.error.code).toBe('VALIDATION_FAILED');
    expect((await get('/v1/subscriptions/sub_123')).status).toBe(400);
  });
});

describe('subscription changes', () => {
  let db: Db;
  let admin: Db;
  let nmi: FakeNmi;
  let app: ReturnType<typeof createApp>;
  let shop: PaymentsClient;
  let otherShop: PaymentsClient;
  let club: { campaignId: string; offerId: string };

  beforeAll(async () => {
    db = appDb();
    admin = adminDb();
    nmi = await startFakeNmi();
    app = createApp({ db, logger: createLogger('silent'), vgs: fakeVgs(nmi.url) });
    shop = await seedPaymentsClient(admin, nmi.url);
    otherShop = await seedPaymentsClient(admin, nmi.url);
    club = await addRecurringCampaign(admin, shop, TRIAL_THEN_MONTHLY, 'trial_then_recurring');
  });
  afterAll(async () => {
    await nmi.close();
    await db.destroy();
    await admin.destroy();
  });

  const post = (path: string, body: object, key = shop.key, idempotencyKey = uuidv7()) =>
    request(app)
      .post(path)
      .set('Authorization', `Bearer ${key}`)
      .set('Idempotency-Key', idempotencyKey)
      .send(body);
  const change = async (id: string, action: string, body: object = {}) => {
    const res = await post(`/v1/subscriptions/${id}/${action}`, body);
    return { status: res.status, sub: res.body as Subscription, error: res.body.error };
  };
  const newSubscription = async (client = shop, campaign = club) => {
    const res = await request(app)
      .post('/v1/orders')
      .set('Authorization', `Bearer ${client.key}`)
      .set('Idempotency-Key', uuidv7())
      .send({
        campaign_id: campaign.campaignId,
        currency: 'USD',
        items: [{ offer_id: campaign.offerId, quantity: 1 }],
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
      });
    const order = res.body as Order;
    const list = await request(app)
      .get(`/v1/subscriptions?customer_id=${order.customer.id}`)
      .set('Authorization', `Bearer ${client.key}`);
    return (list.body as { data: Subscription[] }).data[0] as Subscription;
  };
  const eventsOf = async (id: string) =>
    (
      await admin
        .selectFrom('platform.events')
        .select(['event_type', 'reason_code'])
        .where('entity_id', '=', fromPublicId('subscription', id) ?? '')
        .orderBy('seq')
        .execute()
    ).map((e) => (e.reason_code ? `${e.event_type}:${e.reason_code}` : e.event_type));
  const setRow = (id: string, values: Record<string, unknown>) =>
    admin
      .updateTable('sales.subscriptions')
      .set(values)
      .where('id', '=', fromPublicId('subscription', id) ?? '')
      .execute();
  const inDays = (days: number) => new Date(Date.now() + days * DAY).toISOString();

  it('pauses and resumes: the bill date is kept while it is still ahead', async () => {
    const sub = await newSubscription();
    const resumeAt = inDays(20);
    const paused = await change(sub.id, 'pause', {
      reason_code: 'too_much_product',
      resume_at: resumeAt,
    });
    expect(paused.status).toBe(200);
    expect(paused.sub).toMatchObject({
      status: 'paused',
      resume_at: resumeAt,
      pause_reason_code: 'too_much_product',
      next_bill_at: sub.next_bill_at,
      next_amount: '49.99',
    });
    expect(paused.sub.paused_at).not.toBeNull();

    const again = await change(sub.id, 'pause', { reason_code: 'other' });
    expect(again.status).toBe(409);
    expect(again.error).toMatchObject({
      code: 'SUBSCRIPTION_STATE_CONFLICT',
      details: { status: 'paused' },
    });

    const resumed = await change(sub.id, 'resume');
    expect(resumed.sub).toMatchObject({
      status: 'active',
      next_bill_at: sub.next_bill_at,
      paused_at: null,
      resume_at: null,
      pause_reason_code: null,
    });
    expect(await eventsOf(sub.id)).toEqual([
      'subscription.created',
      'subscription.paused:too_much_product',
      'subscription.resumed',
    ]);
  });

  it('resuming after the bill date passed bills from now; or on the date the caller gives', async () => {
    const sub = await newSubscription();
    await change(sub.id, 'pause', { reason_code: 'customer_request' });
    await setRow(sub.id, { next_bill_at: new Date(Date.now() - 3 * DAY) });
    const before = Date.now();
    const resumed = await change(sub.id, 'resume');
    const due = Date.parse(resumed.sub.next_bill_at ?? '');
    expect(due).toBeGreaterThanOrEqual(before - 60_000);
    expect(due).toBeLessThanOrEqual(Date.now() + 60_000);

    const other = await newSubscription();
    await change(other.id, 'pause', { reason_code: 'customer_request' });
    const date = inDays(5);
    expect((await change(other.id, 'resume', { next_bill_at: date })).sub.next_bill_at).toBe(date);
  });

  it('cancels an active or paused subscription; nothing more is billed', async () => {
    const sub = await newSubscription();
    const cancelled = await change(sub.id, 'cancel', { reason_code: 'too_expensive' });
    expect(cancelled.status).toBe(200);
    expect(cancelled.sub).toMatchObject({
      status: 'cancelled',
      cancelled_by: 'customer',
      cancel_reason_code: 'too_expensive',
      next_bill_at: null,
      next_amount: null,
    });
    expect(cancelled.sub.cancelled_at).not.toBeNull();
    expect((await change(sub.id, 'cancel', { reason_code: 'other' })).status).toBe(409);
    expect((await change(sub.id, 'pause', { reason_code: 'other' })).status).toBe(409);
    expect((await change(sub.id, 'resume')).status).toBe(409);

    const paused = await newSubscription();
    await change(paused.id, 'pause', { reason_code: 'customer_request', resume_at: inDays(9) });
    const fromPaused = await change(paused.id, 'cancel', {
      reason_code: 'not_satisfied',
      cancelled_by: 'agent',
    });
    expect(fromPaused.sub).toMatchObject({ status: 'cancelled', cancelled_by: 'agent' });
    expect(fromPaused.sub.resume_at).toBeNull(); // it won't resume by itself
  });

  it('restarts a cancelled subscription on the date given, at the price it was bought at', async () => {
    const sub = await newSubscription();
    await change(sub.id, 'cancel', { reason_code: 'customer_request' });
    // the offer's price changed since: the restart keeps the subscriber's price
    await admin
      .updateTable('catalog.offer_cycles')
      .set({ price_amount: 9999 })
      .where('offer_id', '=', fromPublicId('offer', club.offerId) ?? '')
      .execute();

    expect((await change(sub.id, 'restart', { reason_code: 'customer_request' })).status).toBe(400);
    const date = inDays(2);
    const restarted = await change(sub.id, 'restart', {
      reason_code: 'customer_request',
      next_bill_at: date,
    });
    expect(restarted.status).toBe(200);
    expect(restarted.sub).toMatchObject({
      status: 'active',
      next_bill_at: date,
      next_amount: '49.99',
      cancelled_at: null,
      cancelled_by: null,
      cancel_reason_code: null,
    });
    expect(
      (await change(sub.id, 'restart', { reason_code: 'other', next_bill_at: date })).status,
    ).toBe(409);
    expect(await eventsOf(sub.id)).toEqual([
      'subscription.created',
      'subscription.cancelled:customer_request',
      'subscription.restarted:customer_request',
    ]);
  });

  it('a subscription with no cycle left to bill cannot restart', async () => {
    const prepaid = await addRecurringCampaign(
      admin,
      shop,
      [{ price: 9900, daysToNext: 90 }, { price: 9900 }],
      'prepaid',
    );
    const sub = await newSubscription(shop, prepaid);
    await setRow(sub.id, { current_cycle_no: 1 }); // the last cycle was billed
    await change(sub.id, 'cancel', { reason_code: 'other' });
    const res = await change(sub.id, 'restart', { reason_code: 'other', next_bill_at: inDays(1) });
    expect(res.status).toBe(409);
    expect(res.error.code).toBe('SUBSCRIPTION_STATE_CONFLICT');
  });

  it('refuses unknown reasons and past dates, and changes nothing', async () => {
    const sub = await newSubscription();
    const unknown = await change(sub.id, 'cancel', { reason_code: 'bored' });
    expect(unknown.status).toBe(400);
    expect(unknown.error).toMatchObject({
      code: 'REASON_CODE_NOT_FOUND',
      details: { field: 'reason_code' },
    });
    const past = await change(sub.id, 'pause', {
      reason_code: 'other',
      resume_at: new Date(Date.now() - DAY).toISOString(),
    });
    expect(past.status).toBe(400);
    expect(past.error.code).toBe('VALIDATION_FAILED');
    expect((await change(sub.id, 'cancel', { reason_code: 'other', extra: 1 })).status).toBe(400);
    expect(await eventsOf(sub.id)).toEqual(['subscription.created']);
  });

  it("can't change another client's subscription, and needs subscriptions:write", async () => {
    const theirs = await newSubscription(
      otherShop,
      await addRecurringCampaign(admin, otherShop, TRIAL_THEN_MONTHLY),
    );
    const res = await change(theirs.id, 'cancel', { reason_code: 'other' });
    expect(res.status).toBe(404);
    expect(res.error.code).toBe('SUBSCRIPTION_NOT_FOUND');

    const sub = await newSubscription();
    const readOnly = await createApiKey(admin, shop.clientId, ['subscriptions:read']);
    const denied = await post(
      `/v1/subscriptions/${sub.id}/cancel`,
      { reason_code: 'other' },
      readOnly,
    );
    expect(denied.status).toBe(403);
    expect(await eventsOf(sub.id)).toEqual(['subscription.created']);
  });

  it('two changes at the same moment: one wins, the other sees the new status', async () => {
    const sub = await newSubscription();
    const internalId = fromPublicId('subscription', sub.id) ?? '';
    // Hold the row, start both cancels, wait until both are blocked behind it, let go.
    // Each must then read the status the other left, not the one before.
    const running = await admin.transaction().execute(async (trx) => {
      await sql`SELECT 1 FROM sales.subscriptions WHERE id = ${internalId} FOR UPDATE`.execute(trx);
      const both = Promise.all([
        change(sub.id, 'cancel', { reason_code: 'other' }),
        change(sub.id, 'cancel', { reason_code: 'customer_request' }),
      ]);
      await expect
        .poll(
          async () =>
            (
              await sql<{ n: number }>`
                SELECT count(*)::int AS n FROM pg_stat_activity
                WHERE wait_event_type = 'Lock' AND query ILIKE '%"subscriptions"%'`.execute(admin)
            ).rows[0]?.n,
          { timeout: 5000 },
        )
        .toBe(2);
      // wrapped: returning the promise itself would make the transaction wait for it
      return { both };
    });
    const results = await running.both;
    expect(results.map((r) => r.status).sort()).toEqual([200, 409]);
    expect(await eventsOf(sub.id)).toHaveLength(2); // created + one cancelled
  });

  it('a repeated request (same Idempotency-Key) is answered again, not done twice', async () => {
    const sub = await newSubscription();
    const key = uuidv7();
    const path = `/v1/subscriptions/${sub.id}/pause`;
    const first = await post(path, { reason_code: 'other' }, shop.key, key);
    const second = await post(path, { reason_code: 'other' }, shop.key, key);
    expect(first.status).toBe(200);
    expect(second.status).toBe(200);
    expect(second.body).toEqual(first.body);
    expect(await eventsOf(sub.id)).toEqual(['subscription.created', 'subscription.paused:other']);
  });
});

describe('nextCycleAfter', () => {
  const cycle = (cycleNo: number, daysToNext: number | null, isRepeating = false) => ({
    cycleNo,
    offerCycleId: `c${cycleNo}`,
    productId: 'p',
    priceAmount: 100 * (cycleNo + 1),
    currency: 'USD',
    daysToNext,
    isRepeating,
    isTrial: false,
    isShippable: true,
  });

  it("numbers every bill, and keeps a repeating step's price; stops after the last step", () => {
    const plan = [cycle(0, 14), cycle(1, 30), cycle(2, 30, true)];
    expect(nextCycleAfter(plan, 0)).toMatchObject({
      cycleNo: 1,
      cycle: { cycleNo: 1 },
      daysToNext: 14,
    });
    expect(nextCycleAfter(plan, 1)).toMatchObject({
      cycleNo: 2,
      cycle: { cycleNo: 2 },
      daysToNext: 30,
    });
    // step 2 repeats: bills 3, 4, … 8 all bill at step 2's price
    expect(nextCycleAfter(plan, 2)).toMatchObject({
      cycleNo: 3,
      cycle: { cycleNo: 2 },
      daysToNext: 30,
    });
    expect(nextCycleAfter(plan, 7)).toMatchObject({ cycleNo: 8, cycle: { cycleNo: 2 } });
    expect(stepForCycle(plan, 100)?.cycleNo).toBe(2);

    const prepaid = [cycle(0, 30), cycle(1, null)];
    expect(nextCycleAfter(prepaid, 0)).toMatchObject({ cycleNo: 1, cycle: { cycleNo: 1 } });
    expect(nextCycleAfter(prepaid, 1)).toBeNull();
    expect(stepForCycle(prepaid, 2)).toBeNull();
    // days set but no step after it: nothing to bill
    expect(nextCycleAfter([cycle(0, 30)], 0)).toBeNull();
  });
});
