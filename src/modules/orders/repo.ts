import { type Insertable, sql } from 'kysely';

import type { Tx } from '../../platform/db.js';
import type { DB } from '../../platform/db-types.js';

// SQL for sales.orders, sales.order_items, sales.transactions. Only service.ts calls these.

type NewTransaction = Omit<
  Insertable<DB['sales.transactions']>,
  'status' | 'created_at' | 'updated_at' | 'requested_at'
>;

export async function nextOrderNo(tx: Tx, clientId: number): Promise<number> {
  const { rows } = await sql<{ order_no: number }>`
    INSERT INTO sales.order_counters (client_id) VALUES (${clientId})
    ON CONFLICT (client_id) DO UPDATE SET next_order_no = sales.order_counters.next_order_no + 1
    RETURNING next_order_no AS order_no`.execute(tx);
  const row = rows[0];
  if (!row) {
    throw new Error('order counter returned no row');
  }
  return row.order_no;
}

export async function insertOrder(tx: Tx, row: Insertable<DB['sales.orders']>) {
  await tx.insertInto('sales.orders').values(row).execute();
}

export async function insertOrderItem(tx: Tx, row: Insertable<DB['sales.order_items']>) {
  await tx.insertInto('sales.order_items').values(row).execute();
}

export async function insertTransaction(tx: Tx, row: NewTransaction) {
  await tx.insertInto('sales.transactions').values(row).execute();
}

export type TransactionResult = {
  status: 'approved' | 'declined' | 'failed' | 'unknown';
  failure_source: string | null;
  decline_code: string | null;
  raw_response_code: string | null;
  raw_response_text: string | null;
  provider_txn_id: string | null;
  auth_code: string | null;
  avs_result_raw: string | null;
  cvv_result_raw: string | null;
  cvv_check: string | null;
  amount_authorized: number | null;
  provider_data: string;
  processed_at: Date | null;
  resolved_by: 'sync' | 'reconciliation' | null;
};

export async function resolveTransaction(tx: Tx, id: string, result: TransactionResult) {
  await tx.updateTable('sales.transactions').set(result).where('id', '=', id).execute();
}

// The status checker's resolve: only a row still waiting is changed, so a late live answer
// and the checker can never both record a result. false: someone else already did.
export async function resolveIfUnresolved(
  tx: Tx,
  id: string,
  result: TransactionResult,
): Promise<boolean> {
  const row = await tx
    .updateTable('sales.transactions')
    .set(result)
    .where('id', '=', id)
    .where('status', 'in', ['pending', 'unknown'])
    .returning('id')
    .executeTakeFirst();
  return row !== undefined;
}

// Payments still waiting for an answer: `unknown` (sent, no answer) after unknownBefore, and
// `pending` (the row was written, the result never recorded) after pendingBefore, oldest
// first. For a refund or void, also the sale's NMI id (a void is found under it).
export async function findUnresolvedTransactions(
  tx: Tx,
  opts: { unknownBefore: Date; pendingBefore: Date; limit: number },
) {
  return tx
    .selectFrom('sales.transactions as t')
    .leftJoin('sales.transactions as sale', (j) =>
      j
        .onRef('sale.client_id', '=', 't.client_id')
        .onRef('sale.id', '=', 't.parent_transaction_id'),
    )
    .leftJoin('ref.reason_codes as r', 'r.id', 't.reason_code_id')
    .select([
      't.id',
      't.order_id',
      't.transaction_type',
      't.status',
      't.amount',
      't.currency',
      't.attempt_no',
      't.charge_role',
      't.order_item_id',
      't.provider_account_id',
      't.payment_method_id',
      't.parent_transaction_id',
      't.created_at',
      'sale.provider_txn_id as sale_provider_txn_id',
      'r.code as reason_code',
    ])
    .where('t.transaction_type', 'in', ['sale', 'refund', 'void'])
    .where((eb) =>
      eb.or([
        eb.and([eb('t.status', '=', 'unknown'), eb('t.created_at', '<', opts.unknownBefore)]),
        eb.and([eb('t.status', '=', 'pending'), eb('t.created_at', '<', opts.pendingBefore)]),
      ]),
    )
    .orderBy('t.created_at')
    .limit(opts.limit)
    .execute();
}

// Another void of the same sale that is already approved (NMI voids a sale only once)
export async function hasApprovedVoid(tx: Tx, saleId: string, exceptId: string) {
  const row = await tx
    .selectFrom('sales.transactions')
    .select('id')
    .where('parent_transaction_id', '=', saleId)
    .where('transaction_type', '=', 'void')
    .where('status', '=', 'approved')
    .where('id', '<>', exceptId)
    .executeTakeFirst();
  return row !== undefined;
}

export async function setOrderStatus(tx: Tx, id: string, status: string) {
  await tx
    .updateTable('sales.orders')
    .set((eb) => ({ status, version: eb('version', '+', 1) }))
    .where('id', '=', id)
    .execute();
}

export async function setItemsStatus(tx: Tx, orderId: string, status: string) {
  await tx
    .updateTable('sales.order_items')
    .set({ status })
    .where('order_id', '=', orderId)
    .execute();
}

export async function findOrder(tx: Tx, id: string) {
  return tx.selectFrom('sales.orders').selectAll().where('id', '=', id).executeTakeFirst();
}

export async function findOrderItems(tx: Tx, orderId: string) {
  return tx
    .selectFrom('sales.order_items as i')
    .innerJoin('catalog.products as p', (j) =>
      j.onRef('p.client_id', '=', 'i.client_id').onRef('p.id', '=', 'i.product_id'),
    )
    .select([
      'i.id',
      'i.offer_id',
      'p.name as product_name',
      'i.role',
      'i.status',
      'i.quantity',
      'i.total_amount',
    ])
    .where('i.order_id', '=', orderId)
    .orderBy('i.position')
    .execute();
}

export async function findTransactions(tx: Tx, orderIds: string[]) {
  if (orderIds.length === 0) {
    return [];
  }
  return tx
    .selectFrom('sales.transactions as t')
    .leftJoin('ref.decline_codes as d', 'd.code', 't.decline_code')
    .leftJoin('ref.reason_codes as r', 'r.id', 't.reason_code_id')
    .select([
      't.id',
      't.order_id',
      't.transaction_type',
      't.status',
      't.amount',
      't.currency',
      't.attempt_no',
      't.retry_kind',
      't.parent_transaction_id',
      't.corrects_transaction_id',
      't.decline_code',
      'd.customer_message',
      'd.needs_updated_card',
      't.raw_response_text',
      't.auth_code',
      't.avs_result_raw',
      't.cvv_result_raw',
      't.is_cvv_sent',
      't.descriptor_sent',
      't.payment_method_id',
      't.provider_account_id',
      't.provider_txn_id',
      'r.code as reason_code',
      't.created_at',
    ])
    .where('t.order_id', 'in', orderIds)
    .orderBy('t.created_at')
    .execute();
}

export async function findSubscription(tx: Tx, id: string) {
  return tx.selectFrom('sales.subscriptions').select('id').where('id', '=', id).executeTakeFirst();
}

// A checkout by the same customer, on the same campaign, for the same amount, created in the
// last `windowSeconds` and still pending or paid: a double submit (docs/PAYMENTS.md).
export async function findRecentSameOrder(
  tx: Tx,
  match: { customerId: string; campaignId: string; currency: string; totalAmount: number },
  windowSeconds: number,
) {
  return tx
    .selectFrom('sales.orders')
    .select(['id', 'status'])
    .where('customer_id', '=', match.customerId)
    .where('campaign_id', '=', match.campaignId)
    .where('currency', '=', match.currency)
    .where('total_amount', '=', match.totalAmount)
    .where('order_type', 'in', ['straight_sale', 'subscription_initial'])
    .where('status', 'in', ['pending', 'approved', 'partially_refunded'])
    .where('created_at', '>', sql<Date>`now() - make_interval(secs => ${windowSeconds})`)
    .orderBy('created_at', 'desc')
    .limit(1)
    .executeTakeFirst();
}

export async function findTransaction(tx: Tx, id: string) {
  return tx.selectFrom('sales.transactions').selectAll().where('id', '=', id).executeTakeFirst();
}

// Refunds and voids that may still succeed, per sale
export async function sumRefunded(tx: Tx, saleId: string): Promise<number> {
  const row = await tx
    .selectFrom('sales.transactions')
    // sum(bigint) is numeric, which pg returns as a string
    .select((eb) => eb.fn.coalesce(eb.fn.sum<string>('amount'), sql<string>`0`).as('total'))
    .where('parent_transaction_id', '=', saleId)
    .where('transaction_type', 'in', ['refund', 'void'])
    .where('status', 'not in', ['declined', 'failed', 'cancelled'])
    .executeTakeFirstOrThrow();
  return Number(row.total);
}

export async function findReasonCode(tx: Tx, category: string, code: string) {
  // a client's own code wins over the global one with the same name
  return tx
    .selectFrom('ref.reason_codes')
    .select(['id'])
    .where('category', '=', category)
    .where('code', '=', code)
    .where('is_active', '=', true)
    .orderBy(sql`client_id IS NULL`)
    .executeTakeFirst();
}

export async function searchOrders(
  tx: Tx,
  filter: { customerId?: string; status?: string; q?: string; limit: number },
) {
  let query = tx
    .selectFrom('sales.orders as o')
    .innerJoin('crm.customers as c', (j) =>
      j.onRef('c.client_id', '=', 'o.client_id').onRef('c.id', '=', 'o.customer_id'),
    )
    .select([
      'o.id',
      'o.order_no',
      'o.client_order_ref',
      'o.status',
      'o.currency',
      'o.total_amount',
      'o.customer_id',
      'o.placed_at',
    ]);
  if (filter.customerId) {
    query = query.where('o.customer_id', '=', filter.customerId);
  }
  if (filter.status) {
    query = query.where('o.status', '=', filter.status);
  }
  if (filter.q) {
    const q = filter.q;
    query = query.where((eb) =>
      eb.or([
        ...(/^\d+$/.test(q) ? [eb('o.order_no', '=', Number(q))] : []),
        eb(sql`lower(c.email)`, '=', q.toLowerCase()),
        eb('o.client_order_ref', '=', q),
      ]),
    );
  }
  return query.orderBy('o.placed_at', 'desc').limit(filter.limit).execute();
}

// The card each order was charged with (its latest sale attempt)
export async function findOrderPaymentMethods(tx: Tx, orderIds: string[]) {
  if (orderIds.length === 0) {
    return [];
  }
  return tx
    .selectFrom('sales.transactions')
    .distinctOn('order_id')
    .select(['order_id', 'payment_method_id'])
    .where('order_id', 'in', orderIds)
    .where('transaction_type', '=', 'sale')
    .orderBy('order_id')
    .orderBy('created_at', 'desc')
    .execute();
}

export async function setItemStatus(tx: Tx, itemId: string, status: string) {
  await tx.updateTable('sales.order_items').set({ status }).where('id', '=', itemId).execute();
}

export async function countOrderItems(tx: Tx, orderId: string): Promise<number> {
  const row = await tx
    .selectFrom('sales.order_items')
    .select((eb) => eb.fn.countAll<string>().as('n'))
    .where('order_id', '=', orderId)
    .executeTakeFirstOrThrow();
  return Number(row.n);
}

// A paid upsell adds to what the order cost
export async function addToOrderTotals(tx: Tx, orderId: string, amount: number) {
  await tx
    .updateTable('sales.orders')
    .set((eb) => ({
      subtotal_amount: eb('subtotal_amount', '+', amount),
      total_amount: eb('total_amount', '+', amount),
      version: eb('version', '+', 1),
    }))
    .where('id', '=', orderId)
    .execute();
}

// The order's first sale, once approved: upsells charge its card on its MID
export async function findApprovedInitialSale(tx: Tx, orderId: string) {
  return tx
    .selectFrom('sales.transactions')
    .selectAll()
    .where('order_id', '=', orderId)
    .where('transaction_type', '=', 'sale')
    .where('charge_role', '=', 'initial')
    .where('status', '=', 'approved')
    .executeTakeFirst();
}

// Each approved sale of the order, with what was taken back (refunds and voids that may
// still succeed, as the refund cap counts them) and whether an approved void cancelled it
export async function findSaleReversals(tx: Tx, orderId: string) {
  const { rows } = await sql<{ id: string; amount: string; reversed: string; voided: boolean }>`
    SELECT s.id, s.amount::text,
           COALESCE(sum(r.amount) FILTER (WHERE r.status NOT IN ('declined', 'failed', 'cancelled')), 0)::text AS reversed,
           COALESCE(bool_or(r.transaction_type = 'void' AND r.status = 'approved'), false) AS voided
    FROM sales.transactions s
    LEFT JOIN sales.transactions r
      ON r.client_id = s.client_id AND r.parent_transaction_id = s.id
     AND r.transaction_type IN ('refund', 'void')
    WHERE s.order_id = ${orderId}::uuid AND s.transaction_type = 'sale' AND s.status = 'approved'
    GROUP BY s.id, s.amount`.execute(tx);
  return rows.map((r) => ({
    id: r.id,
    amount: Number(r.amount),
    reversed: Number(r.reversed),
    voided: r.voided,
  }));
}

const NOT_COPIED = new Set(['id', 'created_at', 'updated_at', 'requested_at']);

// A correction (provider sync): a copy of the wrong row with the provider's result, linked
// to it. Never sent anywhere, so no idempotency key and no actor: the sync made it.
export async function insertCorrection(
  tx: Tx,
  wrongId: string,
  id: string,
  result: TransactionResult,
) {
  const wrong = await tx
    .selectFrom('sales.transactions')
    .selectAll()
    .where('id', '=', wrongId)
    .executeTakeFirstOrThrow();
  // everything but the row's own id and timestamps
  const copy = Object.fromEntries(
    Object.entries(wrong).filter(([column]) => !NOT_COPIED.has(column)),
  ) as Omit<typeof wrong, 'id' | 'created_at' | 'updated_at' | 'requested_at'>;
  await tx
    .insertInto('sales.transactions')
    .values({
      ...copy,
      ...result,
      id,
      root_transaction_id: wrong.root_transaction_id,
      corrects_transaction_id: wrongId,
      source: 'reconciliation',
      idempotency_key: null,
      actor_api_key_id: null,
      actor_user_id: null,
    })
    .execute();
}

// The correction already recorded for a row, if any
export async function findCorrection(tx: Tx, wrongId: string) {
  return tx
    .selectFrom('sales.transactions')
    .select(['id', 'status'])
    .where('corrects_transaction_id', '=', wrongId)
    .executeTakeFirst();
}

// Another approved sale for the same item (a cascade that NMI shows charged twice)
export async function hasOtherApprovedSale(tx: Tx, itemId: string, exceptId: string) {
  const row = await tx
    .selectFrom('sales.transactions')
    .select('id')
    .where('order_item_id', '=', itemId)
    .where('transaction_type', '=', 'sale')
    .where('status', '=', 'approved')
    .where('id', '<>', exceptId)
    .where((eb) =>
      eb.or([
        eb('corrects_transaction_id', 'is', null),
        eb('corrects_transaction_id', '<>', exceptId),
      ]),
    )
    .executeTakeFirst();
  return row !== undefined;
}

export async function reasonCodeOf(tx: Tx, reasonCodeId: string | null): Promise<string | null> {
  if (!reasonCodeId) {
    return null;
  }
  const row = await tx
    .selectFrom('ref.reason_codes')
    .select('code')
    .where('id', '=', reasonCodeId)
    .executeTakeFirst();
  return row?.code ?? null;
}

// What starting a subscription needs from a paid first order: the order, its main item and
// the approved first sale (its card and MID)
export async function findSubscriptionOrigin(tx: Tx, orderId: string) {
  return tx
    .selectFrom('sales.orders as o')
    .innerJoin('sales.order_items as i', (j) =>
      j
        .onRef('i.client_id', '=', 'o.client_id')
        .onRef('i.order_id', '=', 'o.id')
        .on('i.role', '=', 'main'),
    )
    .innerJoin('sales.transactions as t', (j) =>
      j
        .onRef('t.client_id', '=', 'o.client_id')
        .onRef('t.order_id', '=', 'o.id')
        .on('t.transaction_type', '=', 'sale')
        .on('t.charge_role', '=', 'initial')
        .on('t.status', '=', 'approved'),
    )
    .select([
      'o.order_type',
      'o.campaign_id',
      'o.customer_id',
      'i.id as order_item_id',
      'i.offer_id',
      'i.quantity',
      't.payment_method_id',
      't.mid_id',
    ])
    .where('o.id', '=', orderId)
    .orderBy('t.created_at')
    .executeTakeFirst();
}

// The first order and its main item belong to the subscription they started, as cycle 0
export async function linkOrderToSubscription(
  tx: Tx,
  orderId: string,
  orderItemId: string,
  subscriptionId: string,
) {
  await tx
    .updateTable('sales.orders')
    .set({ subscription_id: subscriptionId, cycle_no: 0 })
    .where('id', '=', orderId)
    .where('subscription_id', 'is', null)
    .execute();
  await tx
    .updateTable('sales.order_items')
    .set({ subscription_id: subscriptionId })
    .where('id', '=', orderItemId)
    .where('subscription_id', 'is', null)
    .execute();
}

// The order that bills a subscription's cycle (one per cycle: orders_subscription_cycle_key)
export async function findCycleOrder(tx: Tx, subscriptionId: string, cycleNo: number) {
  return tx
    .selectFrom('sales.orders')
    .selectAll()
    .where('subscription_id', '=', subscriptionId)
    .where('cycle_no', '=', cycleNo)
    .executeTakeFirst();
}

// The order's latest sale attempt (a re-attempt links to it and counts on from it)
export async function findLastSaleAttempt(tx: Tx, orderId: string) {
  return tx
    .selectFrom('sales.transactions')
    .select([
      'id',
      'root_transaction_id',
      'attempt_no',
      'status',
      'decline_code',
      'payment_method_id',
      'card_brand',
    ])
    .where('order_id', '=', orderId)
    .where('transaction_type', '=', 'sale')
    .orderBy('attempt_no', 'desc')
    .orderBy('created_at', 'desc')
    .executeTakeFirst();
}

// What a subscription follows when one of its orders is paid or fails: the order's type and
// cycle, and the MID of its approved sale
export async function findOrderForSubscription(tx: Tx, orderId: string) {
  const order = await tx
    .selectFrom('sales.orders')
    .select(['order_type', 'subscription_id', 'cycle_no'])
    .where('id', '=', orderId)
    .executeTakeFirst();
  if (!order) {
    return undefined;
  }
  const sale = await tx
    .selectFrom('sales.transactions')
    .select('mid_id')
    .where('order_id', '=', orderId)
    .where('transaction_type', '=', 'sale')
    .where('status', '=', 'approved')
    .orderBy('created_at', 'desc')
    .executeTakeFirst();
  return { ...order, approvedMidId: sale?.mid_id ?? null };
}

// What a decline allows (ref.decline_codes)
export async function findDeclineRule(tx: Tx, code: string) {
  return tx
    .selectFrom('ref.decline_codes')
    .select([
      'is_retryable',
      'is_hard',
      sql<number>`coalesce(extract(epoch FROM default_min_wait), 0)::int`.as('min_wait_seconds'),
    ])
    .where('code', '=', code)
    .executeTakeFirst();
}

// The card network's retry limits in force (ref.retry_limits), per card
export async function findRetryLimits(tx: Tx, network: string) {
  return tx
    .selectFrom('ref.retry_limits')
    .select([
      'network',
      'max_count',
      'counts',
      sql<number>`extract(epoch FROM "window")::int`.as('window_seconds'),
    ])
    .where('network', '=', network)
    .where('scope', '=', 'card')
    .where('is_active', '=', true)
    .where('effective_on', '<=', sql<Date>`current_date`)
    .where((eb) =>
      eb.or([eb('ended_on', 'is', null), eb('ended_on', '>', sql<Date>`current_date`)]),
    )
    .execute();
}

// Charges on one card (every order and charge role) in the window before `until`: all
// attempts, or only declines
export async function countCardSales(
  tx: Tx,
  input: { paymentMethodId: string; until: Date; windowSeconds: number; declinedOnly: boolean },
): Promise<number> {
  let query = tx
    .selectFrom('sales.transactions')
    .select((eb) => eb.fn.countAll<string>().as('n'))
    .where('payment_method_id', '=', input.paymentMethodId)
    .where('transaction_type', '=', 'sale')
    .where(
      'created_at',
      '>',
      sql<Date>`${input.until}::timestamptz - make_interval(secs => ${input.windowSeconds})`,
    );
  if (input.declinedOnly) {
    query = query.where('status', '=', 'declined');
  }
  const row = await query.executeTakeFirstOrThrow();
  return Number(row.n);
}

// now() + the given seconds, from the database clock
export async function secondsFromNow(tx: Tx, seconds: number): Promise<Date> {
  const { rows } = await sql<{
    at: Date;
  }>`SELECT now() + make_interval(secs => ${seconds}) AS at`.execute(tx);
  const row = rows[0];
  if (!row) {
    throw new Error('secondsFromNow: no row');
  }
  return row.at;
}
