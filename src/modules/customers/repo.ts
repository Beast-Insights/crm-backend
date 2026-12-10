import { sql } from 'kysely';

import type { Tx } from '../../platform/db.js';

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
