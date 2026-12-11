import { createHmac, timingSafeEqual } from 'node:crypto';

import {
  type NmiAction,
  nmiQuery,
  nmiQueryRange,
  type NmiRecord,
  parseNmiDate,
  resultFromAction,
} from '../../adapters/nmi/query.js';
import type { Ctx } from '../../platform/context.js';
import { type Db, type Tx, withClient } from '../../platform/db.js';
import { writeEvent } from '../../platform/events.js';
import { uuidv7 } from '../../platform/ids.js';
import { toMinorUnits } from '../../platform/money.js';
import { ProviderCallError } from '../../platform/provider-http.js';
import { logInboundMessage } from '../../platform/provider-log.js';
import { resolveSecret } from '../../platform/secrets.js';
import { correctFromProvider, nmiAccount } from '../orders/service.js';
import {
  findAccountByWebhookToken,
  findCursor,
  findMidByRef,
  findNmiAccounts,
  findOurRowById,
  findOurRowByProviderId,
  findVoidsOfSale,
  finishReceipt,
  insertProviderActions,
  insertReceipt,
  type OurRow,
  saveCursor,
  setRecordMatch,
  upsertProviderRecord,
} from './repo.js';

// The provider sync (docs/PAYMENTS.md, "Provider sync"). Reads NMI's own records for every
// action since the last run, stores them (provider.*), and compares them with our payments:
// - NMI approved what we recorded as declined or failed: a correction row (orders module)
// - anything else that disagrees: left for a person (event provider_record.mismatch)
// - payments still waiting for an answer are the status checker's, not touched here
// Read-only at NMI: never sends money.

export type SyncOptions = {
  firstRunLookbackMs: number; // where a new account starts
  lagMs: number; // don't read the last moments: NMI may still be writing them
  pageSize: number;
  maxPages: number; // per run; the rest waits for the next run
};

export const SYNC_DEFAULTS: SyncOptions = {
  firstRunLookbackMs: 3 * 24 * 60 * 60_000,
  lagMs: 60_000,
  pageSize: 500,
  maxPages: 20,
};

export type SyncSummary = {
  records: number;
  matched: number;
  unmatched: number;
  corrected: number;
  review: number;
  failed: number;
};

const ACTION_TYPES = new Set([
  'sale',
  'auth',
  'capture',
  'void',
  'settle',
  'refund',
  'credit',
  'return',
  'chargeback',
]);
const UNRESOLVED = new Set(['pending', 'processing', 'unknown', 'requires_action']);
// how long before NMI's void our void row can have been made: NMI's dates are whole seconds
const VOID_WINDOW_MS = 5 * 60_000;

export async function syncProviderAccounts(
  deps: { db: Db; env?: NodeJS.ProcessEnv },
  ctx: Ctx,
  options: SyncOptions = SYNC_DEFAULTS,
  now: Date = new Date(),
): Promise<SyncSummary> {
  const total: SyncSummary = {
    records: 0,
    matched: 0,
    unmatched: 0,
    corrected: 0,
    review: 0,
    failed: 0,
  };
  const accounts = await withClient(deps.db, ctx.clientId, (tx) => findNmiAccounts(tx));
  for (const account of accounts) {
    const summary = await syncAccount(deps, ctx, account, options, now);
    for (const key of Object.keys(total) as (keyof SyncSummary)[]) {
      total[key] += summary[key];
    }
  }
  return total;
}

async function syncAccount(
  deps: { db: Db; env?: NodeJS.ProcessEnv },
  ctx: Ctx,
  account: { id: string; api_base_url: string | null; credentials_secret_ref: string | null },
  options: SyncOptions,
  now: Date,
): Promise<SyncSummary> {
  const summary: SyncSummary = {
    records: 0,
    matched: 0,
    unmatched: 0,
    corrected: 0,
    review: 0,
    failed: 0,
  };
  const nmi = nmiAccount(
    {
      providerAccountId: account.id,
      apiBaseUrl: account.api_base_url,
      credentialsSecretRef: account.credentials_secret_ref,
    },
    deps.env,
  );
  const cursor = await withClient(deps.db, ctx.clientId, (tx) => findCursor(tx, account.id));
  const from = cursor
    ? new Date(cursor.last_modified_until.getTime() - cursor.overlap_seconds * 1000)
    : new Date(now.getTime() - options.firstRunLookbackMs);
  const until = new Date(now.getTime() - options.lagMs);
  let complete = false;
  try {
    for (let page = 0; page < options.maxPages; page += 1) {
      const records = await nmiQueryRange(deps.db, ctx, nmi, {
        from,
        until,
        page,
        pageSize: options.pageSize,
      });
      for (const record of records) {
        summary.records += 1;
        try {
          const outcome = await withClient(deps.db, ctx.clientId, (tx) =>
            syncRecord(tx, ctx, account.id, record),
          );
          summary[outcome] += 1;
        } catch (error) {
          summary.failed += 1;
          ctx.log.error(
            { err: error, providerTxnId: record.transactionId },
            'provider record not synced',
          );
        }
      }
      if (records.length < options.pageSize) {
        complete = true;
        break;
      }
    }
  } catch (error) {
    if (!(error instanceof ProviderCallError)) {
      throw error;
    }
    ctx.log.warn({ err: error, providerAccountId: account.id }, 'NMI query failed; will retry');
  }
  // the window moves on only once every record in it was read and stored
  const ok = complete && summary.failed === 0;
  await withClient(deps.db, ctx.clientId, (tx) =>
    saveCursor(tx, {
      clientId: ctx.clientId,
      providerAccountId: account.id,
      until: ok ? until : null,
      status: ok ? 'ok' : summary.records > 0 ? 'partial' : 'failed',
    }),
  );
  return summary;
}

type Outcome = 'matched' | 'unmatched' | 'corrected' | 'review';

async function syncRecord(
  tx: Tx,
  ctx: Ctx,
  providerAccountId: string,
  record: NmiRecord,
): Promise<Outcome> {
  const currency = record.currency ?? 'USD';
  const actions = record.actions
    .map((action) => ({ action, at: parseNmiDate(action.date) }))
    .filter(
      (a): a is { action: NmiAction; at: Date } => a.at !== null && ACTION_TYPES.has(a.action.type),
    );
  const main = actions.find((a) => ['sale', 'refund', 'credit', 'auth'].includes(a.action.type));
  const latest = actions.reduce<{ action: NmiAction; at: Date } | undefined>(
    (max, a) => (!max || a.at > max.at ? a : max),
    undefined,
  );
  const cents = (amount: string) => {
    const negative = amount.startsWith('-');
    const value = toMinorUnits(negative ? amount.slice(1) : amount, currency);
    return negative ? -value : value;
  };

  const { id: recordId, previousMatch } = await upsertProviderRecord(tx, {
    client_id: ctx.clientId,
    id: uuidv7(),
    provider_account_id: providerAccountId,
    provider_txn_id: record.transactionId,
    our_ref_sent: record.orderId,
    status_raw: record.condition ?? '',
    mid_ref_raw: record.processorId,
    mid_id: record.processorId
      ? await findMidByRef(tx, providerAccountId, record.processorId)
      : null,
    txn_type_raw: record.transactionType ?? '',
    amount: main ? Math.abs(cents(main.action.amount)) : 0,
    currency,
    card_bin: record.ccBin,
    card_last4: record.ccNumber ? record.ccNumber.slice(-4) : null,
    auth_code: record.authCode,
    last_modified_at: latest?.at ?? new Date(),
    last_modified_at_raw: latest?.action.date ?? '',
  });
  await insertProviderActions(
    tx,
    actions.map(({ action, at }) => ({
      client_id: ctx.clientId,
      id: uuidv7(),
      action_at: at,
      provider_record_id: recordId,
      action_type: action.type,
      amount: cents(action.amount),
      success: action.success,
      raw_response_code: action.responseCode,
      raw_response_text: action.responseText,
      batch_ref: action.batchId && action.batchId !== '0' ? action.batchId : null,
      action_at_raw: action.date ?? '',
      source: 'query_api',
    })),
  );

  const ours = await findOurPayment(tx, providerAccountId, record);
  if (!ours || !main) {
    await setRecordMatch(tx, recordId, ours?.id ?? null, 'unmatched');
    return 'unmatched';
  }
  if (UNRESOLVED.has(ours.effective_status)) {
    // the status checker's: it asks NMI about exactly this payment
    await setRecordMatch(tx, recordId, ours.id, 'unmatched');
    return 'unmatched';
  }

  const problems: string[] = [];
  const state = { corrected: false };
  const check = async (row: NonNullable<OurRow>, action: NmiAction) => {
    const nmiApproved = action.success;
    const weApproved = row.effective_status === 'approved';
    if (Math.abs(cents(action.amount)) !== row.amount) {
      problems.push(
        `${row.transaction_type} amount: NMI ${action.amount}, ours ${String(row.amount)}`,
      );
    } else if (nmiApproved && !weApproved) {
      const outcome = await correctFromProvider(tx, ctx, row.id, resultFromAction(record, action));
      if (outcome.kind === 'review') {
        problems.push(`${row.transaction_type}: ${outcome.reason}`);
      } else if (outcome.kind === 'corrected') {
        state.corrected = true;
      }
    } else if (!nmiApproved && weApproved) {
      problems.push(`${row.transaction_type}: we recorded approved, NMI did not`);
    }
  };

  await check(ours, main.action);
  if (ours.transaction_type === 'sale') {
    await checkVoids(tx, ctx, record, ours, actions, problems, () => {
      state.corrected = true;
    });
  }

  if (problems.length > 0) {
    await setRecordMatch(tx, recordId, ours.id, 'mismatch');
    if (previousMatch !== 'mismatch') {
      await writeEvent(tx, ctx, {
        eventType: 'provider_record.mismatch',
        entityType: 'provider_record',
        entityId: recordId,
        orderId: ours.order_id,
        payload: { provider_txn_id: record.transactionId, transaction_id: ours.id, problems },
      });
    }
    ctx.log.warn({ providerTxnId: record.transactionId, problems }, 'NMI disagrees with us');
    return 'review';
  }
  await setRecordMatch(tx, recordId, ours.id, 'matched');
  return state.corrected ? 'corrected' : 'matched';
}

// Our sale or refund for an NMI record: by NMI's id; else by the order_id we sent. A void
// rewrites a sale's order_id to the void's id, so an order_id can point at our void: its
// sale is the payment.
async function findOurPayment(tx: Tx, providerAccountId: string, record: NmiRecord) {
  const byId = await findOurRowByProviderId(tx, providerAccountId, record.transactionId);
  if (byId) {
    return byId;
  }
  if (!record.orderId || !/^[0-9a-f-]{36}$/i.test(record.orderId)) {
    return undefined;
  }
  const byRef = await findOurRowById(tx, record.orderId);
  if (byRef?.provider_account_id !== providerAccountId) {
    return undefined;
  }
  if (byRef.transaction_type === 'void' && byRef.parent_transaction_id) {
    const sale = await findOurRowById(tx, byRef.parent_transaction_id);
    return sale?.provider_txn_id === record.transactionId || !sale?.provider_txn_id
      ? sale
      : undefined;
  }
  return ['sale', 'refund'].includes(byRef.transaction_type) ? byRef : undefined;
}

// NMI voids a sale at most once. Which of our voids was it: the one made just before NMI's
// void (ours are written before they are sent). Only one may fit, else a person decides.
async function checkVoids(
  tx: Tx,
  ctx: Ctx,
  record: NmiRecord,
  sale: NonNullable<OurRow>,
  actions: { action: NmiAction; at: Date }[],
  problems: string[],
  onCorrected: () => void,
) {
  const nmiVoid = actions.find((a) => a.action.type === 'void' && a.action.success);
  const ours = await findVoidsOfSale(tx, sale.id);
  const weVoided = ours.some((v) => v.effective_status === 'approved');
  if (!nmiVoid) {
    if (weVoided) {
      problems.push('void: we recorded approved, NMI did not');
    }
    return;
  }
  if (weVoided) {
    return;
  }
  // NMI's date is whole seconds: our row may be up to a second "later"
  const voidAt = nmiVoid.at.getTime() + 1000;
  const fits = ours.filter(
    (v) => v.created_at.getTime() <= voidAt && v.created_at.getTime() >= voidAt - VOID_WINDOW_MS,
  );
  if (fits.some((v) => UNRESOLVED.has(v.effective_status))) {
    return; // the status checker's
  }
  const [only] = fits;
  if (!only || fits.length > 1) {
    problems.push(
      fits.length === 0
        ? 'void: NMI voided the sale and we have no void for it'
        : 'void: NMI voided the sale; more than one of our voids could be it',
    );
    return;
  }
  const outcome = await correctFromProvider(
    tx,
    ctx,
    only.id,
    resultFromAction(record, nmiVoid.action),
  );
  if (outcome.kind === 'review') {
    problems.push(`void: ${outcome.reason}`);
  } else if (outcome.kind === 'corrected') {
    onCorrected();
  }
}

// ---------- NMI webhooks ----------
// POST /v1/webhooks/nmi/{client}/{token}. NMI says something happened to a transaction; we
// don't act on what the message says: we read that transaction from NMI's Query API and
// match it as the sync does. So a webhook only makes the sync faster, and a lost or
// repeated one changes nothing (the sync reads everything every 5 minutes anyway).

export type WebhookOutcome =
  | { kind: 'unknown_account' }
  | { kind: 'bad_signature' }
  | { kind: 'duplicate' }
  | { kind: 'processed'; records: number }
  | { kind: 'failed'; error: string };

// Webhook-Signature: t=<nonce>,s=<hex HMAC-SHA256 of "<nonce>.<raw body>">
export function verifyNmiSignature(header: string | undefined, body: Buffer, key: string) {
  const parts = Object.fromEntries(
    (header ?? '').split(',').map((part) => {
      const at = part.indexOf('=');
      return [part.slice(0, at).trim(), part.slice(at + 1).trim()];
    }),
  );
  const nonce = parts.t;
  const signature = parts.s;
  if (!nonce || !signature || !/^[0-9a-f]+$/i.test(signature)) {
    return false;
  }
  const expected = createHmac('sha256', key)
    .update(Buffer.concat([Buffer.from(`${nonce}.`), body]))
    .digest();
  const given = Buffer.from(signature, 'hex');
  return given.length === expected.length && timingSafeEqual(given, expected);
}

// What we need from NMI's message; everything else is only logged
function readWebhook(body: unknown): { eventId: string | null; providerTxnId: string | null } {
  const message = (typeof body === 'object' && body !== null ? body : {}) as Record<
    string,
    unknown
  >;
  const inner = (
    typeof message.event_body === 'object' && message.event_body !== null ? message.event_body : {}
  ) as Record<string, unknown>;
  const text = (value: unknown) =>
    typeof value === 'string' && value !== ''
      ? value
      : typeof value === 'number'
        ? String(value)
        : null;
  return {
    eventId: text(message.event_id),
    providerTxnId: text(inner.transaction_id) ?? text(message.transaction_id),
  };
}

export async function receiveNmiWebhook(
  deps: { db: Db; env?: NodeJS.ProcessEnv },
  request: {
    clientId: number | null;
    token: string;
    rawBody: Buffer;
    signatureHeader: string | undefined;
    headers: Record<string, string>;
    remoteIp: string | undefined;
    requestId: string;
    log: Ctx['log'];
  },
): Promise<WebhookOutcome> {
  const receivedAt = new Date();
  let parsed: unknown;
  try {
    parsed = JSON.parse(request.rawBody.toString('utf8'));
  } catch {
    parsed = { _raw: request.rawBody.toString('utf8').slice(0, 10_000) };
  }
  const { eventId, providerTxnId } = readWebhook(parsed);
  const account =
    request.clientId === null
      ? undefined
      : await withClient(deps.db, request.clientId, (tx) =>
          findAccountByWebhookToken(tx, request.token),
        );
  const log = (clientId: number | null, signatureVerified: boolean | undefined, error?: string) =>
    logInboundMessage(deps.db, {
      clientId,
      provider: 'nmi',
      providerAccountId: account?.id,
      kind: 'webhook',
      providerEventId: eventId ?? undefined,
      signatureVerified,
      headers: request.headers,
      remoteIp: request.remoteIp,
      body: parsed,
      error,
      receivedAt,
    });

  if (!account || request.clientId === null) {
    // stored with no client: only ops can read it
    await log(null, undefined, 'no NMI account has this webhook URL');
    return { kind: 'unknown_account' };
  }
  const clientId = request.clientId;
  const key = account.webhook_secret_ref
    ? resolveSecret(account.webhook_secret_ref, deps.env)
    : null;
  const verified =
    key !== null && verifyNmiSignature(request.signatureHeader, request.rawBody, key);
  // logged before anything acts on it, valid or not (CLAUDE.md rule 12)
  const messageId = await log(
    clientId,
    verified,
    verified ? undefined : key ? 'bad signature' : 'no webhook signing key set',
  );
  if (!verified) {
    return { kind: 'bad_signature' };
  }

  const ctx: Ctx = {
    clientId,
    actor: { type: 'system' },
    requestId: request.requestId,
    log: request.log.child({ clientId, providerEventId: eventId }),
  };
  const receiptId = uuidv7();
  const fresh = await withClient(deps.db, clientId, (tx) =>
    insertReceipt(tx, {
      client_id: clientId,
      id: receiptId,
      provider_account_id: account.id,
      provider_event_id: eventId ?? `message:${messageId}`,
      inbound_message_id: messageId,
      inbound_received_at: receivedAt,
    }),
  );
  if (!fresh) {
    return { kind: 'duplicate' };
  }

  try {
    if (!providerTxnId) {
      throw new Error('the message names no transaction');
    }
    const nmi = nmiAccount(
      {
        providerAccountId: account.id,
        apiBaseUrl: account.api_base_url,
        credentialsSecretRef: account.credentials_secret_ref,
      },
      deps.env,
    );
    const records = await nmiQuery(deps.db, ctx, nmi, { providerTxnId });
    for (const record of records) {
      await withClient(deps.db, clientId, (tx) => syncRecord(tx, ctx, account.id, record));
    }
    await withClient(deps.db, clientId, (tx) => finishReceipt(tx, receiptId, null));
    return { kind: 'processed', records: records.length };
  } catch (error) {
    // NMI isn't asked to send it again: the sync reads this transaction within 5 minutes
    const message = error instanceof Error ? error.message : String(error);
    await withClient(deps.db, clientId, (tx) => finishReceipt(tx, receiptId, message));
    ctx.log.warn({ err: error }, 'NMI webhook not processed; the sync will catch up');
    return { kind: 'failed', error: message };
  }
}
