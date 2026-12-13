import type { Ctx } from '../../platform/context.js';
import { type Db, type Tx, withClient } from '../../platform/db.js';
import { AppError } from '../../platform/errors.js';
import { writeEvent } from '../../platform/events.js';
import { uuidv7 } from '../../platform/ids.js';
import { fromMinorUnits } from '../../platform/money.js';
import { toPublicId } from '../../platform/public-id.js';
import { type BillingCycle, type BillingPlan, billingPlanInTx } from '../catalog/service.js';
import {
  cancelPendingRetries,
  daysFromNow,
  dbTimes,
  findDueSubscriptionIds,
  findPendingRetries,
  findPendingRetry,
  findReasonCode,
  findSubscription,
  findSubscriptionByOriginItem,
  findSubscriptionIdsToResume,
  finishRetry,
  insertRetrySchedule,
  insertSubscription,
  listSubscriptions as listSubscriptionRows,
  lockSubscription,
  lockSubscriptionIfFree,
  reasonCodesOf,
  type SubscriptionChange,
  updateSubscription,
} from './repo.js';
import type {
  CancelSubscriptionBody,
  ListSubscriptionsQuery,
  PauseSubscriptionBody,
  RestartSubscriptionBody,
  ResumeSubscriptionBody,
  SubscriptionResponse,
} from './schemas.js';

// The subscriptions module's public interface. Other modules call these functions only.

// Two numbers, kept apart:
//   cycle_no (orders, subscriptions.current_cycle_no): which bill this is. 0 = the first
//     order, then 1, 2, 3, … one order each, for as long as it runs.
//   the offer's step (offer_cycles.cycle_no): which price it bills at. A repeating step bills
//     every cycle from then on, so cycle 7 of "trial, then monthly" is still step 1.
export function stepForCycle(cycles: BillingCycle[], cycleNo: number): BillingCycle | null {
  let step = cycles.find((c) => c.cycleNo === 0) ?? null;
  for (let n = 0; n < cycleNo && step; n += 1) {
    if (!step.isRepeating) {
      const nextStepNo: number = step.cycleNo + 1;
      step = cycles.find((c) => c.cycleNo === nextStepNo) ?? null;
    }
  }
  return step;
}

// What is billed after cycle `cycleNo`: the next cycle's number, its step (price) and the days
// until it (the current step's days_to_next). null: nothing more to bill.
export function nextCycleAfter(
  cycles: BillingCycle[],
  cycleNo: number,
): { cycleNo: number; cycle: BillingCycle; daysToNext: number } | null {
  const current = stepForCycle(cycles, cycleNo);
  const daysToNext = current?.daysToNext ?? null;
  if (!current || daysToNext === null) {
    return null;
  }
  const next = stepForCycle(cycles, cycleNo + 1);
  return next ? { cycleNo: cycleNo + 1, cycle: next, daysToNext } : null;
}

export type StartSubscriptionInput = {
  orderId: string;
  orderItemId: string;
  customerId: string;
  campaignId: string;
  offerId: string;
  quantity: number;
  paymentMethodId: string;
  midId: string | null;
};

// Called when a first order is paid, in its transaction. Starts the subscription if the
// offer bills again; the next bill is the first order's paid time + cycle 0's days_to_next.
// Returns the subscription's id (also when it already existed), or null for an offer that
// never bills again (one_time, or a single last cycle).
export async function startSubscriptionInTx(
  tx: Tx,
  ctx: Ctx,
  input: StartSubscriptionInput,
): Promise<string | null> {
  const plan = await billingPlanInTx(tx, input.offerId);
  const next = plan.offerKind === 'one_time' ? null : nextCycleAfter(plan.cycles, 0);
  if (!next) {
    return null;
  }
  const id = uuidv7();
  const nextAmount = next.cycle.priceAmount * input.quantity;
  const created = await insertSubscription(
    tx,
    {
      client_id: ctx.clientId,
      id,
      customer_id: input.customerId,
      campaign_id: input.campaignId,
      offer_id: input.offerId,
      origin_order_id: input.orderId,
      origin_order_item_id: input.orderItemId,
      quantity: input.quantity,
      payment_method_id: input.paymentMethodId,
      next_amount: nextAmount,
      currency: next.cycle.currency,
      offer_snapshot: JSON.stringify(toSnapshot(plan)),
      last_mid_id: input.midId,
    },
    next.daysToNext,
  );
  if (!created) {
    return (await findSubscriptionByOriginItem(tx, input.orderItemId))?.id ?? null;
  }
  await writeEvent(tx, ctx, {
    eventType: 'subscription.created',
    entityType: 'subscription',
    entityId: id,
    orderId: input.orderId,
    customerId: input.customerId,
    payload: {
      offer_id: input.offerId,
      next_cycle_no: next.cycleNo,
      next_amount: nextAmount,
      days_to_next: next.daysToNext,
    },
  });
  return id;
}

export async function listSubscriptions(
  db: Db,
  ctx: Ctx,
  query: ListSubscriptionsQuery,
): Promise<SubscriptionResponse[]> {
  return withClient(db, ctx.clientId, async (tx) => {
    const rows = await listSubscriptionRows(tx, {
      customerId: query.customer_id,
      status: query.status,
      limit: query.limit,
    });
    return responsesInTx(tx, rows);
  });
}

export async function getSubscription(db: Db, ctx: Ctx, id: string): Promise<SubscriptionResponse> {
  return withClient(db, ctx.clientId, async (tx) => {
    const row = await findSubscription(tx, id);
    if (!row) {
      throw notFound();
    }
    return responseInTx(tx, row);
  });
}

// ── Changes (M7 step 2). Each locks the subscription, checks its status, writes the new
// state and its event in one transaction, and answers with the subscription as it is now.
//
//   active ──pause──> paused ──resume──> active
//   active | paused | failed ──cancel──> cancelled
//   cancelled | failed ──restart──> active
// completed is final. Anything else is 409 SUBSCRIPTION_STATE_CONFLICT.

export async function cancelSubscription(
  db: Db,
  ctx: Ctx,
  id: string,
  body: CancelSubscriptionBody,
): Promise<SubscriptionResponse> {
  return changeSubscription(db, ctx, id, ['active', 'paused', 'failed'], async (tx, row) => {
    const reasonId = await requireReason(tx, 'cancel', body.reason_code);
    const { now } = await dbTimes(tx, null);
    return {
      change: {
        status: 'cancelled',
        cancelled_at: now,
        cancelled_by: body.cancelled_by,
        cancel_reason_code_id: reasonId,
        next_bill_at: null,
        next_amount: null,
        paused_until: null,
      },
      event: {
        eventType: 'subscription.cancelled',
        reasonCode: body.reason_code,
        payload: { from_status: row.status, cancelled_by: body.cancelled_by },
      },
    };
  });
}

export async function pauseSubscription(
  db: Db,
  ctx: Ctx,
  id: string,
  body: PauseSubscriptionBody,
): Promise<SubscriptionResponse> {
  return changeSubscription(db, ctx, id, ['active'], async (tx) => {
    const reasonId = await requireReason(tx, 'pause', body.reason_code);
    const { now } = await dbTimes(tx, null);
    const resumeAt = body.resume_at ? new Date(body.resume_at) : null;
    return {
      // the bill date stays: resuming picks it up again, or now if it passed meanwhile
      change: {
        status: 'paused',
        paused_at: now,
        paused_until: resumeAt,
        pause_reason_code_id: reasonId,
      },
      event: {
        eventType: 'subscription.paused',
        reasonCode: body.reason_code,
        payload: { resume_at: resumeAt?.toISOString() ?? null },
      },
    };
  });
}

export async function resumeSubscription(
  db: Db,
  ctx: Ctx,
  id: string,
  body: ResumeSubscriptionBody,
): Promise<SubscriptionResponse> {
  return changeSubscription(db, ctx, id, ['paused'], async (tx, row) => {
    const nextBillAt = body.next_bill_at
      ? new Date(body.next_bill_at)
      : (await dbTimes(tx, row.next_bill_at)).at_least_now;
    return {
      change: {
        status: 'active',
        next_bill_at: nextBillAt,
        paused_at: null,
        paused_until: null,
        pause_reason_code_id: null,
      },
      event: {
        eventType: 'subscription.resumed',
        payload: { next_bill_at: nextBillAt.toISOString() },
      },
    };
  });
}

export async function restartSubscription(
  db: Db,
  ctx: Ctx,
  id: string,
  body: RestartSubscriptionBody,
): Promise<SubscriptionResponse> {
  return changeSubscription(db, ctx, id, ['cancelled', 'failed'], async (tx, row) => {
    // it bills the cycle that would have come next, at the price frozen at purchase
    const next = nextCycleAfter(billingPlanOf(row.offer_snapshot).cycles, row.current_cycle_no);
    if (!next) {
      throw new AppError(
        'SUBSCRIPTION_STATE_CONFLICT',
        409,
        'This subscription has no cycle left to bill',
        { status: row.status },
      );
    }
    await requireReason(tx, 'restart', body.reason_code);
    const nextBillAt = new Date(body.next_bill_at);
    const nextAmount = next.cycle.priceAmount * row.quantity;
    return {
      change: {
        status: 'active',
        next_bill_at: nextBillAt,
        next_amount: nextAmount,
        cancelled_at: null,
        cancelled_by: null,
        cancel_reason_code_id: null,
        failed_at: null,
        paused_at: null,
        paused_until: null,
        pause_reason_code_id: null,
      },
      event: {
        eventType: 'subscription.restarted',
        reasonCode: body.reason_code,
        payload: {
          from_status: row.status,
          next_bill_at: nextBillAt.toISOString(),
          next_amount: nextAmount,
          next_cycle_no: next.cycleNo,
        },
      },
    };
  });
}

// ── The rebill engine's side (M7 step 3). The engine itself is in the orders module, which
// owns orders and charges; these read and move the subscription.

export async function dueSubscriptionIdsInTx(tx: Tx, limit: number): Promise<string[]> {
  return findDueSubscriptionIds(tx, limit);
}

// Paused subscriptions whose resume_at has come resume by themselves, each with its event.
// The bill date is kept, or now if it passed while paused, like a resume call.
export async function resumeDueSubscriptions(db: Db, ctx: Ctx, limit: number): Promise<number> {
  const ids = await withClient(db, ctx.clientId, (tx) => findSubscriptionIdsToResume(tx, limit));
  let resumed = 0;
  for (const id of ids) {
    resumed += await withClient(db, ctx.clientId, async (tx) => {
      const row = await lockSubscriptionIfFree(tx, id);
      if (
        row?.status !== 'paused' ||
        !row.paused_until ||
        row.paused_until > (await dbTimes(tx, null)).now
      ) {
        return 0;
      }
      const nextBillAt = (await dbTimes(tx, row.next_bill_at)).at_least_now;
      await updateSubscription(tx, id, {
        status: 'active',
        next_bill_at: nextBillAt,
        paused_at: null,
        paused_until: null,
        pause_reason_code_id: null,
      });
      await writeEvent(tx, ctx, {
        eventType: 'subscription.resumed',
        entityType: 'subscription',
        entityId: id,
        orderId: row.origin_order_id,
        customerId: row.customer_id,
        payload: { next_bill_at: nextBillAt.toISOString(), by: 'resume_at' },
      });
      return 1;
    });
  }
  return resumed;
}

export type DueRebill = {
  subscriptionId: string;
  customerId: string;
  campaignId: string;
  offerId: string;
  originOrderId: string;
  paymentMethodId: string;
  lastMidId: string | null;
  quantity: number;
  currency: string;
  // the cycle this rebill bills (its order's cycle_no), and its step: the price frozen at purchase
  cycleNo: number;
  cycle: BillingCycle;
  amount: number;
  previousCycleNo: number;
};

// Locks a due subscription for its rebill (in the caller's transaction) and says what to
// bill. null: not due any more, not active, or another run holds it.
export async function claimDueRebillInTx(tx: Tx, id: string): Promise<DueRebill | null> {
  const row = await lockSubscriptionIfFree(tx, id);
  if (row?.status !== 'active' || !row.next_bill_at || row.next_amount === null) {
    return null;
  }
  if (row.next_bill_at > (await dbTimes(tx, null)).now) {
    return null;
  }
  const next = nextCycleAfter(billingPlanOf(row.offer_snapshot).cycles, row.current_cycle_no);
  if (!next) {
    return null;
  }
  return {
    subscriptionId: row.id,
    customerId: row.customer_id,
    campaignId: row.campaign_id,
    offerId: row.offer_id,
    originOrderId: row.origin_order_id,
    paymentMethodId: row.payment_method_id,
    lastMidId: row.last_mid_id,
    quantity: row.quantity,
    currency: row.currency,
    cycleNo: next.cycleNo,
    cycle: next.cycle,
    // next_amount, not the cycle price: a restart sets it, and it is what the customer sees
    amount: row.next_amount,
    previousCycleNo: row.current_cycle_no,
  };
}

// A rebill order was paid (straight away, or later through the status checker or a
// correction from NMI): the subscription moves to that cycle and schedules the next one,
// or completes after its last. Billed from the time it was paid. Runs once per cycle.
export async function recordRebillPaidInTx(
  tx: Tx,
  ctx: Ctx,
  paid: { subscriptionId: string; cycleNo: number; orderId: string; midId: string | null },
): Promise<void> {
  const row = await lockSubscription(tx, paid.subscriptionId);
  if (!row || row.current_cycle_no >= paid.cycleNo) {
    return;
  }
  // a decline NMI corrected to approved: its retry is no longer needed
  const waiting = await findPendingRetry(tx, paid.orderId);
  if (waiting) {
    await finishRetry(tx, waiting.id, { status: 'cancelled', skip_reason: 'paid meanwhile' });
  }
  const plan = billingPlanOf(row.offer_snapshot);
  const next = nextCycleAfter(plan.cycles, paid.cycleNo);
  const change: SubscriptionChange = { current_cycle_no: paid.cycleNo, last_mid_id: paid.midId };
  const events: { eventType: string; payload: Record<string, unknown> }[] = [
    {
      eventType: 'subscription.rebilled',
      payload: { cycle_no: paid.cycleNo, order_id: paid.orderId },
    },
  ];
  if (!next) {
    Object.assign(change, { status: 'completed', next_bill_at: null, next_amount: null });
    events.push({ eventType: 'subscription.completed', payload: { last_cycle_no: paid.cycleNo } });
  } else if (row.status !== 'cancelled') {
    // a failed subscription whose decline NMI corrected to approved is active again
    Object.assign(change, {
      next_bill_at: await daysFromNow(tx, next.daysToNext),
      next_amount: next.cycle.priceAmount * row.quantity,
      ...(row.status === 'failed' ? { status: 'active', failed_at: null } : {}),
    });
  }
  await updateSubscription(tx, row.id, change);
  for (const event of events) {
    await writeEvent(tx, ctx, {
      ...event,
      entityType: 'subscription',
      entityId: row.id,
      orderId: paid.orderId,
      customerId: row.customer_id,
    });
  }
}

// A rebill order was declined or failed and won't be retried (a never-retry decline, the
// attempts or a network limit used up, or nothing was sent): the subscription stops. A
// restart bills the same cycle again on the same order.
export async function recordRebillFailedInTx(
  tx: Tx,
  ctx: Ctx,
  failed: { subscriptionId: string; cycleNo: number; orderId: string; reason: string },
): Promise<void> {
  const row = await lockSubscription(tx, failed.subscriptionId);
  if (row?.status !== 'active' || row.current_cycle_no >= failed.cycleNo) {
    return;
  }
  await updateSubscription(tx, row.id, {
    status: 'failed',
    failed_at: (await dbTimes(tx, null)).now,
    next_bill_at: null,
  });
  await cancelPendingRetries(tx, row.id, `subscription failed: ${failed.reason}`);
  await writeEvent(tx, ctx, {
    eventType: 'subscription.failed',
    entityType: 'subscription',
    entityId: row.id,
    orderId: failed.orderId,
    customerId: row.customer_id,
    payload: { cycle_no: failed.cycleNo, reason: failed.reason },
  });
}

// A declined rebill will be tried again: a retry_schedules row (the audit of what was decided)
// and the subscription's next_bill_at moved to it, so the rebill engine picks it up then and
// charges the same order again. The subscription stays active.
export async function scheduleRebillRetryInTx(
  tx: Tx,
  ctx: Ctx,
  retry: {
    subscriptionId: string;
    cycleNo: number;
    orderId: string;
    rootTransactionId: string;
    attemptNo: number;
    runAt: Date;
    declineCode: string | null;
  },
): Promise<void> {
  const row = await lockSubscription(tx, retry.subscriptionId);
  if (row?.status !== 'active' || row.current_cycle_no >= retry.cycleNo) {
    return;
  }
  await insertRetrySchedule(tx, {
    client_id: ctx.clientId,
    id: uuidv7(),
    order_id: retry.orderId,
    root_transaction_id: retry.rootTransactionId,
    attempt_no: retry.attemptNo,
    run_at: retry.runAt,
  });
  await updateSubscription(tx, row.id, { next_bill_at: retry.runAt });
  await writeEvent(tx, ctx, {
    eventType: 'subscription.retry_scheduled',
    entityType: 'subscription',
    entityId: row.id,
    orderId: retry.orderId,
    customerId: row.customer_id,
    payload: {
      cycle_no: retry.cycleNo,
      attempt_no: retry.attemptNo,
      run_at: retry.runAt.toISOString(),
      decline_code: retry.declineCode,
    },
  });
}

// The rebill engine is charging the order again: its waiting retry (if this is one; a
// restart has none) is done, with the attempt it made
export async function takeRebillRetryInTx(
  tx: Tx,
  orderId: string,
  resultTransactionId: string,
): Promise<void> {
  const retry = await findPendingRetry(tx, orderId);
  if (retry) {
    await finishRetry(tx, retry.id, { status: 'done', result_transaction_id: resultTransactionId });
  }
}

// The order's waiting retry won't run (e.g. a network limit reached meanwhile)
export async function skipRebillRetryInTx(tx: Tx, orderId: string, reason: string): Promise<void> {
  const retry = await findPendingRetry(tx, orderId);
  if (retry) {
    await finishRetry(tx, retry.id, { status: 'skipped', skip_reason: reason });
  }
}

// The blocklist refused a rebill: the subscription is cancelled, by the blocklist
export async function cancelForBlocklistInTx(
  tx: Tx,
  ctx: Ctx,
  blocked: { subscriptionId: string; orderId: string },
): Promise<void> {
  const row = await lockSubscription(tx, blocked.subscriptionId);
  if (!row || row.status === 'cancelled' || row.status === 'completed') {
    return;
  }
  await updateSubscription(tx, row.id, {
    status: 'cancelled',
    cancelled_at: (await dbTimes(tx, null)).now,
    cancelled_by: 'blocklist',
    next_bill_at: null,
    next_amount: null,
    paused_until: null,
  });
  await cancelPendingRetries(tx, row.id, 'cancelled by the blocklist');
  await writeEvent(tx, ctx, {
    eventType: 'subscription.cancelled',
    entityType: 'subscription',
    entityId: row.id,
    orderId: blocked.orderId,
    customerId: row.customer_id,
    payload: { from_status: row.status, cancelled_by: 'blocklist' },
  });
}

type Row = NonNullable<Awaited<ReturnType<typeof findSubscription>>>;
type Change = {
  change: SubscriptionChange;
  event: { eventType: string; reasonCode?: string; payload: Record<string, unknown> };
};

async function changeSubscription(
  db: Db,
  ctx: Ctx,
  id: string,
  allowedFrom: string[],
  decide: (tx: Tx, row: Row) => Promise<Change>,
): Promise<SubscriptionResponse> {
  return withClient(db, ctx.clientId, async (tx) => {
    const row = await lockSubscription(tx, id);
    if (!row) {
      throw notFound();
    }
    if (!allowedFrom.includes(row.status)) {
      throw new AppError(
        'SUBSCRIPTION_STATE_CONFLICT',
        409,
        `A ${row.status} subscription can't be changed this way`,
        { status: row.status },
      );
    }
    const { change, event } = await decide(tx, row);
    await updateSubscription(tx, id, change);
    if (change.status === 'cancelled') {
      // a declined rebill waiting for its retry is never charged after a cancel
      await cancelPendingRetries(tx, id, 'subscription cancelled');
    }
    await writeEvent(tx, ctx, {
      ...event,
      entityType: 'subscription',
      entityId: id,
      orderId: row.origin_order_id,
      customerId: row.customer_id,
    });
    const updated = await findSubscription(tx, id);
    if (!updated) {
      throw notFound();
    }
    return responseInTx(tx, updated);
  });
}

async function requireReason(tx: Tx, category: string, code: string): Promise<string> {
  const reason = await findReasonCode(tx, category, code);
  if (!reason) {
    throw new AppError('REASON_CODE_NOT_FOUND', 400, `Unknown ${category} reason "${code}"`, {
      field: 'reason_code',
    });
  }
  return reason.id;
}

function notFound() {
  return new AppError('SUBSCRIPTION_NOT_FOUND', 404, 'Subscription not found', { field: 'id' });
}

function reasonIds(rows: Row[]): string[] {
  return rows.flatMap((r) =>
    [r.pause_reason_code_id, r.cancel_reason_code_id].filter((x): x is string => x !== null),
  );
}

// offer_snapshot: the offer's cycles frozen at purchase, so later edits to the offer never
// change what an existing subscriber pays
type SnapshotCycle = {
  cycle_no: number;
  offer_cycle_id: string;
  product_id: string;
  price_amount: number;
  currency: string;
  days_to_next: number | null;
  is_repeating: boolean;
  is_trial: boolean;
  is_shippable: boolean;
};
type Snapshot = { offer_kind: string; cycles: SnapshotCycle[] };

function toSnapshot(plan: BillingPlan): Snapshot {
  return {
    offer_kind: plan.offerKind,
    cycles: plan.cycles.map((c) => ({
      cycle_no: c.cycleNo,
      offer_cycle_id: c.offerCycleId,
      product_id: c.productId,
      price_amount: c.priceAmount,
      currency: c.currency,
      days_to_next: c.daysToNext,
      is_repeating: c.isRepeating,
      is_trial: c.isTrial,
      is_shippable: c.isShippable,
    })),
  };
}

export function billingPlanOf(snapshot: unknown): BillingPlan {
  const s = snapshot as Snapshot;
  return {
    offerKind: s.offer_kind,
    cycles: s.cycles.map((c) => ({
      cycleNo: c.cycle_no,
      offerCycleId: c.offer_cycle_id,
      productId: c.product_id,
      priceAmount: c.price_amount,
      currency: c.currency,
      daysToNext: c.days_to_next,
      isRepeating: c.is_repeating,
      isTrial: c.is_trial,
      isShippable: c.is_shippable,
    })),
  };
}

type PendingRetry = { attemptNo: number; runAt: Date };

async function responseInTx(tx: Tx, row: Row): Promise<SubscriptionResponse> {
  const [response] = await responsesInTx(tx, [row]);
  if (!response) {
    throw new Error('responseInTx: no response');
  }
  return response;
}

async function responsesInTx(tx: Tx, rows: Row[]): Promise<SubscriptionResponse[]> {
  const codes = await reasonCodesOf(tx, reasonIds(rows));
  const retries = new Map(
    (
      await findPendingRetries(
        tx,
        rows.map((r) => r.id),
      )
    ).map((r) => [r.subscription_id, { attemptNo: r.attempt_no, runAt: r.run_at }]),
  );
  return rows.map((row) => subscriptionResponse(row, codes, retries.get(row.id)));
}

function subscriptionResponse(
  row: Row,
  codes: Map<string, string>,
  retry?: PendingRetry,
): SubscriptionResponse {
  const code = (id: string | null) => (id ? (codes.get(id) ?? null) : null);
  const plan = billingPlanOf(row.offer_snapshot);
  return {
    object: 'subscription',
    id: toPublicId('subscription', row.id),
    status: row.status as SubscriptionResponse['status'],
    customer_id: toPublicId('customer', row.customer_id),
    campaign_id: toPublicId('campaign', row.campaign_id),
    offer_id: toPublicId('offer', row.offer_id),
    origin_order_id: toPublicId('order', row.origin_order_id),
    payment_method_id: toPublicId('payment_method', row.payment_method_id),
    quantity: row.quantity,
    current_cycle_no: row.current_cycle_no,
    next_bill_at: row.next_bill_at?.toISOString() ?? null,
    next_amount: row.next_amount === null ? null : fromMinorUnits(row.next_amount, row.currency),
    currency: row.currency,
    last_mid_id: row.last_mid_id ? toPublicId('mid', row.last_mid_id) : null,
    billing_plan: plan.cycles.map((c) => ({
      cycle_no: c.cycleNo,
      price_amount: fromMinorUnits(c.priceAmount, c.currency),
      days_to_next: c.daysToNext,
      is_repeating: c.isRepeating,
      is_trial: c.isTrial,
    })),
    retry: retry ? { attempt_no: retry.attemptNo, run_at: retry.runAt.toISOString() } : null,
    paused_at: row.paused_at?.toISOString() ?? null,
    resume_at: row.paused_until?.toISOString() ?? null,
    pause_reason_code: code(row.pause_reason_code_id),
    cancelled_at: row.cancelled_at?.toISOString() ?? null,
    cancelled_by: row.cancelled_by,
    cancel_reason_code: code(row.cancel_reason_code_id),
    created_at: row.created_at.toISOString(),
  };
}
