import { sql, type Updateable } from 'kysely';

import type { Tx } from '../../platform/db.js';
import type { DB } from '../../platform/db-types.js';

// SQL for subscriptions only. No other module imports this file.

export type NewSubscription = {
  client_id: number;
  id: string;
  customer_id: string;
  campaign_id: string;
  offer_id: string;
  origin_order_id: string;
  origin_order_item_id: string;
  quantity: number;
  payment_method_id: string;
  next_amount: number;
  currency: string;
  offer_snapshot: string;
  last_mid_id: string | null;
};

// One subscription per first-order item. Returns null when that item already has one (a
// late correction approving the same sale again), so it's never created twice.
export async function insertSubscription(
  tx: Tx,
  row: NewSubscription,
  daysToNextBill: number,
): Promise<string | null> {
  const nextBillAt = sql<Date>`now() + make_interval(days => ${daysToNextBill})`;
  const inserted = await tx
    .insertInto('sales.subscriptions')
    .values({
      ...row,
      status: 'active',
      current_cycle_no: 0,
      next_bill_at: nextBillAt,
      original_next_bill_at: nextBillAt,
    })
    .onConflict((oc) => oc.columns(['client_id', 'origin_order_item_id']).doNothing())
    .returning('id')
    .executeTakeFirst();
  return inserted?.id ?? null;
}

export async function findSubscriptionByOriginItem(tx: Tx, orderItemId: string) {
  return tx
    .selectFrom('sales.subscriptions')
    .select('id')
    .where('origin_order_item_id', '=', orderItemId)
    .executeTakeFirst();
}

export async function findSubscription(tx: Tx, id: string) {
  return tx.selectFrom('sales.subscriptions').selectAll().where('id', '=', id).executeTakeFirst();
}

export async function listSubscriptions(
  tx: Tx,
  filter: { customerId?: string; status?: string; limit: number },
) {
  let query = tx.selectFrom('sales.subscriptions').selectAll();
  if (filter.customerId) {
    query = query.where('customer_id', '=', filter.customerId);
  }
  if (filter.status) {
    query = query.where('status', '=', filter.status);
  }
  return query.orderBy('created_at', 'desc').orderBy('id', 'desc').limit(filter.limit).execute();
}

// The subscription, locked until the transaction ends: a change reads its state and writes
// the next one without anyone changing it in between
export async function lockSubscription(tx: Tx, id: string) {
  return tx
    .selectFrom('sales.subscriptions')
    .selectAll()
    .where('id', '=', id)
    .forUpdate()
    .executeTakeFirst();
}

export type SubscriptionChange = Updateable<DB['sales.subscriptions']>;

export async function updateSubscription(tx: Tx, id: string, change: SubscriptionChange) {
  await tx
    .updateTable('sales.subscriptions')
    .set((eb) => ({ ...change, version: eb('version', '+', 1) }))
    .where('id', '=', id)
    .execute();
}

// now(), or the later of the given time and now(), from the database clock
export async function dbTimes(tx: Tx, notBefore: Date | null) {
  const { rows } = await sql<{ now: Date; at_least_now: Date }>`
    SELECT now() AS now, greatest(${notBefore}::timestamptz, now()) AS at_least_now`.execute(tx);
  const row = rows[0];
  if (!row) {
    throw new Error('dbTimes: no row');
  }
  return row;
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

export async function reasonCodesOf(tx: Tx, ids: string[]): Promise<Map<string, string>> {
  if (ids.length === 0) {
    return new Map();
  }
  const rows = await tx
    .selectFrom('ref.reason_codes')
    .select(['id', 'code'])
    .where('id', 'in', ids)
    .execute();
  return new Map(rows.map((r) => [r.id, r.code]));
}

// Active subscriptions whose bill date has come, oldest first
export async function findDueSubscriptionIds(tx: Tx, limit: number): Promise<string[]> {
  const rows = await tx
    .selectFrom('sales.subscriptions')
    .select('id')
    .where('status', '=', 'active')
    .where('next_bill_at', '<=', sql<Date>`now()`)
    .orderBy('next_bill_at')
    .limit(limit)
    .execute();
  return rows.map((r) => r.id);
}

// Paused subscriptions whose resume_at has come
export async function findSubscriptionIdsToResume(tx: Tx, limit: number): Promise<string[]> {
  const rows = await tx
    .selectFrom('sales.subscriptions')
    .select('id')
    .where('status', '=', 'paused')
    .where('paused_until', '<=', sql<Date>`now()`)
    .orderBy('paused_until')
    .limit(limit)
    .execute();
  return rows.map((r) => r.id);
}

// Locks a subscription for the rebill engine. SKIP LOCKED: one another run (or a person's
// change) holds is left alone, never waited for; that run bills it, or it's due next time.
export async function lockSubscriptionIfFree(tx: Tx, id: string) {
  return tx
    .selectFrom('sales.subscriptions')
    .selectAll()
    .where('id', '=', id)
    .forUpdate()
    .skipLocked()
    .executeTakeFirst();
}

// now() + the given days, from the database clock
export async function daysFromNow(tx: Tx, days: number): Promise<Date> {
  const { rows } = await sql<{
    at: Date;
  }>`SELECT now() + make_interval(days => ${days}) AS at`.execute(tx);
  const row = rows[0];
  if (!row) {
    throw new Error('daysFromNow: no row');
  }
  return row.at;
}

export async function insertRetrySchedule(
  tx: Tx,
  row: {
    client_id: number;
    id: string;
    order_id: string;
    root_transaction_id: string;
    attempt_no: number;
    run_at: Date;
  },
) {
  await tx
    .insertInto('sales.retry_schedules')
    .values({ ...row, trigger: 'scheduler', decided_by: 'policy', status: 'pending' })
    .execute();
}

// The order's retry still waiting to run, locked
export async function findPendingRetry(tx: Tx, orderId: string) {
  return tx
    .selectFrom('sales.retry_schedules')
    .selectAll()
    .where('order_id', '=', orderId)
    .where('status', '=', 'pending')
    .forUpdate()
    .executeTakeFirst();
}

export async function finishRetry(
  tx: Tx,
  id: string,
  change: {
    status: 'done' | 'skipped' | 'cancelled';
    result_transaction_id?: string;
    skip_reason?: string;
  },
) {
  await tx
    .updateTable('sales.retry_schedules')
    .set((eb) => ({ ...change, version: eb('version', '+', 1) }))
    .where('id', '=', id)
    .execute();
}

// Every retry still waiting on one of the subscription's orders is cancelled
export async function cancelPendingRetries(tx: Tx, subscriptionId: string, reason: string) {
  await tx
    .updateTable('sales.retry_schedules')
    .set((eb) => ({ status: 'cancelled', skip_reason: reason, version: eb('version', '+', 1) }))
    .where('status', '=', 'pending')
    .where('order_id', 'in', (eb) =>
      eb.selectFrom('sales.orders').select('id').where('subscription_id', '=', subscriptionId),
    )
    .execute();
}

// The retry waiting for each subscription, if any (shown on the subscription)
export async function findPendingRetries(tx: Tx, subscriptionIds: string[]) {
  if (subscriptionIds.length === 0) {
    return [];
  }
  return tx
    .selectFrom('sales.retry_schedules as r')
    .innerJoin('sales.orders as o', (j) =>
      j.onRef('o.client_id', '=', 'r.client_id').onRef('o.id', '=', 'r.order_id'),
    )
    .select(['o.subscription_id', 'r.attempt_no', 'r.run_at', 'o.cycle_no'])
    .where('r.status', '=', 'pending')
    .where('o.subscription_id', 'in', subscriptionIds)
    .execute();
}
