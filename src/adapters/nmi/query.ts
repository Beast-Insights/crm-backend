import type { Ctx } from '../../platform/context.js';
import type { Db } from '../../platform/db.js';
import { callProvider, ProviderCallError } from '../../platform/provider-http.js';
import { type ChargeResult, mapNmiResponse } from './map-response.js';
import type { NmiAccount } from './nmi.js';

// NMI Query API (query.php): read only, never moves money. The status checker uses it to
// learn what happened to a payment whose answer we never got (docs/PAYMENTS.md).
// Sandbox findings (10 Dec):
// - a sale or refund is its own record, found by order_id = our transaction id
// - a void is NOT a record: it is a `void` action on the SALE's record. Find it by
//   transaction_id = the sale's NMI id. Sending a void, even a refused one, REWRITES the
//   sale record's order_id to the void's orderid (11 Dec, orders 100003/5/6): after a void,
//   a sale can't be found by its own id
// - a date range (start_date/end_date, UTC, YYYYMMDDhhmmss) returns every record with ANY
//   action dated in it, so a later void, refund or settlement brings the sale back.
//   date_search is ignored. Paging: result_limit + page_number (from 0)
// - nothing found is an empty <nm_response></nm_response>
// - action response_code: 100 approved, 2xx declined by the bank, 3xx NMI's own rules,
//   4xx processor errors

export type NmiAction = {
  type: string;
  amount: string;
  success: boolean;
  responseCode: string | null;
  responseText: string | null;
  date: string | null;
  batchId: string | null;
};

export type NmiRecord = {
  transactionId: string;
  orderId: string | null;
  condition: string | null;
  authCode: string | null;
  avsResponse: string | null;
  cvvResponse: string | null;
  processorId: string | null;
  currency: string | null;
  transactionType: string | null; // cc, ck
  ccNumber: string | null; // masked by NMI: 4xxxxxxxxxxx1111
  ccBin: string | null;
  actions: NmiAction[];
};

const ENTITIES: Record<string, string> = {
  amp: '&',
  lt: '<',
  gt: '>',
  quot: '"',
  apos: "'",
};

function decode(value: string): string {
  return value.replace(/&(amp|lt|gt|quot|apos);/g, (_m, name: string) => ENTITIES[name] ?? '');
}

// The text of a tag that holds no other tags, or null when missing or empty
function tag(xml: string, name: string): string | null {
  const match = new RegExp(`<${name}>([^<]*)</${name}>`).exec(xml);
  const value = match?.[1] === undefined ? '' : decode(match[1]).trim();
  return value === '' ? null : value;
}

function blocks(xml: string, name: string): string[] {
  return [...xml.matchAll(new RegExp(`<${name}>([\\s\\S]*?)</${name}>`, 'g'))].map(
    (m) => m[1] ?? '',
  );
}

// null: not an answer we can read (an error page, or NMI's <error_response>)
export function parseQueryXml(xml: string): NmiRecord[] | null {
  if (!xml.includes('<nm_response>') || xml.includes('<error_response>')) {
    return null;
  }
  const records: NmiRecord[] = [];
  for (const body of blocks(xml, 'transaction')) {
    const transactionId = tag(body, 'transaction_id');
    if (!transactionId) {
      return null;
    }
    records.push({
      transactionId,
      orderId: tag(body, 'order_id'),
      condition: tag(body, 'condition'),
      authCode: tag(body, 'authorization_code'),
      avsResponse: tag(body, 'avs_response'),
      cvvResponse: tag(body, 'csc_response'),
      processorId: tag(body, 'processor_id'),
      currency: tag(body, 'currency'),
      transactionType: tag(body, 'transaction_type'),
      ccNumber: tag(body, 'cc_number'),
      ccBin: tag(body, 'cc_bin'),
      actions: blocks(body, 'action').map((action) => ({
        type: tag(action, 'action_type') ?? '',
        amount: tag(action, 'amount') ?? '0',
        success: tag(action, 'success') === '1',
        responseCode: tag(action, 'response_code'),
        responseText: tag(action, 'response_text'),
        date: tag(action, 'date'),
        batchId: tag(action, 'batch_id'),
      })),
    });
  }
  return records;
}

// One action of a record as our usual result, through the same mapping as a live answer
export function resultFromAction(record: NmiRecord, action: NmiAction): ChargeResult {
  const code = action.responseCode ?? '';
  const isSale = action.type === 'sale';
  return mapNmiResponse({
    response: action.success ? '1' : code.startsWith('2') ? '2' : '3',
    responsetext: action.responseText ?? undefined,
    response_code: action.responseCode ?? undefined,
    transactionid: record.transactionId,
    authcode: isSale ? (record.authCode ?? undefined) : undefined,
    avsresponse: isSale ? (record.avsResponse ?? undefined) : undefined,
    cvvresponse: isSale ? (record.cvvResponse ?? undefined) : undefined,
  });
}

export type NmiLookup = { orderId: string } | { providerTxnId: string };

// Throws ProviderCallError when NMI can't be reached or its answer can't be read: the
// caller leaves the payment as it is and asks again later.
export async function nmiQuery(
  db: Db,
  ctx: Ctx,
  account: NmiAccount,
  lookup: NmiLookup,
  transactionId?: string,
): Promise<NmiRecord[]> {
  const filter: Record<string, string> =
    'orderId' in lookup ? { order_id: lookup.orderId } : { transaction_id: lookup.providerTxnId };
  const response = await callProvider(db, ctx, {
    provider: 'nmi',
    operation: 'query',
    method: 'POST',
    url: `${account.apiBaseUrl}/query.php`,
    body: { type: 'form', data: { security_key: account.securityKey, ...filter } },
    providerAccountId: account.providerAccountId,
    transactionId,
    timeoutMs: 30_000,
  });
  const records = response.status === 200 ? parseQueryXml(response.text) : null;
  if (!records) {
    throw new ProviderCallError(
      `NMI query: unreadable answer (HTTP ${String(response.status)})`,
      response.outboundRequestId,
    );
  }
  return records;
}

// NMI's date (YYYYMMDDhhmmss, UTC) as a Date; null when it doesn't look like one
export function parseNmiDate(value: string | null): Date | null {
  if (!/^\d{14}$/.test(value ?? '')) {
    return null;
  }
  const iso = (value ?? '').replace(
    /^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})$/,
    '$1-$2-$3T$4:$5:$6Z',
  );
  const date = new Date(iso);
  return Number.isNaN(date.getTime()) ? null : date;
}

export function formatNmiDate(date: Date): string {
  return date.toISOString().replace(/[-:T]/g, '').slice(0, 14);
}

// One page of records with any action dated in [from, until]. Throws ProviderCallError
// when NMI can't be reached or answers something unreadable.
export async function nmiQueryRange(
  db: Db,
  ctx: Ctx,
  account: NmiAccount,
  range: { from: Date; until: Date; page: number; pageSize: number },
): Promise<NmiRecord[]> {
  const response = await callProvider(db, ctx, {
    provider: 'nmi',
    operation: 'query_range',
    method: 'POST',
    url: `${account.apiBaseUrl}/query.php`,
    body: {
      type: 'form',
      data: {
        security_key: account.securityKey,
        start_date: formatNmiDate(range.from),
        end_date: formatNmiDate(range.until),
        result_limit: String(range.pageSize),
        page_number: String(range.page),
      },
    },
    providerAccountId: account.providerAccountId,
    timeoutMs: 60_000,
  });
  const records = response.status === 200 ? parseQueryXml(response.text) : null;
  if (!records) {
    throw new ProviderCallError(
      `NMI query: unreadable answer (HTTP ${String(response.status)})`,
      response.outboundRequestId,
    );
  }
  return records;
}
