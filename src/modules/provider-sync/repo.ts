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

// --- Settlement batches (docs/PAYMENTS.md, "Settlement batches") ---

// Batches with a settle action stored since `since` (this run), plus recent ones not yet
// matched: those are checked again, as late records or corrections can change them.
export async function findBatchesToCheck(tx: Tx, providerAccountId: string, since: Date) {
  const fresh = await tx
    .selectFrom('provider.provider_record_actions as a')
    .innerJoin('provider.provider_records as r', 'r.id', 'a.provider_record_id')
    .select('a.batch_ref')
    .distinct()
    .where('r.provider_account_id', '=', providerAccountId)
    .where('a.action_type', '=', 'settle')
    .where('a.success', '=', true)
    .where('a.batch_ref', 'is not', null)
    .where('a.created_at', '>=', since)
    .execute();
  const open = await tx
    .selectFrom('provider.settlement_batches')
    .select('batch_ref')
    .where('provider_account_id', '=', providerAccountId)
    .where('match_status', '!=', 'matched')
    .where('settled_on', '>=', sql<Date>`current_date - 30`)
    .execute();
  return [...new Set([...fresh, ...open].map((row) => row.batch_ref ?? ''))].filter(Boolean);
}

// Each NMI record settled in a batch, with the payment it matched. `kind` is refund when the
// record is a refund or credit; the settled amount is taken unsigned, as NMI's sign for a
// settled refund is not confirmed on a real batch yet.
export async function findBatchItems(tx: Tx, providerAccountId: string, batchRef: string) {
  return tx
    .selectFrom('provider.provider_record_actions as a')
    .innerJoin('provider.provider_records as r', 'r.id', 'a.provider_record_id')
    .leftJoin('sales.transactions as t', (join) =>
      join.onRef('t.client_id', '=', 'r.client_id').onRef('t.id', '=', 'r.transaction_id'),
    )
    .select([
      'r.id as provider_record_id',
      'r.provider_txn_id',
      'r.transaction_id',
      'r.match_status',
      'r.mid_id',
      'r.mid_ref_raw',
      'r.currency',
      'a.action_at as settled_at',
      sql<number>`abs(a.amount)`.as('settled_amount'),
      sql<'sale' | 'refund'>`CASE WHEN EXISTS (
        SELECT 1 FROM provider.provider_record_actions x
        WHERE x.client_id = r.client_id AND x.provider_record_id = r.id
          AND x.action_type IN ('refund', 'credit')) THEN 'refund' ELSE 'sale' END`.as('kind'),
      't.transaction_type as our_type',
      't.amount as our_amount',
      't.order_id',
    ])
    .where('r.provider_account_id', '=', providerAccountId)
    .where('a.action_type', '=', 'settle')
    .where('a.success', '=', true)
    .where('a.batch_ref', '=', batchRef)
    .orderBy('a.action_at')
    .orderBy('r.provider_txn_id')
    .execute();
}

export type BatchItem = Awaited<ReturnType<typeof findBatchItems>>[number];

export type SettlementBatchRow = {
  client_id: number;
  id: string;
  provider_account_id: string;
  batch_ref: string;
  mid_ref_raw: string | null;
  mid_id: string | null;
  settled_on: string; // YYYY-MM-DD, UTC
  txn_count: number;
  gross_amount: number;
  refund_amount: number;
  net_amount: number;
  currency: string;
  match_status: 'matched' | 'mismatch';
  our_net_amount: number;
  problems: string[];
};

// Inserted the first time, refreshed after. Returns its id and the status it had before.
export async function upsertSettlementBatch(tx: Tx, row: SettlementBatchRow) {
  const before = await tx
    .selectFrom('provider.settlement_batches')
    .select(['id', 'match_status'])
    .where('provider_account_id', '=', row.provider_account_id)
    .where('batch_ref', '=', row.batch_ref)
    .executeTakeFirst();
  const values = {
    mid_ref_raw: row.mid_ref_raw,
    mid_id: row.mid_id,
    settled_on: row.settled_on,
    txn_count: row.txn_count,
    gross_amount: row.gross_amount,
    refund_amount: row.refund_amount,
    net_amount: row.net_amount,
    currency: row.currency,
    match_status: row.match_status,
    our_net_amount: row.our_net_amount,
    problems: JSON.stringify(row.problems),
    checked_at: new Date(),
  };
  if (!before) {
    await tx
      .insertInto('provider.settlement_batches')
      .values({
        ...values,
        client_id: row.client_id,
        id: row.id,
        provider_account_id: row.provider_account_id,
        provider_code: 'nmi',
        batch_ref: row.batch_ref,
        // NMI closes the batch itself (gateway-side, terminal capture)
        capture_mode: 'terminal',
      })
      .execute();
    return { id: row.id, previousStatus: null };
  }
  await tx
    .updateTable('provider.settlement_batches')
    .set(values)
    .where('id', '=', before.id)
    .execute();
  return { id: before.id, previousStatus: before.match_status };
}

const BATCH_COLUMNS = [
  'id',
  'provider_account_id',
  'batch_ref',
  'mid_id',
  'mid_ref_raw',
  'txn_count',
  'gross_amount',
  'refund_amount',
  'net_amount',
  'currency',
  'match_status',
  'our_net_amount',
  'problems',
  'checked_at',
] as const;

// a date column as text: pg would turn it into a local-midnight Date
const SETTLED_ON = sql<string>`to_char(settled_on, 'YYYY-MM-DD')`.as('settled_on');

export type SettlementBatchFilter = {
  settledFrom?: string;
  settledTo?: string;
  midId?: string;
  matchStatus?: string;
  limit: number;
};

export async function listSettlementBatches(tx: Tx, filter: SettlementBatchFilter) {
  let query = tx.selectFrom('provider.settlement_batches').select(BATCH_COLUMNS).select(SETTLED_ON);
  if (filter.settledFrom) {
    query = query.where('settled_on', '>=', sql<Date>`${filter.settledFrom}::date`);
  }
  if (filter.settledTo) {
    query = query.where('settled_on', '<=', sql<Date>`${filter.settledTo}::date`);
  }
  if (filter.midId) {
    query = query.where('mid_id', '=', filter.midId);
  }
  if (filter.matchStatus) {
    query = query.where('match_status', '=', filter.matchStatus);
  }
  return query.orderBy('settled_on', 'desc').orderBy('batch_ref').limit(filter.limit).execute();
}

export type SettlementBatch = Awaited<ReturnType<typeof listSettlementBatches>>[number];

export async function findSettlementBatch(tx: Tx, id: string) {
  return tx
    .selectFrom('provider.settlement_batches')
    .select(BATCH_COLUMNS)
    .select(SETTLED_ON)
    .where('id', '=', id)
    .executeTakeFirst();
}

// The database's clock: settle actions are stamped with it (created_at), so "stored this run"
// is compared on the same clock
export async function dbNow(tx: Tx): Promise<Date> {
  const { rows } = await sql<{ now: Date }>`SELECT now() AS now`.execute(tx);
  return rows[0]?.now ?? new Date();
}
