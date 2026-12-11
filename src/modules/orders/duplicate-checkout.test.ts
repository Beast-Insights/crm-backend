import { pino } from 'pino';
import request from 'supertest';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';

import { adminDb, appDb } from '../../../test/setup/factories.js';
import {
  defaultNmiAnswer,
  type FakeNmi,
  fakeVgs,
  type PaymentsClient,
  seedPaymentsClient,
  startFakeNmi,
} from '../../../test/setup/payments.js';
import { createApp } from '../../api/app.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import { fromPublicId } from '../../platform/public-id.js';

// The duplicate-checkout check (DUPLICATE_ORDER) and the alert when NMI blocks an upsell as a
// duplicate (docs/PAYMENTS.md, "Duplicate charges").

type Order = {
  id: string;
  status: string;
  items: { role: string; status: string }[];
  transactions: { type: string; decline_code: string | null }[];
};

describe('duplicate checkouts', () => {
  let db: Db;
  let admin: Db;
  let nmi: FakeNmi;
  let app: ReturnType<typeof createApp>;
  let shop: PaymentsClient;
  let otherShop: PaymentsClient;
  const logLines: string[] = [];

  beforeAll(async () => {
    db = appDb();
    admin = adminDb();
    nmi = await startFakeNmi();
    const logger = pino({ level: 'warn' }, { write: (line: string) => logLines.push(line) });
    app = createApp({ db, logger, vgs: fakeVgs(nmi.url) });
    shop = await seedPaymentsClient(admin, nmi.url);
    otherShop = await seedPaymentsClient(admin, nmi.url);
  });
  afterAll(async () => {
    await nmi.close();
    await db.destroy();
    await admin.destroy();
  });
  beforeEach(async () => {
    nmi.reset();
    logLines.length = 0;
    await setWindow(1200);
  });

  const setWindow = (seconds: number) =>
    admin
      .updateTable('catalog.campaigns')
      .set({ duplicate_order_window_seconds: seconds })
      .where('id', '=', shop.ids.campaign)
      .execute();

  const orderBody = (email: string, over: { quantity?: number; client?: PaymentsClient } = {}) => {
    const client = over.client ?? shop;
    return {
      campaign_id: client.campaignId,
      currency: 'USD',
      items: [{ offer_id: client.offerId, quantity: over.quantity ?? 1 }],
      customer: { email, first_name: 'Test', last_name: 'Buyer' },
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
    };
  };
  const post = (path: string, body: object, client = shop) =>
    request(app)
      .post(path)
      .set('Authorization', `Bearer ${client.key}`)
      .set('Idempotency-Key', uuidv7())
      .send(body);
  const checkout = (email: string, over: { quantity?: number; client?: PaymentsClient } = {}) =>
    post('/v1/orders', orderBody(email, over), over.client ?? shop);
  const newEmail = () => `buyer+${uuidv7()}@example.com`;
  const sales = () => nmi.calls.filter((c) => c.type === 'sale');
  const ordersOf = (email: string) =>
    admin
      .selectFrom('sales.orders as o')
      .innerJoin('crm.customers as c', 'c.id', 'o.customer_id')
      .select('o.id')
      .where('c.email', '=', email)
      .execute();

  it('refuses the same checkout again, naming the first order, and sends nothing', async () => {
    const email = newEmail();
    const first = await checkout(email);
    expect(first.status).toBe(201);
    const again = await checkout(email);
    expect(again.status).toBe(409);
    expect(again.body.error).toMatchObject({
      code: 'DUPLICATE_ORDER',
      details: { order_id: (first.body as Order).id, order_status: 'approved' },
    });
    expect(sales()).toHaveLength(1);
    expect(await ordersOf(email)).toHaveLength(1);
  });

  it('charges only once when two submits arrive at the same moment', async () => {
    const email = newEmail();
    const results = await Promise.all([checkout(email), checkout(email)]);
    expect(results.map((r) => r.status).sort()).toEqual([201, 409]);
    expect(sales()).toHaveLength(1);
    expect(await ordersOf(email)).toHaveLength(1);
  });

  it('allows a different amount, a different customer, or another client', async () => {
    const email = newEmail();
    expect((await checkout(email)).status).toBe(201);
    expect((await checkout(email, { quantity: 2 })).status).toBe(201);
    expect((await checkout(newEmail())).status).toBe(201);
    expect((await checkout(email, { client: otherShop })).status).toBe(201);
    expect(sales()).toHaveLength(4);
  });

  it('allows a retry after a decline', async () => {
    const email = newEmail();
    nmi.answer = (call) =>
      call.type === 'sale'
        ? 'response=2&responsetext=DECLINE&response_code=200&transactionid=1'
        : defaultNmiAnswer(call);
    expect(((await checkout(email)).body as Order).status).toBe('declined');
    nmi.reset();
    expect(((await checkout(email)).body as Order).status).toBe('approved');
  });

  it('allows it again once the window has passed', async () => {
    const email = newEmail();
    const first = (await checkout(email)).body as Order;
    await admin
      .updateTable('sales.orders')
      .set({ created_at: new Date(Date.now() - 1201_000) })
      .where('id', '=', fromPublicId('order', first.id) ?? '')
      .execute();
    expect((await checkout(email)).status).toBe(201);
  });

  it('is off when the campaign window is 0', async () => {
    await setWindow(0);
    const email = newEmail();
    expect((await checkout(email)).status).toBe(201);
    expect((await checkout(email)).status).toBe(201);
    expect(sales()).toHaveLength(2);
  });

  it('alerts when NMI blocks an upsell as a duplicate (gateway setting missing)', async () => {
    const order = (await checkout(newEmail())).body as Order;
    nmi.answer = (call) =>
      call.type === 'sale'
        ? 'response=3&responsetext=Duplicate transaction REFID:1&response_code=300'
        : defaultNmiAnswer(call);
    const res = await post(`/v1/orders/${order.id}/upsells`, { offer_id: shop.upsellOfferId });
    expect(res.status).toBe(201);
    const after = res.body as Order;
    expect(after.items.find((i) => i.role === 'upsell')?.status).toBe('failed');
    expect(after.transactions.at(-1)?.decline_code).toBe('duplicate_transaction');
    const alerts = logLines
      .map((line) => JSON.parse(line) as { level: number; alert?: string })
      .filter((l) => l.alert === 'nmi_duplicate_rule_on_upsell');
    expect(alerts).toHaveLength(1);
    expect(alerts[0]?.level).toBe(50);
  });

  it('does not alert on an ordinary upsell decline', async () => {
    const order = (await checkout(newEmail())).body as Order;
    nmi.answer = (call) =>
      call.type === 'sale'
        ? 'response=2&responsetext=DECLINE&response_code=200&transactionid=2'
        : defaultNmiAnswer(call);
    await post(`/v1/orders/${order.id}/upsells`, { offer_id: shop.upsellOfferId });
    expect(logLines.some((line) => line.includes('nmi_duplicate_rule_on_upsell'))).toBe(false);
  });
});
