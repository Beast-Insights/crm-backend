import request from 'supertest';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';

import { adminDb, appDb } from '../../../test/setup/factories.js';
import {
  DROP,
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
import { fromPublicId } from '../../platform/public-id.js';
import { normalizedAddressHash } from '../customers/service.js';
import { checkPaymentStatuses } from './service.js';

// Upsells (ORDERS-API A4) and the blocklist check before every charge.

type Txn = { id: string; type: string; status: string; amount: string; cvv_sent: boolean };
type Item = { id: string; role: string; status: string; total_amount: string };
type Order = {
  id: string;
  status: string;
  total_amount: string;
  items: Item[];
  transactions: Txn[];
};

function must<T>(value: T | undefined, what: string): T {
  if (value === undefined) {
    throw new Error(`expected ${what}`);
  }
  return value;
}

const ADDRESS = { line1: '1 Main St', city: 'Austin', postal_code: '78701', country: 'US' };

describe('upsells and the blocklist', () => {
  let db: Db;
  let admin: Db;
  let nmi: FakeNmi;
  let app: ReturnType<typeof createApp>;
  let shop: PaymentsClient;
  let otherShop: PaymentsClient;
  let fraudReasonId: string;

  beforeAll(async () => {
    db = appDb();
    admin = adminDb();
    nmi = await startFakeNmi();
    app = createApp({ db, logger: createLogger('silent'), vgs: fakeVgs(nmi.url) });
    shop = await seedPaymentsClient(admin, nmi.url);
    otherShop = await seedPaymentsClient(admin, nmi.url);
    // these tests re-order the same thing on purpose; the duplicate check has its own tests
    await admin
      .updateTable('catalog.campaigns')
      .set({ duplicate_order_window_seconds: 0 })
      .where('id', '=', shop.ids.campaign)
      .execute();
    fraudReasonId = (
      await admin
        .selectFrom('ref.reason_codes')
        .select('id')
        .where('category', '=', 'blocklist')
        .where('code', '=', 'fraud')
        .where('client_id', 'is', null)
        .executeTakeFirstOrThrow()
    ).id;
  });
  afterAll(async () => {
    await nmi.close();
    await db.destroy();
    await admin.destroy();
  });
  beforeEach(() => {
    nmi.reset();
  });

  const cardNumber = () => `tok_sandbox_${uuidv7().replace(/-/g, '')}`;
  const orderBody = (
    over: { email?: string; phone?: string; ip?: string; number?: string } = {},
  ) => ({
    campaign_id: shop.campaignId,
    currency: 'USD',
    items: [{ offer_id: shop.offerId, quantity: 1 }],
    customer: {
      email: over.email ?? `buyer+${uuidv7()}@example.com`,
      first_name: 'Test',
      last_name: 'Buyer',
      ...(over.phone ? { phone: over.phone } : {}),
    },
    billing_address: ADDRESS,
    payment: {
      type: 'card',
      card: {
        number: over.number ?? cardNumber(),
        exp_month: 10,
        exp_year: 2030,
        cvv: `tok_sandbox_cvv${uuidv7().replace(/-/g, '')}`,
      },
    },
    context: { ip: over.ip ?? '198.51.100.20' },
  });
  const post = (path: string, body: object, client = shop) =>
    request(app)
      .post(path)
      .set('Authorization', `Bearer ${client.key}`)
      .set('Idempotency-Key', uuidv7())
      .send(body);
  const placeOrder = (body: object = orderBody()) => post('/v1/orders', body);
  const addUpsell = (orderId: string, body: object = { offer_id: shop.upsellOfferId }) =>
    post(`/v1/orders/${orderId}/upsells`, body);
  const paidOrder = async (body: object = orderBody()) => {
    const res = await placeOrder(body);
    expect(res.status).toBe(201);
    expect((res.body as Order).status).toBe('approved');
    nmi.reset();
    return res.body as Order;
  };
  const sales = (order: Order) => order.transactions.filter((t) => t.type === 'sale');
  const upsellItem = (order: Order) =>
    must(
      order.items.find((i) => i.role === 'upsell'),
      'an upsell item',
    );
  // a blocklist entry for the shop (all campaigns unless scoped)
  const block = async (entry: Record<string, unknown>, client = shop) => {
    const id = uuidv7();
    await admin
      .insertInto('crm.blocklist_entries')
      .values({
        client_id: client.clientId,
        id,
        reason_code_id: fraudReasonId,
        source: 'agent',
        ...entry,
      } as never)
      .execute();
    return id;
  };
  const unblock = (id: string) =>
    admin
      .updateTable('crm.blocklist_entries')
      .set({ deactivated_at: new Date(), deactivate_reason: 'test' })
      .where('id', '=', id)
      .execute();
  const hits = (orderPublicId: string) =>
    admin
      .selectFrom('platform.blocklist_hits')
      .select(['stage', 'outcome', 'blocklist_entry_id'])
      .where('order_id', '=', fromPublicId('order', orderPublicId))
      .execute();

  describe('upsells', () => {
    it('charges the saved card on the same MID: no CVV, stored card, linked to the first sale', async () => {
      const order = await paidOrder();
      const firstCall = await admin
        .selectFrom('sales.transactions')
        .select(['provider_txn_id', 'mid_id'])
        .where('id', '=', fromPublicId('transaction', must(sales(order)[0], 'the sale').id))
        .executeTakeFirstOrThrow();

      const res = await addUpsell(order.id);
      expect(res.status).toBe(201);
      const after = res.body as Order;
      expect(after.status).toBe('approved');
      expect(after.total_amount).toBe('69.98');
      expect(upsellItem(after)).toMatchObject({ status: 'paid', total_amount: '19.99' });
      const upsellSale = must(sales(after)[1], 'the upsell sale');
      expect(upsellSale).toMatchObject({ status: 'approved', amount: '19.99', cvv_sent: false });

      expect(nmi.calls).toHaveLength(1);
      const call = must(nmi.calls[0], 'the NMI call');
      expect(call).toMatchObject({
        type: 'sale',
        amount: '19.99',
        orderid: fromPublicId('transaction', upsellSale.id),
        initiated_by: 'customer',
        stored_credential_indicator: 'used',
        initial_transaction_id: firstCall.provider_txn_id,
        processor_id: 'ccprocessora',
      });
      expect(call.cvv).toBeUndefined();
      expect(call.ccnumber).toMatch(/^tok_sandbox_/);
      const row = await admin
        .selectFrom('sales.transactions')
        .select(['charge_role', 'mid_id', 'cof_type'])
        .where('id', '=', fromPublicId('transaction', upsellSale.id))
        .executeTakeFirstOrThrow();
      expect(row).toMatchObject({
        charge_role: 'upsell',
        mid_id: firstCall.mid_id,
        cof_type: 'cit_stored',
      });
    });

    it('a declined upsell fails only its item: the order stays approved, nothing is retried', async () => {
      const order = await paidOrder();
      nmi.answer = () =>
        'response=2&responsetext=DECLINE&response_code=200&transactionid=777&orderid=x';
      const res = await addUpsell(order.id);
      expect(res.status).toBe(201);
      const after = res.body as Order;
      expect(after.status).toBe('approved');
      expect(after.total_amount).toBe('49.99');
      expect(upsellItem(after).status).toBe('failed');
      expect(nmi.calls).toHaveLength(1);
    });

    it('a lost answer is 202 and never re-sent; the status checker settles it', async () => {
      const order = await paidOrder();
      nmi.answer = () => DROP;
      const res = await addUpsell(order.id);
      expect(res.status).toBe(202);
      expect(upsellItem(res.body as Order).status).toBe('pending');
      nmi.reset();

      await checkPaymentStatuses(
        { db },
        {
          clientId: shop.clientId,
          actor: { type: 'system' },
          requestId: uuidv7(),
          log: createLogger('silent'),
        },
        { unknownAfterMs: 0, pendingAfterMs: 0, notSentAfterMs: 0, limit: 50 },
      );
      expect(nmi.calls).toHaveLength(0);
      const after = await request(app)
        .get(`/v1/orders/${order.id}`)
        .set('Authorization', `Bearer ${shop.key}`);
      expect(upsellItem(after.body as Order).status).toBe('paid');
      expect((after.body as Order).total_amount).toBe('69.98');
    });

    it('charges once for a repeated request', async () => {
      const order = await paidOrder();
      const key = uuidv7();
      const send = () =>
        request(app)
          .post(`/v1/orders/${order.id}/upsells`)
          .set('Authorization', `Bearer ${shop.key}`)
          .set('Idempotency-Key', key)
          .send({ offer_id: shop.upsellOfferId });
      expect((await send()).status).toBe(201);
      const again = await send();
      expect(again.status).toBe(201);
      expect(again.headers['idempotent-replayed']).toBe('true');
      expect(nmi.calls).toHaveLength(1);
    });

    it('refuses an unpaid order, the main offer, and another client’s order, without charging', async () => {
      nmi.answer = () => 'response=2&responsetext=DECLINE&response_code=200&transactionid=1';
      const declined = (await placeOrder()).body as Order;
      nmi.reset();
      expect((await addUpsell(declined.id)).body).toMatchObject({
        error: { code: 'ORDER_NOT_PAID' },
      });

      const order = await paidOrder();
      const main = await addUpsell(order.id, { offer_id: shop.offerId });
      expect(main.status).toBe(400);
      expect(main.body).toMatchObject({ error: { code: 'OFFER_NOT_ALLOWED' } });

      const theirs = await post(
        `/v1/orders/${order.id}/upsells`,
        { offer_id: otherShop.upsellOfferId },
        otherShop,
      );
      expect(theirs.status).toBe(404);
      expect(nmi.calls).toHaveLength(0);
    });

    it('refunding the upsell in full leaves the order partially refunded; then the main sale too: refunded', async () => {
      const order = await paidOrder();
      const after = (await addUpsell(order.id)).body as Order;
      const [mainSale, upsellSale] = sales(after);
      const reason = { reason_code: 'customer_request' };

      const one = await post(`/v1/transactions/${must(upsellSale, 'upsell').id}/refund`, reason);
      expect(one.status).toBe(201);
      expect((one.body as Order).status).toBe('partially_refunded');
      expect(upsellItem(one.body as Order).status).toBe('refunded');
      expect((one.body as Order).items.find((i) => i.role === 'main')?.status).toBe('paid');

      const two = await post(`/v1/transactions/${must(mainSale, 'main').id}/refund`, reason);
      expect((two.body as Order).status).toBe('refunded');
    });

    it('voiding the main sale leaves a paid upsell paid: the order is not voided', async () => {
      const order = await paidOrder();
      const after = (await addUpsell(order.id)).body as Order;
      const mainSale = must(sales(after)[0], 'main');
      const res = await post(`/v1/transactions/${mainSale.id}/void`, {
        reason_code: 'customer_request',
      });
      expect(res.status).toBe(201);
      const voided = res.body as Order;
      expect(voided.status).toBe('partially_refunded');
      expect(voided.items.find((i) => i.role === 'main')?.status).toBe('cancelled');
      expect(upsellItem(voided).status).toBe('paid');
    });
  });

  describe('blocklist', () => {
    it('rejects a blocked email before anything is sent, case-insensitive', async () => {
      const email = `Fraud+${uuidv7()}@Example.com`;
      const entry = await block({ match_type: 'email', value_normalized: email.toLowerCase() });
      const res = await placeOrder(orderBody({ email }));
      expect(res.status).toBe(201);
      const order = res.body as Order;
      expect(order.status).toBe('rejected');
      expect(order.transactions).toHaveLength(0);
      expect(order.items[0]?.status).toBe('cancelled');
      expect(nmi.calls).toHaveLength(0);
      expect(await hits(order.id)).toEqual([
        { stage: 'checkout', outcome: 'blocked', blocklist_entry_id: entry },
      ]);
      await unblock(entry);
    });

    it.each([
      [
        'email_domain',
        () => ({ value_normalized: 'blocked-domain.test' }),
        { email: `x+${uuidv7()}@blocked-domain.test` },
      ],
      ['phone', () => ({ value_normalized: '+15125550199' }), { phone: '(512) 555-0199' }],
      ['ip', () => ({ value_normalized: '203.0.113.99' }), { ip: '203.0.113.99' }],
      ['ip_range', () => ({ ip_range: '203.0.114.0/24' }), { ip: '203.0.114.7' }],
      [
        'card_fingerprint',
        () => ({ value_normalized: 'fp_tok_sandbox_fixed1', fingerprint_scope: 'vgs' }),
        { number: 'tok_sandbox_fixed1' },
      ],
      ['card_bin', () => ({ value_normalized: '411111' }), {}],
      ['card_bin_range', () => ({ bin_from: '411100', bin_to: '411199' }), {}],
      ['card_bin_last4', () => ({ value_normalized: '411111:1111' }), {}],
      [
        'address_hash',
        () => ({ value_normalized: normalizedAddressHash({ ...ADDRESS, line1: '  1  MAIN st ' }) }),
        {},
      ],
    ] as const)('matches by %s', async (matchType, value, over) => {
      const entry = await block({ match_type: matchType, ...value() });
      try {
        const res = await placeOrder(orderBody(over));
        expect((res.body as Order).status).toBe('rejected');
        expect(nmi.calls).toHaveLength(0);
      } finally {
        await unblock(entry);
      }
    });

    it('rejects a customer marked blocked, and a customer entry', async () => {
      const email = `known+${uuidv7()}@example.com`;
      const first = await paidOrder(orderBody({ email }));
      const customerId = await admin
        .selectFrom('sales.orders')
        .select('customer_id')
        .where('id', '=', fromPublicId('order', first.id))
        .executeTakeFirstOrThrow();

      const entry = await block({ match_type: 'customer', customer_id: customerId.customer_id });
      expect(((await placeOrder(orderBody({ email }))).body as Order).status).toBe('rejected');
      await unblock(entry);

      await admin
        .updateTable('crm.customers')
        .set({ status: 'blocked' })
        .where('id', '=', customerId.customer_id)
        .execute();
      expect(((await placeOrder(orderBody({ email }))).body as Order).status).toBe('rejected');
      expect(nmi.calls).toHaveLength(0);
    });

    it('a review entry lets the charge through and records a flagged hit', async () => {
      const email = `watch+${uuidv7()}@example.com`;
      const entry = await block({ match_type: 'email', value_normalized: email, action: 'review' });
      const order = await paidOrder(orderBody({ email }));
      expect(await hits(order.id)).toEqual([
        { stage: 'checkout', outcome: 'flagged', blocklist_entry_id: entry },
      ]);
      await unblock(entry);
    });

    it('ignores deactivated entries, other scopes, other stages and other clients', async () => {
      const email = `scoped+${uuidv7()}@example.com`;
      const off = await block({ match_type: 'email', value_normalized: email });
      await unblock(off);
      const otherCampaign = await block({
        match_type: 'email',
        value_normalized: email,
        scope_type: 'campaign',
        scope_id: otherShop.ids.campaign,
      });
      const upsellOnly = await block({
        match_type: 'email',
        value_normalized: email,
        applies_to: ['upsell'],
      });
      const theirs = await block({ match_type: 'email', value_normalized: email }, otherShop);

      const order = await paidOrder(orderBody({ email }));
      expect(await hits(order.id)).toEqual([]);
      for (const id of [otherCampaign, upsellOnly, theirs]) {
        await unblock(id);
      }
    });

    it('a product-scoped block on the upsell cancels the upsell item; the order stays paid', async () => {
      const order = await paidOrder();
      const entry = await block({
        match_type: 'card_bin',
        value_normalized: '4111',
        scope_type: 'product',
        scope_id: shop.ids.upsellProduct,
        applies_to: ['upsell'],
      });
      try {
        const res = await addUpsell(order.id);
        expect(res.status).toBe(201);
        const after = res.body as Order;
        expect(after.status).toBe('approved');
        expect(upsellItem(after).status).toBe('cancelled');
        expect(sales(after)).toHaveLength(1);
        expect(nmi.calls).toHaveLength(0);
        expect(await hits(order.id)).toEqual([
          { stage: 'upsell', outcome: 'blocked', blocklist_entry_id: entry },
        ]);
      } finally {
        await unblock(entry);
      }
    });
  });
});
