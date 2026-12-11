import { sql } from 'kysely';

import type { Tx } from '../../platform/db.js';

// SQL for the provider sync: NMI's own records (provider.*) and the payments they match.

export async function findNmiAccounts(tx: Tx) {
  return tx
    .selectFrom('merchant.provider_accounts')
    .select(['id', 'api_base_url', 'credentials_secret_ref'])
    .where('provider_code', '=', 'nmi')
    .where('status', '=', 'active')
    .where('deactivated_at', 'is', null)
    .execute();
}

export async function findCursor(tx: Tx, providerAccountId: string) {
  return tx
    .selectFrom('provider.sync_cursors')
    .select(['last_modified_until', sql<number>`extract(epoch FROM overlap)`.as('overlap_seconds')])
    .where('provider_account_id', '=', providerAccountId)
    .executeTakeFirst();
}

export async function saveCursor(
  tx: Tx,
  row: {
    clientId: number;
    providerAccountId: string;
    until: Date | null; // null: keep where it was (a run that didn't finish)
    status: 'ok' | 'failed' | 'partial';
  },
) {
  const now = new Date();
  await tx
    .insertInto('provider.sync_cursors')
    .values({
      client_id: row.clientId,
      provider_account_id: row.providerAccountId,
      last_modified_until: row.until ?? new Date(0),
      last_run_at: now,
      last_status: row.status,
    })
    .onConflict((oc) =>
      oc.columns(['client_id', 'provider_account_id']).doUpdateSet((eb) => ({
        last_modified_until: row.until ?? eb.ref('provider.sync_cursors.last_modified_until'),
        last_run_at: now,
        last_status: row.status,
      })),
    )
    .execute();
}

export async function findMidByRef(tx: Tx, providerAccountId: string, externalRef: string) {
  const row = await tx
    .selectFrom('merchant.mids')
    .select('id')
    .where('provider_account_id', '=', providerAccountId)
    .where('external_ref', '=', externalRef)
    .executeTakeFirst();
  return row?.id ?? null;
}

export type ProviderRecordRow = {
  client_id: number;
  id: string;
  provider_account_id: string;
  provider_txn_id: string;
  our_ref_sent: string | null;
  status_raw: string;
  mid_ref_raw: string | null;
  mid_id: string | null;
  txn_type_raw: string;
  amount: number;
  currency: string;
  card_bin: string | null;
  card_last4: string | null;
  auth_code: string | null;
  last_modified_at: Date;
  last_modified_at_raw: string;
};

// One row per NMI transaction: inserted the first time, refreshed after. Returns its id and
// the match status it had before this run.
export async function upsertProviderRecord(tx: Tx, row: ProviderRecordRow) {
  const before = await tx
    .selectFrom('provider.provider_records')
    .select(['id', 'match_status'])
    .where('provider_account_id', '=', row.provider_account_id)
    .where('provider_txn_id', '=', row.provider_txn_id)
    .executeTakeFirst();
  if (!before) {
    await tx.insertInto('provider.provider_records').values(row).execute();
    return { id: row.id, previousMatch: null };
  }
  await tx
    .updateTable('provider.provider_records')
    .set({
      our_ref_sent: row.our_ref_sent,
      status_raw: row.status_raw,
      mid_ref_raw: row.mid_ref_raw,
      mid_id: row.mid_id,
      amount: row.amount,
      card_bin: row.card_bin,
      card_last4: row.card_last4,
      auth_code: row.auth_code,
      last_modified_at: row.last_modified_at,
      last_modified_at_raw: row.last_modified_at_raw,
    })
    .where('id', '=', before.id)
    .execute();
  return { id: before.id, previousMatch: before.match_status };
}

export type ProviderActionRow = {
  client_id: number;
  id: string;
  action_at: Date;
  provider_record_id: string;
  action_type: string;
  amount: number; // signed: a refund is negative, as NMI reports it
  success: boolean;
  raw_response_code: string | null;
  raw_response_text: string | null;
  batch_ref: string | null;
  action_at_raw: string;
  source: string;
};

// Insert-only: an action already stored (same record, type, time and amount) is skipped
export async function insertProviderActions(tx: Tx, rows: ProviderActionRow[]) {
  if (rows.length === 0) {
    return;
  }
  await tx
    .insertInto('provider.provider_record_actions')
    .values(rows)
    .onConflict((oc) =>
      oc
        .columns(['client_id', 'provider_record_id', 'action_type', 'action_at', 'amount'])
        .doNothing(),
    )
    .execute();
}

export async function setRecordMatch(
  tx: Tx,
  id: string,
  transactionId: string | null,
  matchStatus: 'matched' | 'unmatched' | 'mismatch',
) {
  await tx
    .updateTable('provider.provider_records')
    .set({ transaction_id: transactionId, match_status: matchStatus })
    .where('id', '=', id)
    .execute();
}

// Our payment rows, with the status that counts: a correction's, when the row has one
const ourRow = (tx: Tx) =>
  tx
    .selectFrom('sales.transactions as t')
    .leftJoin('sales.transactions as c', (join) =>
      join.onRef('c.client_id', '=', 't.client_id').onRef('c.corrects_transaction_id', '=', 't.id'),
    )
    .select([
      't.id',
      't.order_id',
      't.transaction_type',
      't.status',
      't.amount',
      't.provider_txn_id',
      't.parent_transaction_id',
      't.provider_account_id',
      't.created_at',
      'c.id as correction_id',
      sql<string>`coalesce(c.status, t.status)`.as('effective_status'),
    ])
    .where('t.corrects_transaction_id', 'is', null);

export type OurRow = Awaited<ReturnType<typeof findOurRowById>>;

export async function findOurRowById(tx: Tx, id: string) {
  return ourRow(tx).where('t.id', '=', id).executeTakeFirst();
}

// Our sale or refund with this NMI id (several: one approved, and earlier tries that failed
// with the same id are possible only for voids, which are not looked up here)
export async function findOurRowByProviderId(
  tx: Tx,
  providerAccountId: string,
  providerTxnId: string,
) {
  return ourRow(tx)
    .where('t.provider_account_id', '=', providerAccountId)
    .where('t.provider_txn_id', '=', providerTxnId)
    .where('t.transaction_type', 'in', ['sale', 'refund'])
    .orderBy('t.created_at')
    .executeTakeFirst();
}

export async function findVoidsOfSale(tx: Tx, saleId: string) {
  return ourRow(tx)
    .where('t.parent_transaction_id', '=', saleId)
    .where('t.transaction_type', '=', 'void')
    .orderBy('t.created_at')
    .execute();
}

// The NMI account a webhook URL names (its random token), within the client in the URL
export async function findAccountByWebhookToken(tx: Tx, token: string) {
  return tx
    .selectFrom('merchant.provider_accounts')
    .select(['id', 'api_base_url', 'credentials_secret_ref', 'webhook_secret_ref'])
    .where('provider_code', '=', 'nmi')
    .where('webhook_token', '=', token)
    .where('status', '=', 'active')
    .where('deactivated_at', 'is', null)
    .executeTakeFirst();
}

// Webhook dedupe: false when this event was already received
export async function insertReceipt(
  tx: Tx,
  row: {
    client_id: number;
    id: string;
    provider_account_id: string;
    provider_event_id: string;
    inbound_message_id: string;
    inbound_received_at: Date;
  },
) {
  const inserted = await tx
    .insertInto('platform.inbound_receipts')
    .values({ ...row, provider_code: 'nmi' })
    .onConflict((oc) =>
      oc
        .columns(['client_id', 'provider_code', 'provider_account_id', 'provider_event_id'])
        .doNothing(),
    )
    .returning('id')
    .executeTakeFirst();
  return inserted !== undefined;
}

export async function finishReceipt(tx: Tx, id: string, error: string | null) {
  await tx
    .updateTable('platform.inbound_receipts')
    .set((eb) => ({
      status: error ? 'failed' : 'processed',
      processed_at: error ? null : new Date(),
      error,
      attempt_count: eb('attempt_count', '+', 1),
    }))
    .where('id', '=', id)
    .execute();
}
