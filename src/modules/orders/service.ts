import type { ChargeResult } from '../../adapters/nmi/map-response.js';
import {
  type NmiAccount,
  nmiRefund,
  type NmiResult,
  nmiSale,
  nmiVoid,
} from '../../adapters/nmi/nmi.js';
import { nmiQuery, resultFromAction } from '../../adapters/nmi/query.js';
import type { Vgs } from '../../adapters/vgs/vgs.js';
import type { Ctx } from '../../platform/context.js';
import { type Db, type Tx, withClient } from '../../platform/db.js';
import { AppError } from '../../platform/errors.js';
import { writeEvent } from '../../platform/events.js';
import { markChargeSent } from '../../platform/idempotency.js';
import { uuidv7 } from '../../platform/ids.js';
import { fromMinorUnits, toMinorUnits } from '../../platform/money.js';
import { ProviderCallError } from '../../platform/provider-http.js';
import { toPublicId } from '../../platform/public-id.js';
import { resolveSecret } from '../../platform/secrets.js';
import {
  activeMidInTx,
  type MidChoice,
  planOrderInTx,
  planUpsellInTx,
  providerAccountInTx,
  rebillMidInTx,
} from '../catalog/service.js';
import {
  attachCardInTx,
  type CardForCharge,
  cardForChargeInTx,
  type CardOnCustomer,
  checkBlocklistInTx,
  customersInTx,
  markCardOnFileInTx,
  paymentMethodsInTx,
  upsertCustomerForOrderInTx,
} from '../customers/service.js';
import {
  cancelForBlocklistInTx,
  claimDueRebillInTx,
  type DueRebill,
  dueSubscriptionIdsInTx,
  recordRebillFailedInTx,
  recordRebillPaidInTx,
  resumeDueSubscriptions,
  scheduleRebillRetryInTx,
  skipRebillRetryInTx,
  startSubscriptionInTx,
  takeRebillRetryInTx,
} from '../subscriptions/service.js';
import {
  addToOrderTotals,
  countCardSales,
  countOrderItems,
  findApprovedInitialSale,
  findCorrection,
  findCycleOrder,
  findDeclineRule,
  findLastSaleAttempt,
  findOrder,
  findOrderForSubscription,
  findOrderItems,
  findOrderPaymentMethods,
  findReasonCode,
  findRecentSameOrder,
  findRetryLimits,
  findSaleReversals,
  findSubscription,
  findSubscriptionOrigin,
  findTransaction,
  findTransactions,
  findUnresolvedTransactions,
  hasApprovedVoid,
  hasOtherApprovedSale,
  insertCorrection,
  insertOrder,
  insertOrderItem,
  insertTransaction,
  linkOrderToSubscription,
  nextOrderNo,
  reasonCodeOf,
  resolveIfUnresolved,
  resolveTransaction,
  searchOrders,
  secondsFromNow,
  setItemsStatus,
  setItemStatus,
  setOrderStatus,
  sumRefunded,
  type TransactionResult,
} from './repo.js';
import type {
  AddUpsellBody,
  CreateOrderBody,
  ListOrdersQuery,
  OrderResponse,
  OrderSummaryResponse,
  RefundBody,
  TransactionResponse,
  VoidBody,
} from './schemas.js';

// The orders module: create and charge an order, read orders, refund and void charges.
// Payment rules (docs/PAYMENTS.md):
// - every charge row and the idempotency checkpoint commit BEFORE the charge is sent
// - a call with no answer leaves the charge `unknown` and is never sent again
// - our transaction id is NMI's orderid (sales, refunds, voids)
// - a decline cascades to the next MID once, WITHOUT the CVV (until the QSA confirms), only
//   if the bank allows a retry (ref.decline_codes) and the card networks' limits are kept
// - NMI rules (duplicate, bad data) and provider errors never cascade

export type PaymentsDeps = { db: Db; vgs: Vgs; env?: NodeJS.ProcessEnv };

const MAX_ATTEMPTS = 2;
const DEFAULT_NMI_URL = 'https://sandbox.nmi.com/api';

export function nmiAccount(
  mid: Pick<MidChoice, 'providerAccountId' | 'apiBaseUrl' | 'credentialsSecretRef'>,
  env?: NodeJS.ProcessEnv,
): NmiAccount {
  if (!mid.credentialsSecretRef) {
    throw new AppError('PROVIDER_NOT_CONFIGURED', 500, 'The provider account has no credentials');
  }
  return {
    providerAccountId: mid.providerAccountId,
    apiBaseUrl: mid.apiBaseUrl ?? DEFAULT_NMI_URL,
    securityKey: resolveSecret(mid.credentialsSecretRef, env),
  };
}

function resultColumns(result: ChargeResult): TransactionResult {
  return {
    status: result.status,
    failure_source: result.failureSource,
    decline_code: result.declineCode,
    raw_response_code: result.rawResponseCode,
    raw_response_text: result.rawResponseText,
    provider_txn_id: result.providerTxnId,
    auth_code: result.authCode,
    avs_result_raw: result.avsResultRaw,
    cvv_result_raw: result.cvvResultRaw,
    cvv_check: result.cvvCheck,
    amount_authorized: null,
    provider_data: JSON.stringify(result.providerData),
    processed_at: new Date(),
    resolved_by: 'sync',
  };
}

const UNKNOWN_RESULT: TransactionResult = {
  status: 'unknown',
  failure_source: null,
  decline_code: null,
  raw_response_code: null,
  raw_response_text: null,
  provider_txn_id: null,
  auth_code: null,
  avs_result_raw: null,
  cvv_result_raw: null,
  cvv_check: null,
  amount_authorized: null,
  provider_data: '{}',
  processed_at: null,
  resolved_by: null,
};

// POST /v1/orders. Returns 201 when the result is known, 202 when it isn't (never charge again).
export async function createOrder(
  deps: PaymentsDeps,
  ctx: Ctx,
  body: CreateOrderBody,
): Promise<{ httpStatus: 201 | 202; order: OrderResponse }> {
  const { db, vgs } = deps;
  const item = body.items[0];
  if (!item) {
    throw new AppError('VALIDATION_FAILED', 400, 'One item is required');
  }
  const plan = await withClient(db, ctx.clientId, (tx) =>
    planOrderInTx(tx, body.campaign_id, item.offer_id),
  );
  if (plan.currency !== body.currency) {
    throw new AppError('CURRENCY_MISMATCH', 400, `This campaign charges in ${plan.currency}`, {
      field: 'currency',
    });
  }

  // Card details from VGS (BIN, last 4, brand, fingerprint), before anything is written
  const card = body.payment.card;
  const details = await vgs.cardDetails(db, ctx, {
    panAlias: card.number,
    expMonth: card.exp_month,
    expYear: card.exp_year,
  });

  const subtotal = plan.unitPriceAmount * item.quantity;
  const orderId = uuidv7();
  const created = await withClient(db, ctx.clientId, async (tx) => {
    const customer = await upsertCustomerForOrderInTx(tx, ctx, {
      email: body.customer.email,
      firstName: body.customer.first_name,
      lastName: body.customer.last_name,
      phone: body.customer.phone ?? null,
      billing: body.billing_address,
    });
    // A double submit: refused before anything is written or sent. The customer upsert above
    // locks the customer row, so two submits at the same moment are checked one after the other.
    await refuseDuplicateCheckoutInTx(tx, plan.duplicateOrderWindowSeconds, {
      customerId: customer.customerId,
      campaignId: plan.campaignId,
      currency: plan.currency,
      totalAmount: subtotal,
    });
    const paymentMethod = await attachCardInTx(tx, ctx, {
      customerId: customer.customerId,
      billingAddressId: customer.billingAddressId,
      card: details,
      expMonth: card.exp_month,
      expYear: card.exp_year,
      hasCvv: card.cvv !== undefined,
    });
    const orderItemId = uuidv7();
    await insertOrder(tx, {
      client_id: ctx.clientId,
      id: orderId,
      order_no: await nextOrderNo(tx, ctx.clientId),
      client_order_ref: body.client_order_ref ?? null,
      order_type: plan.offerKind === 'one_time' ? 'straight_sale' : 'subscription_initial',
      customer_id: customer.customerId,
      campaign_id: plan.campaignId,
      root_order_id: orderId,
      affiliate_ref_raw: body.attribution?.affiliate_ref ?? null,
      sub_id_raw: body.attribution?.sub_id ?? null,
      click_id: body.attribution?.click_id ?? null,
      landing_url: body.context?.landing_url ?? null,
      ip: body.context?.ip ?? null,
      user_agent: body.context?.user_agent ?? null,
      billing_address_id: customer.billingAddressId,
      billing_address_snapshot: JSON.stringify(customer.billingSnapshot),
      currency: plan.currency,
      subtotal_amount: subtotal,
      total_amount: subtotal,
      created_by_api_key_id: ctx.actor.type === 'api_key' ? ctx.actor.id : null,
      created_by_user_id: ctx.actor.type === 'user' ? ctx.actor.id : null,
    });
    await insertOrderItem(tx, {
      client_id: ctx.clientId,
      id: orderItemId,
      order_id: orderId,
      campaign_offer_id: plan.campaignOfferId,
      offer_id: plan.offerId,
      offer_cycle_id: plan.offerCycleId,
      product_id: plan.productId,
      role: 'main',
      position: 0,
      quantity: item.quantity,
      unit_price_amount: plan.unitPriceAmount,
      total_amount: subtotal,
      currency: plan.currency,
    });
    await writeEvent(tx, ctx, {
      eventType: 'order.created',
      entityType: 'order',
      entityId: orderId,
      orderId,
      customerId: customer.customerId,
      payload: { total_amount: subtotal, currency: plan.currency },
    });

    // the blocklist, before anything is sent: a block rejects the order here
    const screen = await checkBlocklistInTx(tx, ctx, {
      stage: 'checkout',
      appliesTo: plan.offerKind === 'one_time' ? 'straight_sale' : 'initial',
      campaignId: plan.campaignId,
      productIds: [plan.productId],
      customerId: customer.customerId,
      orderId,
      email: body.customer.email,
      phone: body.customer.phone ?? null,
      country: body.billing_address.country,
      ip: body.context?.ip ?? null,
      card: {
        bin: details.bin,
        last4: details.last4,
        fingerprint: details.fingerprint,
        fingerprintScope: details.fingerprint ? 'vgs' : null,
      },
      address: body.billing_address,
    });
    if (screen.outcome === 'blocked') {
      await setOrderStatus(tx, orderId, 'rejected');
      await setItemsStatus(tx, orderId, 'cancelled');
      await writeEvent(tx, ctx, {
        eventType: 'order.rejected',
        entityType: 'order',
        entityId: orderId,
        orderId,
        customerId: customer.customerId,
        payload: { reason: screen.reason, match_types: screen.matchTypes },
      });
    }
    return { customer, paymentMethod, orderItemId, blocked: screen.outcome === 'blocked' };
  });

  if (created.blocked) {
    ctx.log.info({ orderId }, 'order rejected by the blocklist; nothing sent');
    return { httpStatus: 201, order: await getOrder(db, ctx, orderId) };
  }

  if (plan.mids.length === 0) {
    await withClient(db, ctx.clientId, async (tx) => {
      await setOrderStatus(tx, orderId, 'failed');
      await writeEvent(tx, ctx, {
        eventType: 'order.failed',
        entityType: 'order',
        entityId: orderId,
        orderId,
        payload: { reason: 'no_mid' },
      });
    });
    ctx.log.error(
      { orderId, campaignId: plan.campaignId },
      'order failed: campaign has no active MID',
    );
    return { httpStatus: 201, order: await getOrder(db, ctx, orderId) };
  }

  const outcome = await chargeWithCascade(deps, ctx, {
    orderId,
    orderItemId: created.orderItemId,
    customerId: created.customer.customerId,
    amount: subtotal,
    currency: plan.currency,
    mids: plan.mids,
    card: created.paymentMethod,
    panAlias: card.number,
    cvvAlias: card.cvv ?? null,
    expMonth: card.exp_month,
    expYear: card.exp_year,
    body,
    startsSubscription: plan.offerKind !== 'one_time',
  });
  return { httpStatus: outcome === 'unknown' ? 202 : 201, order: await getOrder(db, ctx, orderId) };
}

// The same customer, campaign and amount while an earlier checkout is pending or paid, within
// the campaign's window: 409 DUPLICATE_ORDER, naming the earlier order. NMI no longer blocks
// it once "Include Order ID" is on, because each order sends its own orderid.
async function refuseDuplicateCheckoutInTx(
  tx: Tx,
  windowSeconds: number,
  match: { customerId: string; campaignId: string; currency: string; totalAmount: number },
): Promise<void> {
  if (windowSeconds === 0) {
    return;
  }
  const earlier = await findRecentSameOrder(tx, match, windowSeconds);
  if (earlier) {
    throw new AppError(
      'DUPLICATE_ORDER',
      409,
      'The same order was placed moments ago; it is not charged again',
      { order_id: toPublicId('order', earlier.id), order_status: earlier.status },
    );
  }
}

async function chargeWithCascade(
  deps: PaymentsDeps,
  ctx: Ctx,
  input: {
    orderId: string;
    orderItemId: string;
    customerId: string;
    amount: number;
    currency: string;
    mids: MidChoice[];
    card: CardOnCustomer;
    panAlias: string;
    cvvAlias: string | null;
    expMonth: number;
    expYear: number;
    body: CreateOrderBody;
    // the first charge of a subscription: NMI is told it starts a recurring sequence
    startsSubscription: boolean;
  },
): Promise<'approved' | 'declined' | 'failed' | 'unknown'> {
  const { db, vgs } = deps;
  let rootId: string | null = null;
  let previousId: string | null = null;
  let last: 'approved' | 'declined' | 'failed' | 'unknown' = 'failed';

  for (const [index, mid] of input.mids.slice(0, MAX_ATTEMPTS).entries()) {
    const attemptNo = index + 1;
    const transactionId = uuidv7();
    rootId ??= transactionId;
    const cvvUsable =
      attemptNo === 1 &&
      input.cvvAlias !== null &&
      input.card.cvvExpiresAt !== null &&
      input.card.cvvExpiresAt.getTime() > Date.now();

    // 1. the charge row and the idempotency checkpoint commit before anything is sent
    await withClient(db, ctx.clientId, async (tx) => {
      await insertTransaction(tx, {
        client_id: ctx.clientId,
        id: transactionId,
        order_id: input.orderId,
        order_item_id: input.orderItemId,
        transaction_type: 'sale',
        charge_role: 'initial',
        root_transaction_id: rootId ?? transactionId,
        retry_of_transaction_id: previousId,
        attempt_no: attemptNo,
        retry_kind: attemptNo > 1 ? 'cascade' : null,
        payment_method_id: input.card.paymentMethodId,
        payment_method_token_id: input.card.tokenId,
        provider_account_id: mid.providerAccountId,
        mid_id: mid.midId,
        amount: input.amount,
        currency: input.currency,
        initiated_by: 'customer',
        cof_type: 'cit_first_store',
        is_cvv_sent: cvvUsable,
        source: 'api',
        card_bin: input.card.bin,
        card_last4: input.card.last4,
        card_brand: input.card.brand,
        descriptor_sent: mid.descriptor,
        idempotency_key: ctx.idempotencyKey ?? null,
        actor_api_key_id: ctx.actor.type === 'api_key' ? ctx.actor.id : null,
        actor_user_id: ctx.actor.type === 'user' ? ctx.actor.id : null,
      });
      await markChargeSent(tx, ctx, transactionId);
    });

    // 2. send it
    let result: NmiResult;
    try {
      result = await nmiSale(
        db,
        ctx,
        nmiAccount(mid, deps.env),
        {
          transactionId,
          processorId: mid.processorId,
          amount: input.amount,
          currency: input.currency,
          panAlias: input.panAlias,
          cvvAlias: cvvUsable ? input.cvvAlias : null,
          expMonth: input.expMonth,
          expYear: input.expYear,
          billing: {
            firstName: input.body.customer.first_name,
            lastName: input.body.customer.last_name,
            line1: input.body.billing_address.line1,
            line2: input.body.billing_address.line2 ?? null,
            city: input.body.billing_address.city,
            region: input.body.billing_address.region ?? null,
            postalCode: input.body.billing_address.postal_code,
            country: input.body.billing_address.country,
            phone: input.body.customer.phone ?? null,
          },
          ip: input.body.context?.ip ?? null,
          initiatedBy: 'customer',
          storedCredential: 'stored',
          initialProviderTxnId: null,
          ...(input.startsSubscription ? { billingMethod: 'initial_recurring' as const } : {}),
        },
        vgs.outbound,
      );
    } catch (error) {
      if (!(error instanceof ProviderCallError)) {
        throw error;
      }
      // 3a. no answer: unknown. Never sent again; resolved by a status query (the resolver).
      await withClient(db, ctx.clientId, async (tx) => {
        await resolveTransaction(tx, transactionId, UNKNOWN_RESULT);
        await writeEvent(tx, ctx, {
          eventType: 'transaction.unknown',
          entityType: 'transaction',
          entityId: transactionId,
          orderId: input.orderId,
          payload: { outbound_request_id: error.outboundRequestId },
        });
      });
      ctx.log.warn({ orderId: input.orderId, transactionId }, 'charge result unknown');
      return 'unknown';
    }

    // 3b. record the answer
    last = result.status;
    const stop = await withClient(db, ctx.clientId, async (tx) => {
      await resolveTransaction(tx, transactionId, resultColumns(result));
      await writeEvent(tx, ctx, {
        eventType: `transaction.${result.status}`,
        entityType: 'transaction',
        entityId: transactionId,
        orderId: input.orderId,
        customerId: input.customerId,
        payload: { amount: input.amount, attempt_no: attemptNo, decline_code: result.declineCode },
      });
      if (result.status === 'approved') {
        await markOrderPaid(tx, ctx, input.orderId, input.customerId, input.card.paymentMethodId);
      }
      return result.status === 'declined' && attemptNo < MAX_ATTEMPTS
        ? cascadeRefusalInTx(tx, result.declineCode, input.card)
        : null;
    });
    ctx.log.info(
      { orderId: input.orderId, transactionId, attemptNo, status: result.status },
      'charge answered',
    );
    if (result.status !== 'declined') {
      break;
    }
    if (stop) {
      ctx.log.info({ orderId: input.orderId, transactionId, reason: stop }, 'decline not cascaded');
      break;
    }
    previousId = transactionId;
  }

  if (last === 'declined' || last === 'failed') {
    const status = last;
    await withClient(db, ctx.clientId, (tx) =>
      markOrderUnpaid(tx, ctx, input.orderId, input.customerId, status),
    );
  }
  return last;
}

// Why a declined checkout must not be tried on the next MID, or null if it may: the bank said
// never (a hard decline: stolen card, expired card, stop recurring, …), or one more attempt
// on this card would break a card network's limit. A new MID is still the same card to Visa
// and Mastercard.
async function cascadeRefusalInTx(
  tx: Tx,
  declineCode: string | null,
  card: CardOnCustomer,
): Promise<string | null> {
  const rule = declineCode ? await findDeclineRule(tx, declineCode) : undefined;
  if (rule && (!rule.is_retryable || rule.is_hard)) {
    return `never retried: ${declineCode ?? ''}`;
  }
  return networkLimitReachedInTx(tx, {
    paymentMethodId: card.paymentMethodId,
    brand: card.brand,
    at: await secondsFromNow(tx, 0),
  });
}

async function markOrderPaid(
  tx: Tx,
  ctx: Ctx,
  orderId: string,
  customerId: string,
  paymentMethodId: string | null,
) {
  await setOrderStatus(tx, orderId, 'approved');
  await setItemsStatus(tx, orderId, 'paid');
  if (paymentMethodId) {
    await markCardOnFileInTx(tx, paymentMethodId);
  }
  await writeEvent(tx, ctx, {
    eventType: 'order.approved',
    entityType: 'order',
    entityId: orderId,
    orderId,
    customerId,
  });
  await subscriptionFollowsPaidOrderInTx(tx, ctx, orderId);
}

// A paid order moves its subscription on. Every path that marks an order paid comes here
// (checkout, the rebill engine, a correction from NMI, the status checker), so a sale NMI
// approved late still starts or advances its subscription; a second call changes nothing.
//   first order of a recurring offer → starts the subscription
//   rebill order → the subscription moves to that cycle
async function subscriptionFollowsPaidOrderInTx(tx: Tx, ctx: Ctx, orderId: string) {
  const order = await findOrderForSubscription(tx, orderId);
  if (order?.order_type === 'rebill' && order.subscription_id && order.cycle_no !== null) {
    await recordRebillPaidInTx(tx, ctx, {
      subscriptionId: order.subscription_id,
      cycleNo: order.cycle_no,
      orderId,
      midId: order.approvedMidId,
    });
    return;
  }
  const origin = await findSubscriptionOrigin(tx, orderId);
  if (origin?.order_type !== 'subscription_initial' || !origin.payment_method_id) {
    return;
  }
  const subscriptionId = await startSubscriptionInTx(tx, ctx, {
    orderId,
    orderItemId: origin.order_item_id,
    customerId: origin.customer_id,
    campaignId: origin.campaign_id,
    offerId: origin.offer_id,
    quantity: origin.quantity,
    paymentMethodId: origin.payment_method_id,
    midId: origin.mid_id,
  });
  if (subscriptionId) {
    await linkOrderToSubscription(tx, orderId, origin.order_item_id, subscriptionId);
  }
}

// A rebill order that ended declined or failed is tried again later, or stops its
// subscription (docs/PAYMENTS.md "Rebill retries")
async function subscriptionFollowsUnpaidOrderInTx(
  tx: Tx,
  ctx: Ctx,
  orderId: string,
  status: string,
) {
  const order = await findOrderForSubscription(tx, orderId);
  if (order?.order_type !== 'rebill' || !order.subscription_id || order.cycle_no === null) {
    return;
  }
  const decision = await rebillRetryDecisionInTx(tx, orderId);
  if (decision.retry) {
    await scheduleRebillRetryInTx(tx, ctx, {
      subscriptionId: order.subscription_id,
      cycleNo: order.cycle_no,
      orderId,
      rootTransactionId: decision.rootTransactionId,
      attemptNo: decision.attemptNo,
      runAt: decision.runAt,
      declineCode: decision.declineCode,
    });
    return;
  }
  await recordRebillFailedInTx(tx, ctx, {
    subscriptionId: order.subscription_id,
    cycleNo: order.cycle_no,
    orderId,
    reason: `${status}: ${decision.reason}`,
  });
}

// ── Rebill retries: the CRM's policy (decided 12 Dec: the CRM owns the schedule and the
// networks' limits; routing picks the MID for each attempt). Days to wait after attempt
// 1, 2, 3 of a cycle; attempt 4 is the last. A decline's own minimum wait (retry_later: 3
// days) is kept if longer.
export const REBILL_RETRY_DAYS = [1, 3, 5];

type RetryDecision =
  | {
      retry: true;
      runAt: Date;
      attemptNo: number;
      rootTransactionId: string;
      declineCode: string | null;
    }
  | { retry: false; reason: string };

async function rebillRetryDecisionInTx(tx: Tx, orderId: string): Promise<RetryDecision> {
  const last = await findLastSaleAttempt(tx, orderId);
  if (!last) {
    return { retry: false, reason: 'nothing was sent (card or MID unusable)' };
  }
  const rule = last.decline_code ? await findDeclineRule(tx, last.decline_code) : undefined;
  if (rule && (!rule.is_retryable || rule.is_hard)) {
    return { retry: false, reason: `never retried: ${last.decline_code ?? ''}` };
  }
  const days = REBILL_RETRY_DAYS[last.attempt_no - 1];
  if (days === undefined) {
    return { retry: false, reason: `all ${String(REBILL_RETRY_DAYS.length + 1)} attempts used` };
  }
  const runAt = await secondsFromNow(tx, Math.max(days * 86_400, rule?.min_wait_seconds ?? 0));
  if (last.payment_method_id) {
    const limit = await networkLimitReachedInTx(tx, {
      paymentMethodId: last.payment_method_id,
      brand: last.card_brand,
      at: runAt,
    });
    if (limit) {
      return { retry: false, reason: limit };
    }
  }
  return {
    retry: true,
    runAt,
    attemptNo: last.attempt_no + 1,
    rootTransactionId: last.root_transaction_id,
    declineCode: last.decline_code,
  };
}

// Whether one more attempt on this card at `at` would break a card network's limit
// (ref.retry_limits): returns why, or null. Counts every sale on the card, any order.
async function networkLimitReachedInTx(
  tx: Tx,
  card: { paymentMethodId: string; brand: string | null; at: Date },
): Promise<string | null> {
  if (!card.brand) {
    return null;
  }
  for (const limit of await findRetryLimits(tx, card.brand.toLowerCase())) {
    const declinedOnly = limit.counts === 'declines';
    const count = await countCardSales(tx, {
      paymentMethodId: card.paymentMethodId,
      until: card.at,
      windowSeconds: limit.window_seconds,
      declinedOnly,
    });
    // declines: another try is allowed while fewer than the limit; attempts: this one counts
    if (declinedOnly ? count >= limit.max_count : count + 1 > limit.max_count) {
      const hours = limit.window_seconds / 3600;
      const window = hours >= 48 ? `${String(hours / 24)} days` : `${String(hours)} hours`;
      return `${limit.network} limit: ${String(limit.max_count)} ${limit.counts} in ${window}`;
    }
  }
  return null;
}

async function markOrderUnpaid(
  tx: Tx,
  ctx: Ctx,
  orderId: string,
  customerId: string,
  status: 'declined' | 'failed',
) {
  await setOrderStatus(tx, orderId, status);
  await setItemsStatus(tx, orderId, 'failed');
  await writeEvent(tx, ctx, {
    eventType: `order.${status}`,
    entityType: 'order',
    entityId: orderId,
    orderId,
    customerId,
  });
  await subscriptionFollowsUnpaidOrderInTx(tx, ctx, orderId, status);
}

// POST /v1/orders/{id}/upsells (ORDERS-API A4). Charges an upsell offer on the card and MID
// of the order's approved first sale. No CVV (it is never kept after the first charge),
// marked as a stored-card charge the customer started, linked to the first sale's NMI id.
// A declined upsell fails only its item; the order stays approved. Never cascaded.
export async function addUpsell(
  deps: PaymentsDeps,
  ctx: Ctx,
  orderId: string,
  body: AddUpsellBody,
): Promise<{ httpStatus: 201 | 202; order: OrderResponse }> {
  const { db } = deps;
  const itemId = uuidv7();
  const transactionId = uuidv7();
  const started = await withClient(db, ctx.clientId, async (tx) => {
    const order = await findOrder(tx, orderId);
    if (!order) {
      throw new AppError('ORDER_NOT_FOUND', 404, 'Order not found');
    }
    const first = await findApprovedInitialSale(tx, orderId);
    if (order.status !== 'approved' || !first?.provider_txn_id || !first.payment_method_id) {
      throw new AppError('ORDER_NOT_PAID', 409, 'Upsells can be added only to a paid order');
    }
    const plan = await planUpsellInTx(tx, order.campaign_id, body.offer_id);
    if (plan.currency !== order.currency) {
      throw new AppError('CURRENCY_MISMATCH', 400, `This order is in ${order.currency}`);
    }
    const mid = await activeMidInTx(tx, first.mid_id);
    const card = await cardForChargeInTx(
      tx,
      first.payment_method_id,
      first.payment_method_token_id ?? '',
    );
    const customer = (await customersInTx(tx, [order.customer_id])).get(order.customer_id);
    if (!customer) {
      throw new Error('order without customer');
    }
    const billing = (order.billing_address_snapshot ?? {}) as Record<string, string | null>;
    const amount = plan.unitPriceAmount * body.quantity;

    const screen = await checkBlocklistInTx(tx, ctx, {
      stage: 'upsell',
      appliesTo: 'upsell',
      campaignId: order.campaign_id,
      productIds: [plan.productId],
      customerId: order.customer_id,
      orderId,
      email: customer.email,
      phone: customer.phone,
      country: billing.country ?? '',
      ip: order.ip,
      card,
      address: {
        line1: billing.line1 ?? '',
        line2: billing.line2,
        city: billing.city ?? '',
        region: billing.region,
        postal_code: billing.postal_code ?? '',
        country: billing.country ?? '',
      },
    });
    const blocked = screen.outcome === 'blocked';
    await insertOrderItem(tx, {
      client_id: ctx.clientId,
      id: itemId,
      order_id: orderId,
      campaign_offer_id: plan.campaignOfferId,
      offer_id: plan.offerId,
      offer_cycle_id: plan.offerCycleId,
      product_id: plan.productId,
      role: 'upsell',
      position: await countOrderItems(tx, orderId),
      quantity: body.quantity,
      unit_price_amount: plan.unitPriceAmount,
      total_amount: amount,
      currency: order.currency,
      status: blocked ? 'cancelled' : 'pending',
    });
    await writeEvent(tx, ctx, {
      eventType: blocked ? 'order_item.rejected' : 'order_item.added',
      entityType: 'order_item',
      entityId: itemId,
      orderId,
      customerId: order.customer_id,
      payload: {
        role: 'upsell',
        amount,
        ...(screen.outcome === 'blocked' ? { match_types: screen.matchTypes } : {}),
      },
    });
    if (blocked) {
      return null;
    }

    // the charge row and the idempotency checkpoint commit before anything is sent
    await insertTransaction(tx, {
      client_id: ctx.clientId,
      id: transactionId,
      order_id: orderId,
      order_item_id: itemId,
      transaction_type: 'sale',
      charge_role: 'upsell',
      root_transaction_id: transactionId,
      attempt_no: 1,
      payment_method_id: card.paymentMethodId,
      payment_method_token_id: card.tokenId,
      provider_account_id: mid.providerAccountId,
      mid_id: mid.midId,
      amount,
      currency: order.currency,
      initiated_by: 'customer',
      cof_type: 'cit_stored',
      is_cvv_sent: false,
      initial_provider_txn_id_sent: first.provider_txn_id,
      source: 'api',
      card_bin: card.bin,
      card_last4: card.last4,
      card_brand: card.brand,
      descriptor_sent: mid.descriptor,
      idempotency_key: ctx.idempotencyKey ?? null,
      actor_api_key_id: ctx.actor.type === 'api_key' ? ctx.actor.id : null,
      actor_user_id: ctx.actor.type === 'user' ? ctx.actor.id : null,
    });
    await markChargeSent(tx, ctx, transactionId);
    return { order, first, mid, card, customer, billing, amount };
  });

  if (!started) {
    ctx.log.info({ orderId, itemId }, 'upsell rejected by the blocklist; nothing sent');
    return { httpStatus: 201, order: await getOrder(db, ctx, orderId) };
  }

  let result: NmiResult;
  try {
    result = await nmiSale(
      db,
      ctx,
      nmiAccount(started.mid, deps.env),
      {
        transactionId,
        processorId: started.mid.processorId,
        amount: started.amount,
        currency: started.order.currency,
        panAlias: started.card.token,
        cvvAlias: null,
        expMonth: started.card.expMonth,
        expYear: started.card.expYear,
        billing: {
          firstName: started.customer.first_name ?? '',
          lastName: started.customer.last_name ?? '',
          line1: started.billing.line1 ?? '',
          line2: started.billing.line2 ?? null,
          city: started.billing.city ?? '',
          region: started.billing.region ?? null,
          postalCode: started.billing.postal_code ?? '',
          country: started.billing.country ?? '',
          phone: started.customer.phone,
        },
        ip: started.order.ip,
        initiatedBy: 'customer',
        storedCredential: 'used',
        initialProviderTxnId: started.first.provider_txn_id,
      },
      deps.vgs.outbound,
    );
  } catch (error) {
    if (!(error instanceof ProviderCallError)) {
      throw error;
    }
    // no answer: unknown, never re-sent; the status checker settles it
    await withClient(db, ctx.clientId, async (tx) => {
      await resolveTransaction(tx, transactionId, UNKNOWN_RESULT);
      await writeEvent(tx, ctx, {
        eventType: 'transaction.unknown',
        entityType: 'transaction',
        entityId: transactionId,
        orderId,
        payload: { charge_role: 'upsell', outbound_request_id: error.outboundRequestId },
      });
    });
    ctx.log.warn({ orderId, transactionId }, 'upsell result unknown');
    return { httpStatus: 202, order: await getOrder(db, ctx, orderId) };
  }

  await withClient(db, ctx.clientId, async (tx) => {
    await resolveTransaction(tx, transactionId, resultColumns(result));
    await writeEvent(tx, ctx, {
      eventType: `transaction.${result.status}`,
      entityType: 'transaction',
      entityId: transactionId,
      orderId,
      customerId: started.order.customer_id,
      payload: {
        amount: started.amount,
        charge_role: 'upsell',
        decline_code: result.declineCode,
      },
    });
    await recordUpsellResult(tx, ctx, {
      orderId,
      itemId,
      customerId: started.order.customer_id,
      amount: started.amount,
      status: result.status,
    });
  });
  ctx.log.info({ orderId, transactionId, status: result.status }, 'upsell answered');
  if (result.declineCode === 'duplicate_transaction') {
    // Our orderid is new for every charge, so NMI blocks an upsell only when the merchant
    // compares card + amount alone: a gateway setting, not a customer problem.
    ctx.log.error(
      {
        alert: 'nmi_duplicate_rule_on_upsell',
        orderId,
        transactionId,
        midId: started.mid.midId,
      },
      'NMI blocked an upsell as a duplicate: turn on "Include Order ID when performing Duplicate Transaction check" for this NMI merchant',
    );
  }
  return { httpStatus: 201, order: await getOrder(db, ctx, orderId) };
}

// An upsell's result: paid adds it to the order's total; a decline fails only its item
async function recordUpsellResult(
  tx: Tx,
  ctx: Ctx,
  upsell: { orderId: string; itemId: string; customerId: string; amount: number; status: string },
) {
  const paid = upsell.status === 'approved';
  await setItemStatus(tx, upsell.itemId, paid ? 'paid' : 'failed');
  if (paid) {
    await addToOrderTotals(tx, upsell.orderId, upsell.amount);
  }
  await writeEvent(tx, ctx, {
    eventType: paid ? 'order_item.paid' : 'order_item.failed',
    entityType: 'order_item',
    entityId: upsell.itemId,
    orderId: upsell.orderId,
    customerId: upsell.customerId,
    payload: { role: 'upsell', amount: upsell.amount },
  });
}

// Whether the order, subscription or sale exists for this client (RLS hides everyone else's).
// For notes.
export async function salesRecordExistsInTx(
  tx: Tx,
  kind: 'order' | 'subscription' | 'transaction',
  id: string,
): Promise<boolean> {
  const find = { order: findOrder, subscription: findSubscription, transaction: findTransaction };
  return (await find[kind](tx, id)) !== undefined;
}

export async function getOrder(db: Db, ctx: Ctx, id: string): Promise<OrderResponse> {
  return withClient(db, ctx.clientId, async (tx) => {
    const order = await findOrder(tx, id);
    if (!order) {
      throw new AppError('ORDER_NOT_FOUND', 404, 'Order not found');
    }
    const [items, transactions, customers] = await Promise.all([
      findOrderItems(tx, id),
      findTransactions(tx, [id]),
      customersInTx(tx, [order.customer_id]),
    ]);
    const cards = await paymentMethodsInTx(
      tx,
      transactions.flatMap((t) => (t.payment_method_id ? [t.payment_method_id] : [])),
    );
    const sales = transactions.filter((t) => t.transaction_type === 'sale');
    const lastSale = sales.at(-1);
    const card = lastSale?.payment_method_id ? cards.get(lastSale.payment_method_id) : undefined;
    const customer = customers.get(order.customer_id);
    if (!customer) {
      throw new Error('order without customer');
    }
    const refunded = new Map<string, number>();
    for (const t of transactions) {
      if (
        t.parent_transaction_id &&
        (t.transaction_type === 'refund' || t.transaction_type === 'void') &&
        !['declined', 'failed', 'cancelled'].includes(t.status)
      ) {
        refunded.set(
          t.parent_transaction_id,
          (refunded.get(t.parent_transaction_id) ?? 0) + t.amount,
        );
      }
    }
    const money = (amount: number) => fromMinorUnits(amount, order.currency);
    return {
      object: 'order',
      id: toPublicId('order', order.id),
      order_no: order.order_no,
      client_order_ref: order.client_order_ref,
      status: order.status as OrderResponse['status'],
      currency: order.currency,
      campaign_id: toPublicId('campaign', order.campaign_id),
      subtotal_amount: money(order.subtotal_amount),
      shipping_amount: money(order.shipping_amount),
      tax_amount: money(order.tax_amount),
      total_amount: money(order.total_amount),
      customer: {
        id: customer.id,
        customer_no: customer.customer_no,
        email: customer.email,
        first_name: customer.first_name,
        last_name: customer.last_name,
      },
      payment_method: card
        ? {
            id: card.id,
            display_label: card.display_label,
            brand: card.brand,
            last4: card.last4,
            exp_month: card.exp_month,
            exp_year: card.exp_year,
          }
        : null,
      billing_address: order.billing_address_snapshot as Record<string, string | null> | null,
      items: items.map((i) => ({
        id: toPublicId('order_item', i.id),
        offer_id: toPublicId('offer', i.offer_id),
        product_name: i.product_name,
        role: i.role as 'main' | 'upsell',
        status: i.status,
        quantity: i.quantity,
        total_amount: money(i.total_amount),
      })),
      transactions: transactions.map((t): TransactionResponse => ({
        object: 'transaction',
        id: toPublicId('transaction', t.id),
        type: t.transaction_type as TransactionResponse['type'],
        status: t.status as TransactionResponse['status'],
        amount: money(t.amount),
        currency: t.currency,
        attempt_no: t.attempt_no,
        retry_kind: t.retry_kind,
        parent_transaction_id: t.parent_transaction_id
          ? toPublicId('transaction', t.parent_transaction_id)
          : null,
        corrects: t.corrects_transaction_id
          ? toPublicId('transaction', t.corrects_transaction_id)
          : null,
        decline_code: t.decline_code,
        customer_message: t.customer_message,
        response_text: t.raw_response_text,
        auth_code: t.auth_code,
        avs: t.avs_result_raw,
        cvv: t.cvv_result_raw,
        cvv_sent: t.is_cvv_sent,
        descriptor: t.descriptor_sent,
        refundable_amount:
          t.transaction_type === 'sale' && t.status === 'approved'
            ? money(t.amount - (refunded.get(t.id) ?? 0))
            : null,
        reason_code: t.reason_code,
        created_at: t.created_at.toISOString(),
      })),
      can_retry: order.status === 'declined',
      // the decline says a new card is needed (invalid details, expired, newer details at the bank)
      needs_new_card: order.status === 'declined' && lastSale?.needs_updated_card === true,
      placed_at: order.placed_at.toISOString(),
    };
  });
}

export async function listOrders(
  db: Db,
  ctx: Ctx,
  query: ListOrdersQuery,
): Promise<OrderSummaryResponse[]> {
  return withClient(db, ctx.clientId, async (tx) => {
    const rows = await searchOrders(tx, {
      customerId: query.customer_id,
      status: query.status,
      q: query.q,
      limit: query.limit,
    });
    const ids = rows.map((r) => r.id);
    const [customers, orderCards] = await Promise.all([
      customersInTx(
        tx,
        rows.map((r) => r.customer_id),
      ),
      findOrderPaymentMethods(tx, ids),
    ]);
    const cardIdByOrder = new Map(orderCards.map((c) => [c.order_id, c.payment_method_id]));
    const cards = await paymentMethodsInTx(
      tx,
      orderCards.flatMap((c) => (c.payment_method_id ? [c.payment_method_id] : [])),
    );
    return rows.map((row) => {
      const customer = customers.get(row.customer_id);
      const cardId = cardIdByOrder.get(row.id);
      const card = cardId ? cards.get(cardId) : undefined;
      return {
        object: 'order' as const,
        id: toPublicId('order', row.id),
        order_no: row.order_no,
        client_order_ref: row.client_order_ref,
        status: row.status as OrderSummaryResponse['status'],
        currency: row.currency,
        total_amount: fromMinorUnits(row.total_amount, row.currency),
        customer: {
          id: toPublicId('customer', row.customer_id),
          customer_no: customer?.customer_no ?? '',
          email: customer?.email ?? '',
          first_name: customer?.first_name ?? null,
          last_name: customer?.last_name ?? null,
        },
        payment_method: card
          ? {
              id: card.id,
              display_label: card.display_label,
              brand: card.brand,
              last4: card.last4,
              exp_month: card.exp_month,
              exp_year: card.exp_year,
            }
          : null,
        placed_at: row.placed_at.toISOString(),
      };
    });
  });
}

type AdjustKind = 'refund' | 'void';

async function startAdjustment(
  tx: Tx,
  ctx: Ctx,
  kind: AdjustKind,
  saleId: string,
  reasonCode: string,
  requestedAmount: string | undefined,
) {
  const sale = await findTransaction(tx, saleId);
  if (sale?.transaction_type !== 'sale') {
    throw new AppError('TRANSACTION_NOT_FOUND', 404, 'Sale not found');
  }
  if (sale.status !== 'approved' || !sale.provider_txn_id) {
    throw new AppError('NOT_REFUNDABLE', 409, 'Only an approved sale can be refunded or voided');
  }
  const reason = await findReasonCode(tx, kind, reasonCode);
  if (!reason) {
    throw new AppError('REASON_CODE_NOT_FOUND', 400, `Unknown ${kind} reason "${reasonCode}"`, {
      field: 'reason_code',
    });
  }
  const remaining = sale.amount - (await sumRefunded(tx, saleId));
  let amount = remaining;
  if (kind === 'void') {
    if (remaining !== sale.amount) {
      throw new AppError(
        'NOT_VOIDABLE',
        409,
        'This sale was already voided or refunded (fully or in part), so it cannot be voided',
      );
    }
  } else if (requestedAmount !== undefined) {
    amount = toMinorUnits(requestedAmount, sale.currency);
  }
  if (amount <= 0 || amount > remaining) {
    throw new AppError(
      'REFUND_EXCEEDS_SALE',
      409,
      `At most ${fromMinorUnits(remaining, sale.currency)} can still be refunded`,
      { field: 'amount' },
    );
  }
  const id = uuidv7();
  await insertTransaction(tx, {
    client_id: ctx.clientId,
    id,
    order_id: sale.order_id,
    order_item_id: sale.order_item_id,
    transaction_type: kind,
    root_transaction_id: id,
    parent_transaction_id: sale.id,
    reason_code_id: reason.id,
    payment_method_id: sale.payment_method_id,
    payment_method_token_id: sale.payment_method_token_id,
    provider_account_id: sale.provider_account_id,
    mid_id: sale.mid_id,
    amount,
    currency: sale.currency,
    initiated_by: 'merchant',
    source: ctx.actor.type === 'user' ? 'agent' : 'api',
    idempotency_key: ctx.idempotencyKey ?? null,
    actor_api_key_id: ctx.actor.type === 'api_key' ? ctx.actor.id : null,
    actor_user_id: ctx.actor.type === 'user' ? ctx.actor.id : null,
  });
  await markChargeSent(tx, ctx, id);
  return { id, sale, amount };
}

// A refund's or void's result, once recorded on its row: its event, the sale's item, and the
// order's status across ALL its sales (a fully refunded upsell leaves the order only
// partially refunded). Reversed totals count refunds still waiting, as the cap does.
async function recordAdjustmentResult(
  tx: Tx,
  ctx: Ctx,
  adj: {
    kind: AdjustKind;
    id: string;
    orderId: string;
    saleId: string;
    saleItemId: string | null;
    amount: number;
    reasonCode: string | null;
  },
  status: 'approved' | 'declined' | 'failed',
  payload: Record<string, unknown>,
) {
  await writeEvent(tx, ctx, {
    eventType: `${adj.kind}.${status}`,
    entityType: 'transaction',
    entityId: adj.id,
    orderId: adj.orderId,
    reasonCode: adj.reasonCode ?? undefined,
    payload: { amount: adj.amount, sale_id: adj.saleId, ...payload },
  });
  if (status !== 'approved') {
    return;
  }
  const sales = await findSaleReversals(tx, adj.orderId);
  const sale = sales.find((s) => s.id === adj.saleId);
  if (sale && adj.saleItemId && sale.reversed >= sale.amount) {
    await setItemStatus(tx, adj.saleItemId, sale.voided ? 'cancelled' : 'refunded');
  }
  const orderStatus = sales.every((s) => s.voided)
    ? 'voided'
    : sales.every((s) => s.reversed >= s.amount)
      ? 'refunded'
      : 'partially_refunded';
  await setOrderStatus(tx, adj.orderId, orderStatus);
}

// POST /v1/transactions/{id}/refund and /void. A refund or void is its own transaction row,
// sent to NMI with its own id as orderid.
export async function adjustSale(
  deps: PaymentsDeps,
  ctx: Ctx,
  kind: AdjustKind,
  saleId: string,
  body: RefundBody | VoidBody,
): Promise<{ httpStatus: 201 | 202; order: OrderResponse }> {
  const { db } = deps;
  const started = await withClient(db, ctx.clientId, (tx) =>
    startAdjustment(
      tx,
      ctx,
      kind,
      saleId,
      body.reason_code,
      'amount' in body ? body.amount : undefined,
    ),
  );
  const account = await withClient(db, ctx.clientId, (tx) =>
    providerAccountInTx(tx, started.sale.provider_account_id),
  );
  const nmi = nmiAccount(
    {
      providerAccountId: account.id,
      apiBaseUrl: account.api_base_url,
      credentialsSecretRef: account.credentials_secret_ref,
    },
    deps.env,
  );
  const saleProviderTxnId = started.sale.provider_txn_id ?? '';

  let result: NmiResult;
  try {
    result =
      kind === 'refund'
        ? await nmiRefund(db, ctx, nmi, {
            transactionId: started.id,
            saleProviderTxnId,
            amount: started.amount,
            currency: started.sale.currency,
          })
        : await nmiVoid(db, ctx, nmi, { transactionId: started.id, saleProviderTxnId });
  } catch (error) {
    if (!(error instanceof ProviderCallError)) {
      throw error;
    }
    // no answer: unknown, never re-sent; it still counts against the refund cap
    await withClient(db, ctx.clientId, async (tx) => {
      await resolveTransaction(tx, started.id, UNKNOWN_RESULT);
      await writeEvent(tx, ctx, {
        eventType: 'transaction.unknown',
        entityType: 'transaction',
        entityId: started.id,
        orderId: started.sale.order_id,
        reasonCode: body.reason_code,
        payload: {
          kind,
          amount: started.amount,
          sale_id: saleId,
          outbound_request_id: error.outboundRequestId,
        },
      });
    });
    ctx.log.warn({ transactionId: started.id, kind }, `${kind} result unknown`);
    return { httpStatus: 202, order: await getOrder(db, ctx, started.sale.order_id) };
  }

  await withClient(db, ctx.clientId, async (tx) => {
    await resolveTransaction(tx, started.id, resultColumns(result));
    await recordAdjustmentResult(
      tx,
      ctx,
      {
        kind,
        id: started.id,
        orderId: started.sale.order_id,
        saleId,
        saleItemId: started.sale.order_item_id,
        amount: started.amount,
        reasonCode: body.reason_code,
      },
      result.status,
      { note: body.note ?? null },
    );
  });
  ctx.log.info({ transactionId: started.id, kind, status: result.status }, `${kind} answered`);
  if (result.status !== 'approved') {
    throw new AppError(
      kind === 'refund' ? 'REFUND_FAILED' : 'VOID_FAILED',
      409,
      result.rawResponseText ?? `NMI did not accept the ${kind}`,
    );
  }
  return { httpStatus: 201, order: await getOrder(db, ctx, started.sale.order_id) };
}

// ---------------------------------------------------------------------------------------
// The status checker (M6). For payments still waiting for an answer, it asks NMI what
// happened and records that. It NEVER sends money: no charge, refund or void is ever sent
// again (CLAUDE.md rule 5). Run by the worker every minute (src/worker/jobs/payment-status.ts).
//
// - `unknown` (sent, no answer) is checked after unknownAfterMs
// - `pending` (written, result never recorded: e.g. the database failed after NMI answered)
//   after pendingAfterMs, well past the longest live call (45 s)
// - NMI has no record of it: it never reached NMI. Recorded as failed (`not_sent`) only after
//   notSentAfterMs, and until then asked again
// - more than one NMI record for one of our ids: left as it is, for a person to look at

// The provider sync found NMI approved a payment we recorded as declined or failed
// (docs/PAYMENTS.md, "Provider sync"). A final status never changes, so this adds a
// correction row with NMI's result, linked to the wrong one, and the order follows as it
// would have on a live answer. Only toward approved: if WE say approved and NMI doesn't,
// or the money no longer adds up, a person decides ('review'); nothing is changed.
export type CorrectionOutcome =
  | { kind: 'corrected'; id: string }
  | { kind: 'already_corrected'; id: string }
  | { kind: 'review'; reason: string };

export async function correctFromProvider(
  tx: Tx,
  ctx: Ctx,
  wrongId: string,
  result: ChargeResult,
): Promise<CorrectionOutcome> {
  const existing = await findCorrection(tx, wrongId);
  if (existing) {
    return { kind: 'already_corrected', id: existing.id };
  }
  const wrong = await findTransaction(tx, wrongId);
  if (!wrong || !['declined', 'failed'].includes(wrong.status) || result.status !== 'approved') {
    return {
      kind: 'review',
      reason: `we recorded ${wrong?.status ?? 'nothing'}, NMI ${result.status}`,
    };
  }
  const order = await findOrder(tx, wrong.order_id);
  if (!order) {
    throw new Error('transaction without order');
  }
  const sale = wrong.parent_transaction_id
    ? await findTransaction(tx, wrong.parent_transaction_id)
    : undefined;
  if (wrong.transaction_type !== 'sale') {
    // the refund cap would refuse it: the money no longer adds up
    if (sale?.status !== 'approved') {
      return { kind: 'review', reason: 'its sale is not approved' };
    }
    if ((await sumRefunded(tx, sale.id)) + wrong.amount > sale.amount) {
      return { kind: 'review', reason: 'it would take back more than the sale' };
    }
  }

  const id = uuidv7();
  await insertCorrection(tx, wrongId, id, resultColumns(result));
  await writeEvent(tx, ctx, {
    eventType: 'transaction.corrected',
    entityType: 'transaction',
    entityId: id,
    orderId: wrong.order_id,
    customerId: order.customer_id,
    payload: {
      corrects: wrongId,
      transaction_type: wrong.transaction_type,
      amount: wrong.amount,
      previous_status: wrong.status,
      status: result.status,
      provider_txn_id: result.providerTxnId,
    },
  });
  const found = { resolved_by: 'provider_sync', corrects: wrongId };

  if (wrong.transaction_type === 'sale') {
    // a cascade that NMI shows charged on two MIDs: recorded, and a person must refund one
    if (wrong.order_item_id && (await hasOtherApprovedSale(tx, wrong.order_item_id, id))) {
      return { kind: 'review', reason: 'the customer was charged twice for one item' };
    }
    if (wrong.charge_role === 'upsell' && wrong.order_item_id) {
      await recordUpsellResult(tx, ctx, {
        orderId: wrong.order_id,
        itemId: wrong.order_item_id,
        customerId: order.customer_id,
        amount: wrong.amount,
        status: 'approved',
      });
    } else {
      await markOrderPaid(tx, ctx, wrong.order_id, order.customer_id, wrong.payment_method_id);
    }
    return { kind: 'corrected', id };
  }

  await recordAdjustmentResult(
    tx,
    ctx,
    {
      kind: wrong.transaction_type as AdjustKind,
      id,
      orderId: wrong.order_id,
      saleId: sale?.id ?? '',
      saleItemId: sale?.order_item_id ?? null,
      amount: wrong.amount,
      reasonCode: await reasonCodeOf(tx, wrong.reason_code_id),
    },
    'approved',
    found,
  );
  return { kind: 'corrected', id };
}

export type StatusCheckOptions = {
  unknownAfterMs: number;
  pendingAfterMs: number;
  notSentAfterMs: number;
  limit: number;
};

export const STATUS_CHECK_DEFAULTS: StatusCheckOptions = {
  unknownAfterMs: 60_000,
  pendingAfterMs: 5 * 60_000,
  notSentAfterMs: 30 * 60_000,
  limit: 50,
};

export type StatusCheckSummary = {
  checked: number;
  resolved: number;
  waiting: number;
  needsReview: number;
  errors: number;
};

type Waiting = Awaited<ReturnType<typeof findUnresolvedTransactions>>[number];

type Finding =
  | { kind: 'result'; result: ChargeResult }
  | { kind: 'not_found' }
  | { kind: 'needs_review'; reason: string };

const NOT_SENT_RESULT: TransactionResult = {
  ...UNKNOWN_RESULT,
  status: 'failed',
  failure_source: 'not_sent',
  decline_code: 'provider_error',
  raw_response_text: 'No record at NMI: the request never reached it',
  resolved_by: 'reconciliation',
};

export async function checkPaymentStatuses(
  deps: Pick<PaymentsDeps, 'db' | 'env'>,
  ctx: Ctx,
  options: StatusCheckOptions = STATUS_CHECK_DEFAULTS,
): Promise<StatusCheckSummary> {
  const { db } = deps;
  const now = Date.now();
  const waiting = await withClient(db, ctx.clientId, (tx) =>
    findUnresolvedTransactions(tx, {
      unknownBefore: new Date(now - options.unknownAfterMs),
      pendingBefore: new Date(now - options.pendingAfterMs),
      limit: options.limit,
    }),
  );
  const summary: StatusCheckSummary = {
    checked: waiting.length,
    resolved: 0,
    waiting: 0,
    needsReview: 0,
    errors: 0,
  };
  for (const txn of waiting) {
    const log = ctx.log.child({ transactionId: txn.id, type: txn.transaction_type });
    try {
      const finding = await askNmi(deps, ctx, txn);
      if (finding.kind === 'needs_review') {
        summary.needsReview += 1;
        log.error({ reason: finding.reason }, 'payment status needs review');
        continue;
      }
      if (finding.kind === 'not_found' && now - txn.created_at.getTime() < options.notSentAfterMs) {
        summary.waiting += 1;
        log.info('not at NMI yet; asking again later');
        continue;
      }
      const columns =
        finding.kind === 'result'
          ? {
              ...resultColumns(finding.result),
              resolved_by: 'reconciliation' as const,
            }
          : NOT_SENT_RESULT;
      const recorded = await withClient(db, ctx.clientId, (tx) =>
        recordFinding(tx, ctx, txn, columns),
      );
      if (recorded) {
        summary.resolved += 1;
        log.info({ status: columns.status }, 'payment status resolved');
      }
    } catch (error) {
      if (!(error instanceof ProviderCallError)) {
        throw error;
      }
      summary.errors += 1;
      log.warn({ err: error }, 'NMI status query failed; asking again later');
    }
  }
  return summary;
}

async function askNmi(
  deps: Pick<PaymentsDeps, 'db' | 'env'>,
  ctx: Ctx,
  txn: Waiting,
): Promise<Finding> {
  const account = await withClient(deps.db, ctx.clientId, (tx) =>
    providerAccountInTx(tx, txn.provider_account_id),
  );
  const nmi = nmiAccount(
    {
      providerAccountId: account.id,
      apiBaseUrl: account.api_base_url,
      credentialsSecretRef: account.credentials_secret_ref,
    },
    deps.env,
  );

  if (txn.transaction_type === 'void') {
    // a void is an action on the sale's record, not a record of its own
    if (!txn.sale_provider_txn_id || !txn.parent_transaction_id) {
      return { kind: 'needs_review', reason: 'void of a sale with no NMI id' };
    }
    const records = await nmiQuery(
      deps.db,
      ctx,
      nmi,
      { providerTxnId: txn.sale_provider_txn_id },
      txn.id,
    );
    const sale = records.find((r) => r.transactionId === txn.sale_provider_txn_id);
    if (!sale) {
      return { kind: 'needs_review', reason: 'the sale is not at NMI' };
    }
    const voids = sale.actions.filter((a) => a.type === 'void');
    const done = voids.find((a) => a.success);
    if (done) {
      // NMI voids a sale once: if another of our voids already has it, this one wasn't it
      const taken = await withClient(deps.db, ctx.clientId, (tx) =>
        hasApprovedVoid(tx, txn.parent_transaction_id ?? '', txn.id),
      );
      return taken
        ? { kind: 'not_found' }
        : { kind: 'result', result: resultFromAction(sale, done) };
    }
    const refused = voids.at(-1);
    return refused
      ? { kind: 'result', result: resultFromAction(sale, refused) }
      : { kind: 'not_found' };
  }

  const records = (await nmiQuery(deps.db, ctx, nmi, { orderId: txn.id }, txn.id)).filter(
    (r) => r.orderId === txn.id,
  );
  if (records.length === 0) {
    return { kind: 'not_found' };
  }
  const [record] = records;
  if (!record || records.length > 1) {
    return {
      kind: 'needs_review',
      reason: `${String(records.length)} NMI records for one payment`,
    };
  }
  const action = record.actions.find((a) => a.type === txn.transaction_type);
  if (!action) {
    return { kind: 'needs_review', reason: `the NMI record has no ${txn.transaction_type} action` };
  }
  return { kind: 'result', result: resultFromAction(record, action) };
}

// Records what NMI said, and what follows from it, in one transaction. false: the row was
// no longer waiting (a late live answer got there first), so nothing was changed.
async function recordFinding(
  tx: Tx,
  ctx: Ctx,
  txn: Waiting,
  columns: TransactionResult,
): Promise<boolean> {
  if (!(await resolveIfUnresolved(tx, txn.id, columns))) {
    return false;
  }
  const status = columns.status as 'approved' | 'declined' | 'failed';
  const order = await findOrder(tx, txn.order_id);
  if (!order) {
    throw new Error('transaction without order');
  }
  const found = { resolved_by: 'status_check', previous_status: txn.status };

  if (txn.transaction_type === 'sale') {
    await writeEvent(tx, ctx, {
      eventType: `transaction.${status}`,
      entityType: 'transaction',
      entityId: txn.id,
      orderId: txn.order_id,
      customerId: order.customer_id,
      payload: {
        amount: txn.amount,
        attempt_no: txn.attempt_no,
        decline_code: columns.decline_code,
        ...found,
      },
    });
    if (txn.charge_role === 'upsell' && txn.order_item_id) {
      await recordUpsellResult(tx, ctx, {
        orderId: txn.order_id,
        itemId: txn.order_item_id,
        customerId: order.customer_id,
        amount: txn.amount,
        status,
      });
      return true;
    }
    // the order follows only while it still waits on this payment; nothing is ever re-sent
    if (order.status === 'pending') {
      if (status === 'approved') {
        await markOrderPaid(tx, ctx, txn.order_id, order.customer_id, txn.payment_method_id);
      } else {
        await markOrderUnpaid(tx, ctx, txn.order_id, order.customer_id, status);
      }
    }
    return true;
  }

  const sale = txn.parent_transaction_id
    ? await findTransaction(tx, txn.parent_transaction_id)
    : undefined;
  if (!sale) {
    throw new Error('refund or void without its sale');
  }
  await recordAdjustmentResult(
    tx,
    ctx,
    {
      kind: txn.transaction_type as AdjustKind,
      id: txn.id,
      orderId: txn.order_id,
      saleId: sale.id,
      saleItemId: sale.order_item_id,
      amount: txn.amount,
      reasonCode: txn.reason_code,
    },
    status,
    found,
  );
  return true;
}

// ── The rebill engine (M7 step 3, docs/PAYMENTS.md "Rebills"). The worker runs it every
// minute per client. Each due subscription is billed on its own: one order per cycle (a
// unique key), charged on the saved card as a merchant-initiated recurring payment. A charge
// with no answer leaves its order pending: the engine never sends that cycle again, the
// status checker settles it. Every result reaches the subscription through markOrderPaid /
// markOrderUnpaid, whichever path it comes by.

export type RebillOptions = { limit: number };
export const REBILL_DEFAULTS: RebillOptions = { limit: 50 };

export type RebillSummary = {
  resumed: number;
  due: number;
  approved: number;
  declined: number;
  failed: number;
  unknown: number;
  rejected: number;
  skipped: number;
};

type RebillOutcome = 'approved' | 'declined' | 'failed' | 'unknown' | 'rejected' | 'skipped';

export async function runRebills(
  deps: PaymentsDeps,
  ctx: Ctx,
  options: RebillOptions = REBILL_DEFAULTS,
): Promise<RebillSummary> {
  const summary: RebillSummary = {
    resumed: await resumeDueSubscriptions(deps.db, ctx, options.limit),
    due: 0,
    approved: 0,
    declined: 0,
    failed: 0,
    unknown: 0,
    rejected: 0,
    skipped: 0,
  };
  const ids = await withClient(deps.db, ctx.clientId, (tx) =>
    dueSubscriptionIdsInTx(tx, options.limit),
  );
  summary.due = ids.length;
  for (const subscriptionId of ids) {
    const log = ctx.log.child({ subscriptionId });
    try {
      summary[await rebillSubscription(deps, { ...ctx, log }, subscriptionId)] += 1;
    } catch (error) {
      // one subscription's error never stops the others; its order (if any) stays as written
      log.error({ err: error }, 'rebill failed');
      summary.skipped += 1;
    }
  }
  return summary;
}

type StartedRebill = {
  orderId: string;
  transactionId: string;
  due: DueRebill;
  mid: MidChoice;
  card: CardForCharge;
  initialProviderTxnId: string;
  customer: { first_name: string | null; last_name: string | null; phone: string | null };
  billing: Record<string, string | null>;
};

async function rebillSubscription(
  deps: PaymentsDeps,
  ctx: Ctx,
  subscriptionId: string,
): Promise<RebillOutcome> {
  const { db } = deps;
  const prepared = await withClient(
    db,
    ctx.clientId,
    async (tx): Promise<StartedRebill | RebillOutcome> => {
      const due = await claimDueRebillInTx(tx, subscriptionId);
      if (!due) {
        return 'skipped';
      }
      const existing = await findCycleOrder(tx, subscriptionId, due.cycleNo);
      // a cycle whose order is waiting on an answer, or already paid, is never charged again
      if (existing && existing.status !== 'declined' && existing.status !== 'failed') {
        ctx.log.info(
          { orderId: existing.id, status: existing.status },
          'rebill cycle already has an order; not charged again',
        );
        return 'skipped';
      }
      // charging a declined order again (a retry, or a restart): only within the card
      // networks' limits, checked now, as other charges on the card may have used them up
      const previous = existing ? await findLastSaleAttempt(tx, existing.id) : undefined;
      if (existing && previous?.payment_method_id) {
        const limit = await networkLimitReachedInTx(tx, {
          paymentMethodId: previous.payment_method_id,
          brand: previous.card_brand,
          at: await secondsFromNow(tx, 0),
        });
        if (limit) {
          await skipRebillRetryInTx(tx, existing.id, limit);
          await recordRebillFailedInTx(tx, ctx, {
            subscriptionId,
            cycleNo: due.cycleNo,
            orderId: existing.id,
            reason: limit,
          });
          ctx.log.warn({ orderId: existing.id, limit }, 'rebill not sent again: network limit');
          return 'failed';
        }
      }
      const origin = await findOrder(tx, due.originOrderId);
      const first = await findApprovedInitialSale(tx, due.originOrderId);
      if (!origin || !first?.provider_txn_id) {
        throw new Error('subscription without a paid first order');
      }
      const billing = (origin.billing_address_snapshot ?? {}) as Record<string, string | null>;
      const orderId = existing?.id ?? uuidv7();
      if (existing) {
        await setOrderStatus(tx, orderId, 'pending');
        await setItemsStatus(tx, orderId, 'pending');
        await writeEvent(tx, ctx, {
          eventType: 'order.reattempted',
          entityType: 'order',
          entityId: orderId,
          orderId,
          customerId: due.customerId,
          payload: { previous_status: existing.status, cycle_no: due.cycleNo },
        });
      } else {
        await createRebillOrderInTx(tx, ctx, due, orderId, origin.id, billing);
      }

      // the card: the one saved at checkout. One that can't be charged fails the order unsent.
      let card: CardForCharge;
      try {
        card = await cardForChargeInTx(
          tx,
          due.paymentMethodId,
          first.payment_method_token_id ?? '',
        );
      } catch (error) {
        if (!(error instanceof AppError) || error.code !== 'CARD_NOT_USABLE') {
          throw error;
        }
        await markOrderUnpaid(tx, ctx, orderId, due.customerId, 'failed');
        ctx.log.warn({ orderId }, 'rebill not sent: the saved card cannot be charged');
        return 'failed';
      }

      const customer = (await customersInTx(tx, [due.customerId])).get(due.customerId);
      if (!customer) {
        throw new Error('subscription without customer');
      }
      const screen = await checkBlocklistInTx(tx, ctx, {
        stage: 'rebill',
        appliesTo: 'rebill',
        campaignId: due.campaignId,
        productIds: [due.cycle.productId],
        customerId: due.customerId,
        orderId,
        email: customer.email,
        phone: customer.phone,
        country: billing.country ?? '',
        ip: null,
        card,
        address: {
          line1: billing.line1 ?? '',
          line2: billing.line2 ?? null,
          city: billing.city ?? '',
          region: billing.region ?? null,
          postal_code: billing.postal_code ?? '',
          country: billing.country ?? '',
        },
      });
      if (screen.outcome === 'blocked') {
        await setOrderStatus(tx, orderId, 'rejected');
        await setItemsStatus(tx, orderId, 'cancelled');
        await writeEvent(tx, ctx, {
          eventType: 'order.rejected',
          entityType: 'order',
          entityId: orderId,
          orderId,
          customerId: due.customerId,
          payload: { reason: screen.reason, match_types: screen.matchTypes },
        });
        await cancelForBlocklistInTx(tx, ctx, { subscriptionId, orderId });
        return 'rejected';
      }

      // the MID: a stand-in for Beast routing, on the first sale's NMI account
      const mid = await rebillMidInTx(tx, {
        lastMidId: due.lastMidId,
        campaignId: due.campaignId,
        providerAccountId: first.provider_account_id,
      });
      if (!mid) {
        await markOrderUnpaid(tx, ctx, orderId, due.customerId, 'failed');
        ctx.log.error({ orderId }, 'rebill not sent: no active MID on the first sale’s account');
        return 'failed';
      }

      // the charge row commits before anything is sent
      const transactionId = uuidv7();
      await insertTransaction(tx, {
        client_id: ctx.clientId,
        id: transactionId,
        order_id: orderId,
        subscription_id: subscriptionId,
        transaction_type: 'sale',
        charge_role: 'rebill',
        root_transaction_id: previous?.root_transaction_id ?? transactionId,
        retry_of_transaction_id: previous?.id ?? null,
        attempt_no: (previous?.attempt_no ?? 0) + 1,
        payment_method_id: card.paymentMethodId,
        payment_method_token_id: card.tokenId,
        provider_account_id: mid.providerAccountId,
        mid_id: mid.midId,
        amount: due.amount,
        currency: due.currency,
        initiated_by: 'merchant',
        cof_type: 'mit_recurring',
        is_cvv_sent: false,
        initial_provider_txn_id_sent: first.provider_txn_id,
        source: 'scheduler',
        card_bin: card.bin,
        card_last4: card.last4,
        card_brand: card.brand,
        descriptor_sent: mid.descriptor,
      });
      if (existing) {
        await takeRebillRetryInTx(tx, orderId, transactionId);
      }
      return {
        orderId,
        transactionId,
        due,
        mid,
        card,
        initialProviderTxnId: first.provider_txn_id,
        customer,
        billing,
      };
    },
  );
  if (typeof prepared === 'string') {
    return prepared;
  }
  return sendRebill(deps, ctx, prepared);
}

async function createRebillOrderInTx(
  tx: Tx,
  ctx: Ctx,
  due: DueRebill,
  orderId: string,
  originOrderId: string,
  billing: Record<string, string | null>,
) {
  const parent = await findCycleOrder(tx, due.subscriptionId, due.previousCycleNo);
  await insertOrder(tx, {
    client_id: ctx.clientId,
    id: orderId,
    order_no: await nextOrderNo(tx, ctx.clientId),
    order_type: 'rebill',
    customer_id: due.customerId,
    campaign_id: due.campaignId,
    subscription_id: due.subscriptionId,
    cycle_no: due.cycleNo,
    parent_order_id: parent?.id ?? originOrderId,
    root_order_id: originOrderId,
    billing_address_snapshot: JSON.stringify(billing),
    currency: due.currency,
    subtotal_amount: due.amount,
    total_amount: due.amount,
  });
  await insertOrderItem(tx, {
    client_id: ctx.clientId,
    id: uuidv7(),
    order_id: orderId,
    subscription_id: due.subscriptionId,
    offer_id: due.offerId,
    offer_cycle_id: due.cycle.offerCycleId,
    product_id: due.cycle.productId,
    role: 'main',
    position: 0,
    quantity: due.quantity,
    unit_price_amount: due.amount / due.quantity,
    total_amount: due.amount,
    currency: due.currency,
  });
  await writeEvent(tx, ctx, {
    eventType: 'order.created',
    entityType: 'order',
    entityId: orderId,
    orderId,
    customerId: due.customerId,
    payload: {
      total_amount: due.amount,
      currency: due.currency,
      order_type: 'rebill',
      subscription_id: due.subscriptionId,
      cycle_no: due.cycleNo,
    },
  });
}

async function sendRebill(
  deps: PaymentsDeps,
  ctx: Ctx,
  started: StartedRebill,
): Promise<RebillOutcome> {
  const { db } = deps;
  const { orderId, transactionId, due, mid, card, customer, billing } = started;
  let result: NmiResult;
  try {
    result = await nmiSale(
      db,
      ctx,
      nmiAccount(mid, deps.env),
      {
        transactionId,
        processorId: mid.processorId,
        amount: due.amount,
        currency: due.currency,
        panAlias: card.token,
        cvvAlias: null,
        expMonth: card.expMonth,
        expYear: card.expYear,
        billing: {
          firstName: customer.first_name ?? '',
          lastName: customer.last_name ?? '',
          line1: billing.line1 ?? '',
          line2: billing.line2 ?? null,
          city: billing.city ?? '',
          region: billing.region ?? null,
          postalCode: billing.postal_code ?? '',
          country: billing.country ?? '',
          phone: customer.phone,
        },
        ip: null,
        initiatedBy: 'merchant',
        storedCredential: 'used',
        initialProviderTxnId: started.initialProviderTxnId,
        billingMethod: 'recurring',
      },
      deps.vgs.outbound,
    );
  } catch (error) {
    if (!(error instanceof ProviderCallError)) {
      throw error;
    }
    // no answer: unknown, the order stays pending, never re-sent; the status checker settles it
    await withClient(db, ctx.clientId, async (tx) => {
      await resolveTransaction(tx, transactionId, UNKNOWN_RESULT);
      await writeEvent(tx, ctx, {
        eventType: 'transaction.unknown',
        entityType: 'transaction',
        entityId: transactionId,
        orderId,
        payload: { charge_role: 'rebill', outbound_request_id: error.outboundRequestId },
      });
    });
    ctx.log.warn({ orderId, transactionId }, 'rebill result unknown');
    return 'unknown';
  }

  await withClient(db, ctx.clientId, async (tx) => {
    await resolveTransaction(tx, transactionId, resultColumns(result));
    await writeEvent(tx, ctx, {
      eventType: `transaction.${result.status}`,
      entityType: 'transaction',
      entityId: transactionId,
      orderId,
      customerId: due.customerId,
      payload: {
        amount: due.amount,
        charge_role: 'rebill',
        cycle_no: due.cycleNo,
        decline_code: result.declineCode,
      },
    });
    if (result.status === 'approved') {
      await markOrderPaid(tx, ctx, orderId, due.customerId, card.paymentMethodId);
    } else {
      await markOrderUnpaid(tx, ctx, orderId, due.customerId, result.status);
    }
  });
  ctx.log.info(
    { orderId, transactionId, status: result.status, cycleNo: due.cycleNo },
    'rebill answered',
  );
  return result.status;
}
