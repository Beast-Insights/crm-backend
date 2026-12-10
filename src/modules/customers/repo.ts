import { type Insertable, sql } from 'kysely';

import type { Tx } from '../../platform/db.js';
import type { DB } from '../../platform/db-types.js';

// SQL for crm.customers, crm.addresses, crm.payment_methods, crm.payment_method_tokens.

const CUSTOMER_COLUMNS = [
  'id',
  'customer_no',
  'email',
  'first_name',
  'last_name',
  'phone',
  'status',
  'created_at',
] as const;

// Same email = same customer, even when two orders arrive at the same moment (v4).
export async function upsertCustomerByEmail(
  tx: Tx,
  row: {
    client_id: number;
    id: string;
    customer_no: string;
    email: string;
    first_name: string;
    last_name: string;
    phone: string | null;
  },
) {
  const { rows } = await sql<{ id: string; created: boolean }>`
    INSERT INTO crm.customers (client_id, id, customer_no, email, first_name, last_name, phone)
    VALUES (${row.client_id}, ${row.id}, ${row.customer_no}, ${row.email}, ${row.first_name},
            ${row.last_name}, ${row.phone})
    ON CONFLICT (client_id, lower(email)) WHERE merged_into_customer_id IS NULL AND deactivated_at IS NULL
    DO UPDATE SET phone = coalesce(crm.customers.phone, EXCLUDED.phone)
    RETURNING id, (xmax = 0) AS created`.execute(tx);
  const result = rows[0];
  if (!result) {
    throw new Error('customer upsert returned no row');
  }
  return result;
}

export async function findCustomer(tx: Tx, id: string) {
  return tx
    .selectFrom('crm.customers')
    .select(CUSTOMER_COLUMNS)
    .where('id', '=', id)
    .executeTakeFirst();
}

export async function searchCustomers(tx: Tx, q: string | undefined, limit: number) {
  let query = tx
    .selectFrom('crm.customers as c')
    .select(CUSTOMER_COLUMNS.map((c) => `c.${c}` as const));
  if (q) {
    const term = q.toLowerCase();
    query = query.where((eb) =>
      eb.or([
        eb(sql`lower(c.email)`, '=', term),
        eb('c.phone', '=', q),
        eb(sql`lower(c.last_name)`, '=', term),
        eb('c.customer_no', '=', q.toUpperCase()),
        ...(/^\d{4}$/.test(q)
          ? [
              eb.exists(
                eb
                  .selectFrom('crm.payment_methods as pm')
                  .select('pm.id')
                  .whereRef('pm.client_id', '=', 'c.client_id')
                  .whereRef('pm.customer_id', '=', 'c.id')
                  .where('pm.last4', '=', q),
              ),
            ]
          : []),
      ]),
    );
  }
  return query.orderBy('c.created_at', 'desc').limit(limit).execute();
}

export async function insertAddress(
  tx: Tx,
  row: {
    client_id: number;
    id: string;
    customer_id: string;
    address_type: 'billing' | 'shipping';
    line1: string;
    line2: string | null;
    city: string;
    region: string | null;
    postal_code: string;
    country_code: string;
  },
) {
  await tx.insertInto('crm.addresses').values(row).execute();
}

export async function findAddresses(tx: Tx, customerId: string) {
  return tx
    .selectFrom('crm.addresses')
    .select([
      'id',
      'address_type',
      'line1',
      'line2',
      'city',
      'region',
      'postal_code',
      'country_code',
    ])
    .where('customer_id', '=', customerId)
    .where('deactivated_at', 'is', null)
    .orderBy('created_at', 'desc')
    .execute();
}

export async function findPaymentMethodByToken(tx: Tx, customerId: string, token: string) {
  return tx
    .selectFrom('crm.payment_method_tokens as t')
    .innerJoin('crm.payment_methods as pm', (j) =>
      j.onRef('pm.client_id', '=', 't.client_id').onRef('pm.id', '=', 't.payment_method_id'),
    )
    .select(['pm.id as payment_method_id', 't.id as token_id'])
    .where('t.provider_code', '=', 'vgs')
    .where('t.token', '=', token)
    .where('pm.customer_id', '=', customerId)
    .executeTakeFirst();
}

export async function insertPaymentMethod(
  tx: Tx,
  row: {
    client_id: number;
    id: string;
    customer_id: string;
    method_type: string;
    method_family: string;
    display_label: string;
    fingerprint: string | null;
    fingerprint_scope: string | null;
    bin: string;
    last4: string;
    brand: string;
    funding: string | null;
    exp_month: number;
    exp_year: number;
    issuer_name: string | null;
    issuer_country: string | null;
    billing_address_id: string;
    cvv_expires_at: Date | null;
    details: string;
  },
) {
  await tx.insertInto('crm.payment_methods').values(row).execute();
}

export async function insertToken(
  tx: Tx,
  row: {
    client_id: number;
    id: string;
    payment_method_id: string;
    token: string;
    token_scope: string;
  },
) {
  await tx
    .insertInto('crm.payment_method_tokens')
    .values({ ...row, token_kind: 'vault', provider_code: 'vgs' })
    .execute();
}

export async function updatePaymentMethodCvvExpiry(tx: Tx, id: string, cvvExpiresAt: Date | null) {
  await tx
    .updateTable('crm.payment_methods')
    .set((eb) => ({ cvv_expires_at: cvvExpiresAt, version: eb('version', '+', 1) }))
    .where('id', '=', id)
    .execute();
}

export async function updateCofStatus(tx: Tx, id: string, cofStatus: 'established' | 'invalid') {
  await tx
    .updateTable('crm.payment_methods')
    .set((eb) => ({ cof_status: cofStatus, version: eb('version', '+', 1) }))
    .where('id', '=', id)
    .where('cof_status', '<>', cofStatus)
    .execute();
}

export async function findPaymentMethods(tx: Tx, customerId: string) {
  return tx
    .selectFrom('crm.payment_methods')
    .select([
      'id',
      'display_label',
      'brand',
      'last4',
      'exp_month',
      'exp_year',
      'funding',
      'status',
      'created_at',
    ])
    .where('customer_id', '=', customerId)
    .orderBy('created_at', 'desc')
    .execute();
}

export async function findPaymentMethodsByIds(tx: Tx, ids: string[]) {
  if (ids.length === 0) {
    return [];
  }
  return tx
    .selectFrom('crm.payment_methods')
    .select([
      'id',
      'display_label',
      'brand',
      'last4',
      'exp_month',
      'exp_year',
      'funding',
      'status',
      'created_at',
    ])
    .where('id', 'in', ids)
    .execute();
}

export async function findCustomersByIds(tx: Tx, ids: string[]) {
  if (ids.length === 0) {
    return [];
  }
  return tx.selectFrom('crm.customers').select(CUSTOMER_COLUMNS).where('id', 'in', ids).execute();
}

// ---- blocklist ----------------------------------------------------------------------

export type BlocklistKeys = {
  appliesTo: string;
  campaignId: string;
  productIds: string[];
  customerId: string;
  email: string;
  emailDomain: string;
  phone: string | null;
  ip: string | null;
  fingerprint: string | null;
  fingerprintScope: string | null;
  bin: string | null;
  binLast4: string | null;
  addressHash: string | null;
};

// Active entries that match any of the keys, for this stage and scope. Block entries first.
export async function findBlocklistMatches(tx: Tx, keys: BlocklistKeys) {
  const products = keys.productIds.length > 0 ? keys.productIds : [null];
  const { rows } = await sql<{ id: string; match_type: string; action: 'block' | 'review' }>`
    SELECT id, match_type, action
    FROM crm.blocklist_entries
    WHERE deactivated_at IS NULL
      AND ${keys.appliesTo} = ANY (applies_to)
      AND (scope_type = 'all'
        OR (scope_type = 'campaign' AND scope_id = ${keys.campaignId}::uuid)
        OR (scope_type = 'product' AND scope_id IN (${sql.join(products.map((p) => sql`${p}::uuid`))})))
      AND (
           (match_type = 'customer' AND customer_id = ${keys.customerId}::uuid)
        OR (match_type = 'email' AND value_normalized = ${keys.email})
        OR (match_type = 'email_domain' AND value_normalized = ${keys.emailDomain})
        OR (match_type = 'phone' AND value_normalized = ${keys.phone})
        OR (match_type = 'ip' AND value_normalized = host(${keys.ip}::inet))
        OR (match_type = 'ip_range' AND ip_range >>= ${keys.ip}::inet)
        OR (match_type = 'card_fingerprint' AND value_normalized = ${keys.fingerprint}
            AND fingerprint_scope = ${keys.fingerprintScope})
        OR (match_type = 'card_bin' AND ${keys.bin} LIKE value_normalized || '%')
        OR (match_type = 'card_bin_range' AND left(${keys.bin}, length(bin_from)) BETWEEN bin_from AND bin_to)
        OR (match_type = 'card_bin_last4' AND value_normalized = ${keys.binLast4})
        OR (match_type = 'address_hash' AND value_normalized = ${keys.addressHash})
      )
    ORDER BY (action = 'block') DESC, created_at`.execute(tx);
  return rows;
}

export async function insertBlocklistHits(
  tx: Tx,
  rows: Insertable<DB['platform.blocklist_hits']>[],
) {
  if (rows.length > 0) {
    await tx.insertInto('platform.blocklist_hits').values(rows).execute();
  }
}

export async function findCustomerStatus(tx: Tx, id: string) {
  const row = await tx
    .selectFrom('crm.customers')
    .select('status')
    .where('id', '=', id)
    .executeTakeFirst();
  return row?.status;
}

// A saved card as a later charge needs it: the stored alias and the card's details
export async function findCardForCharge(tx: Tx, paymentMethodId: string, tokenId: string) {
  return tx
    .selectFrom('crm.payment_methods as pm')
    .innerJoin('crm.payment_method_tokens as t', (j) =>
      j.onRef('t.client_id', '=', 'pm.client_id').onRef('t.payment_method_id', '=', 'pm.id'),
    )
    .select([
      'pm.id',
      'pm.status',
      'pm.bin',
      'pm.last4',
      'pm.brand',
      'pm.exp_month',
      'pm.exp_year',
      'pm.fingerprint',
      'pm.fingerprint_scope',
      't.id as token_id',
      't.token',
    ])
    .where('pm.id', '=', paymentMethodId)
    .where('t.id', '=', tokenId)
    .executeTakeFirst();
}
