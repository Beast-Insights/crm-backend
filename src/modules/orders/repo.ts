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
      't.decline_code',
      'd.customer_message',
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
