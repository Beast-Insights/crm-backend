import { createHash } from 'node:crypto';

import type { CardDetails } from '../../adapters/vgs/vgs.js';
import type { Ctx } from '../../platform/context.js';
import { type Db, type Tx, withClient } from '../../platform/db.js';
import { AppError } from '../../platform/errors.js';
import { writeEvent } from '../../platform/events.js';
import { uuidv7 } from '../../platform/ids.js';
import { toPublicId } from '../../platform/public-id.js';
import {
  findAddresses,
  findBlocklistMatches,
  findCardForCharge,
  findCustomer,
  findCustomersByIds,
  findCustomerStatus,
  findPaymentMethodByToken,
  findPaymentMethods,
  findPaymentMethodsByIds,
  insertAddress,
  insertBlocklistHits,
  insertPaymentMethod,
  insertToken,
  searchCustomers,
  updateCofStatus,
  updatePaymentMethodCvvExpiry,
  upsertCustomerByEmail,
} from './repo.js';
import type {
  CustomerResponse,
  CustomerSummaryResponse,
  ListCustomersQuery,
  PaymentMethodResponse,
} from './schemas.js';

// The customers module's public interface: customers, addresses, cards.
// Functions ending in InTx run inside the caller's transaction (used by orders).

// VGS keeps the CVV alias for about 1 hour (tested: 56 min yes, 61 min no). We time it from
// our own intake and stop sending it 5 minutes early.
const CVV_ALIAS_LIFETIME_MS = 55 * 60_000;

export type AddressInput = {
  line1: string;
  line2?: string | null;
  city: string;
  region?: string | null;
  postal_code: string;
  country: string;
};

export type CustomerForOrder = {
  customerId: string;
  billingAddressId: string;
  billingSnapshot: Record<string, string | null>;
};

export async function upsertCustomerForOrderInTx(
  tx: Tx,
  ctx: Ctx,
  input: {
    email: string;
    firstName: string;
    lastName: string;
    phone: string | null;
    billing: AddressInput;
  },
): Promise<CustomerForOrder> {
  const id = uuidv7();
  const customer = await upsertCustomerByEmail(tx, {
    client_id: ctx.clientId,
    id,
    customer_no: `C${id.replace(/-/g, '').slice(-8).toUpperCase()}`,
    email: input.email.trim(),
    first_name: input.firstName,
    last_name: input.lastName,
    phone: input.phone,
  });
  if (customer.created) {
    await writeEvent(tx, ctx, {
      eventType: 'customer.created',
      entityType: 'customer',
      entityId: customer.id,
      customerId: customer.id,
    });
  }

  const snapshot = {
    line1: input.billing.line1,
    line2: input.billing.line2 ?? null,
    city: input.billing.city,
    region: input.billing.region ?? null,
    postal_code: input.billing.postal_code,
    country: input.billing.country,
  };
  const existing = (await findAddresses(tx, customer.id)).find(
    (a) =>
      a.address_type === 'billing' &&
      a.line1 === snapshot.line1 &&
      a.line2 === snapshot.line2 &&
      a.city === snapshot.city &&
      a.region === snapshot.region &&
      a.postal_code === snapshot.postal_code &&
      a.country_code === snapshot.country,
  );
  let billingAddressId = existing?.id;
  if (!billingAddressId) {
    billingAddressId = uuidv7();
    await insertAddress(tx, {
      client_id: ctx.clientId,
      id: billingAddressId,
      customer_id: customer.id,
      address_type: 'billing',
      line1: snapshot.line1,
      line2: snapshot.line2,
      city: snapshot.city,
      region: snapshot.region,
      postal_code: snapshot.postal_code,
      country_code: snapshot.country,
    });
  }
  return { customerId: customer.id, billingAddressId, billingSnapshot: snapshot };
}

export type CardOnCustomer = {
  paymentMethodId: string;
  tokenId: string;
  displayLabel: string;
  bin: string;
  last4: string;
  brand: string;
  cvvExpiresAt: Date | null;
};

// Saves the card (alias + details from VGS) on the customer, or reuses it if it's already there.
export async function attachCardInTx(
  tx: Tx,
  ctx: Ctx,
  input: {
    customerId: string;
    billingAddressId: string;
    card: CardDetails;
    expMonth: number;
    expYear: number;
    hasCvv: boolean;
  },
): Promise<CardOnCustomer> {
  const cvvExpiresAt = input.hasCvv ? new Date(Date.now() + CVV_ALIAS_LIFETIME_MS) : null;
  const displayLabel = `${input.card.brand.charAt(0).toUpperCase()}${input.card.brand.slice(1)} •${input.card.last4}`;
  const base = {
    displayLabel,
    bin: input.card.bin,
    last4: input.card.last4,
    brand: input.card.brand,
    cvvExpiresAt,
  };

  const existing = await findPaymentMethodByToken(tx, input.customerId, input.card.panAlias);
  if (existing) {
    await updatePaymentMethodCvvExpiry(tx, existing.payment_method_id, cvvExpiresAt);
    return { ...base, paymentMethodId: existing.payment_method_id, tokenId: existing.token_id };
  }

  const paymentMethodId = uuidv7();
  const tokenId = uuidv7();
  await insertPaymentMethod(tx, {
    client_id: ctx.clientId,
    id: paymentMethodId,
    customer_id: input.customerId,
    method_type: 'card',
    method_family: 'card',
    display_label: displayLabel,
    fingerprint: input.card.fingerprint,
    fingerprint_scope: input.card.fingerprint ? 'vgs' : null,
    bin: input.card.bin,
    last4: input.card.last4,
    brand: input.card.brand,
    funding: input.card.funding,
    exp_month: input.expMonth,
    exp_year: input.expYear,
    issuer_name: input.card.issuerName,
    issuer_country: input.card.issuerCountry,
    billing_address_id: input.billingAddressId,
    cvv_expires_at: cvvExpiresAt,
    details: JSON.stringify({
      vgs_card_id: input.card.cardId,
      card_segment: input.card.segment,
      card_product: input.card.product,
    }),
  });
  await insertToken(tx, {
    client_id: ctx.clientId,
    id: tokenId,
    payment_method_id: paymentMethodId,
    token: input.card.panAlias,
    token_scope: 'vgs',
  });
  await writeEvent(tx, ctx, {
    eventType: 'payment_method.added',
    entityType: 'payment_method',
    entityId: paymentMethodId,
    customerId: input.customerId,
    payload: { brand: input.card.brand, last4: input.card.last4 },
  });
  return { ...base, paymentMethodId, tokenId };
}

// After the first approved customer charge, the card can be charged again later (card on file).
export async function markCardOnFileInTx(tx: Tx, paymentMethodId: string): Promise<void> {
  await updateCofStatus(tx, paymentMethodId, 'established');
}

export async function listCustomers(
  db: Db,
  ctx: Ctx,
  query: ListCustomersQuery,
): Promise<CustomerSummaryResponse[]> {
  const rows = await withClient(db, ctx.clientId, (tx) =>
    searchCustomers(tx, query.q, query.limit),
  );
  return rows.map(toSummary);
}

// Whether the customer exists for this client (RLS hides everyone else's). For notes.
export async function customerExistsInTx(tx: Tx, id: string): Promise<boolean> {
  return (await findCustomer(tx, id)) !== undefined;
}

export async function getCustomer(db: Db, ctx: Ctx, id: string): Promise<CustomerResponse> {
  return withClient(db, ctx.clientId, async (tx) => {
    const customer = await findCustomer(tx, id);
    if (!customer) {
      throw new AppError('CUSTOMER_NOT_FOUND', 404, 'Customer not found');
    }
    const [addresses, cards] = await Promise.all([
      findAddresses(tx, id),
      findPaymentMethods(tx, id),
    ]);
    return {
      ...toSummary(customer),
      addresses: addresses.map((a) => ({
        id: toPublicId('address', a.id),
        type: a.address_type as 'billing' | 'shipping',
        line1: a.line1,
        line2: a.line2,
        city: a.city,
        region: a.region,
        postal_code: a.postal_code,
        country: a.country_code,
      })),
      payment_methods: cards.map(toPaymentMethod),
    };
  });
}

export async function customersInTx(
  tx: Tx,
  ids: string[],
): Promise<Map<string, CustomerSummaryResponse>> {
  const rows = await findCustomersByIds(tx, [...new Set(ids)]);
  return new Map(rows.map((row) => [row.id, toSummary(row)]));
}

export async function paymentMethodsInTx(
  tx: Tx,
  ids: string[],
): Promise<Map<string, PaymentMethodResponse>> {
  const rows = await findPaymentMethodsByIds(tx, [...new Set(ids)]);
  return new Map(rows.map((row) => [row.id, toPaymentMethod(row)]));
}

function toSummary(
  row: NonNullable<Awaited<ReturnType<typeof findCustomer>>>,
): CustomerSummaryResponse {
  return {
    object: 'customer',
    id: toPublicId('customer', row.id),
    customer_no: row.customer_no,
    email: row.email,
    first_name: row.first_name,
    last_name: row.last_name,
    phone: row.phone,
    status: row.status as CustomerSummaryResponse['status'],
    created_at: row.created_at.toISOString(),
  };
}

function toPaymentMethod(
  row: Awaited<ReturnType<typeof findPaymentMethods>>[number],
): PaymentMethodResponse {
  return {
    id: toPublicId('payment_method', row.id),
    display_label: row.display_label,
    brand: row.brand ?? 'card',
    last4: row.last4 ?? '',
    exp_month: row.exp_month ?? 0,
    exp_year: row.exp_year ?? 0,
    funding: row.funding,
    status: row.status,
    created_at: row.created_at.toISOString(),
  };
}

// ---- blocklist ----------------------------------------------------------------------
// Checked before every charge (docs/PAYMENTS.md). `block` stops it: nothing is sent.
// `review` lets it through and records the hit as flagged. A customer whose status is
// `blocked` is refused as well.
//
// How values are stored in crm.blocklist_entries.value_normalized (SCHEMA-SPEC §5), and
// matched here: email lower-case; email_domain the part after @; phone E.164; ip as Postgres
// host(inet); card_bin a 6–8 digit prefix; card_bin_last4 `<first 6>:<last 4>`;
// address_hash sha256 of the normalised billing address (normalizedAddressHash).

export type BlocklistStage = 'checkout' | 'upsell' | 'rebill';

export type BlocklistInput = {
  stage: BlocklistStage;
  // which charges an entry applies to: initial, straight_sale, upsell, rebill (entries' applies_to)
  appliesTo: 'initial' | 'straight_sale' | 'upsell' | 'rebill';
  campaignId: string;
  productIds: string[];
  customerId: string;
  orderId: string;
  email: string;
  phone: string | null;
  country: string;
  ip: string | null;
  card: { bin: string; last4: string; fingerprint: string | null; fingerprintScope: string | null };
  address: AddressInput;
};

export type BlocklistResult =
  | { outcome: 'clear' }
  | { outcome: 'flagged'; matchTypes: string[] }
  | { outcome: 'blocked'; reason: 'blocklist' | 'customer_blocked'; matchTypes: string[] };

export function normalizeEmail(email: string): string {
  return email.trim().toLowerCase();
}

// E.164 when we can tell the country code; otherwise null (never matched)
export function normalizePhone(phone: string | null, country: string): string | null {
  if (!phone) {
    return null;
  }
  const digits = phone.replace(/\D/g, '');
  if (phone.trim().startsWith('+')) {
    return digits.length >= 8 ? `+${digits}` : null;
  }
  if (country === 'US' || country === 'CA') {
    if (digits.length === 10) {
      return `+1${digits}`;
    }
    if (digits.length === 11 && digits.startsWith('1')) {
      return `+${digits}`;
    }
  }
  return null;
}

export function normalizedAddressHash(address: AddressInput): string {
  const parts = [
    address.line1,
    address.line2 ?? '',
    address.city,
    address.region ?? '',
    address.postal_code,
    address.country,
  ].map((part) => part.trim().toLowerCase().replace(/\s+/g, ' '));
  return createHash('sha256').update(parts.join('|')).digest('hex');
}

export async function checkBlocklistInTx(
  tx: Tx,
  ctx: Ctx,
  input: BlocklistInput,
): Promise<BlocklistResult> {
  const email = normalizeEmail(input.email);
  const matches = await findBlocklistMatches(tx, {
    appliesTo: input.appliesTo,
    campaignId: input.campaignId,
    productIds: input.productIds,
    customerId: input.customerId,
    email,
    emailDomain: email.slice(email.lastIndexOf('@') + 1),
    phone: normalizePhone(input.phone, input.country),
    ip: input.ip,
    fingerprint: input.card.fingerprint,
    fingerprintScope: input.card.fingerprintScope,
    bin: input.card.bin,
    binLast4: `${input.card.bin.slice(0, 6)}:${input.card.last4}`,
    addressHash: normalizedAddressHash(input.address),
  });
  const customerBlocked = (await findCustomerStatus(tx, input.customerId)) === 'blocked';
  if (matches.length === 0 && !customerBlocked) {
    return { outcome: 'clear' };
  }

  const blocked = customerBlocked || matches.some((m) => m.action === 'block');
  await insertBlocklistHits(
    tx,
    matches.map((m) => ({
      client_id: ctx.clientId,
      id: uuidv7(),
      blocklist_entry_id: m.id,
      stage: input.stage,
      order_id: input.orderId,
      customer_id: input.customerId,
      outcome: m.action === 'block' ? 'blocked' : 'flagged',
    })),
  );
  const matchTypes = [
    ...new Set([
      ...(customerBlocked ? ['customer_status'] : []),
      ...matches.map((m) => m.match_type),
    ]),
  ];
  await writeEvent(tx, ctx, {
    eventType: blocked ? 'blocklist.blocked' : 'blocklist.flagged',
    entityType: 'order',
    entityId: input.orderId,
    orderId: input.orderId,
    customerId: input.customerId,
    payload: { stage: input.stage, match_types: matchTypes, entry_ids: matches.map((m) => m.id) },
  });
  if (blocked) {
    return {
      outcome: 'blocked',
      reason: matches.some((m) => m.action === 'block') ? 'blocklist' : 'customer_blocked',
      matchTypes,
    };
  }
  return { outcome: 'flagged', matchTypes };
}

export type CardForCharge = {
  paymentMethodId: string;
  tokenId: string;
  token: string;
  bin: string;
  last4: string;
  brand: string;
  expMonth: number;
  expYear: number;
  fingerprint: string | null;
  fingerprintScope: string | null;
};

// A saved card for a charge without the customer typing it again (upsells, later rebills)
export async function cardForChargeInTx(
  tx: Tx,
  paymentMethodId: string,
  tokenId: string,
): Promise<CardForCharge> {
  const card = await findCardForCharge(tx, paymentMethodId, tokenId);
  if (card?.status !== 'active' || !card.bin || !card.last4 || !card.brand) {
    throw new AppError('CARD_NOT_USABLE', 409, 'The saved card can no longer be charged');
  }
  if (card.exp_month === null || card.exp_year === null) {
    throw new AppError('CARD_NOT_USABLE', 409, 'The saved card has no expiry date');
  }
  return {
    paymentMethodId: card.id,
    tokenId: card.token_id,
    token: card.token,
    bin: card.bin,
    last4: card.last4,
    brand: card.brand,
    expMonth: card.exp_month,
    expYear: card.exp_year,
    fingerprint: card.fingerprint,
    fingerprintScope: card.fingerprint_scope,
  };
}
