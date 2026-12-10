import type { CardDetails } from '../../adapters/vgs/vgs.js';
import type { Ctx } from '../../platform/context.js';
import { type Db, type Tx, withClient } from '../../platform/db.js';
import { AppError } from '../../platform/errors.js';
import { writeEvent } from '../../platform/events.js';
import { uuidv7 } from '../../platform/ids.js';
import { toPublicId } from '../../platform/public-id.js';
import {
  findAddresses,
  findCustomer,
  findCustomersByIds,
  findPaymentMethodByToken,
  findPaymentMethods,
  findPaymentMethodsByIds,
  insertAddress,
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
    details: JSON.stringify({ vgs_card_id: input.card.cardId }),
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
