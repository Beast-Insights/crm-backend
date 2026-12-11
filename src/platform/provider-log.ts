import { type Db, withClient } from './db.js';
import { uuidv7 } from './ids.js';
import { redact, redactUrl } from './redact.js';

// Writers for platform.outbound_requests and platform.inbound_messages
// (SCHEMA-V4-CHANGES §8). Each write is its own transaction, so a log row survives
// even if the caller's work later rolls back. Values are redacted here; callers pass them as sent.

export type OutboundLog = {
  clientId: number;
  requestId?: string;
  provider: string;
  providerAccountId?: string;
  operation: string;
  transactionId?: string;
  method: string;
  url: string;
  headers?: Record<string, string>;
  body?: unknown;
};

export async function logOutboundRequest(db: Db, entry: OutboundLog): Promise<string> {
  const id = uuidv7();
  await withClient(db, entry.clientId, (tx) =>
    tx
      .insertInto('platform.outbound_requests')
      .values({
        client_id: entry.clientId,
        id,
        request_id: entry.requestId ?? null,
        provider_code: entry.provider,
        provider_account_id: entry.providerAccountId ?? null,
        operation: entry.operation,
        transaction_id: entry.transactionId ?? null,
        method: entry.method,
        url: redactUrl(entry.url),
        request_headers: entry.headers ? JSON.stringify(redact(entry.headers)) : null,
        request_body: entry.body === undefined ? null : JSON.stringify(redact(entry.body)),
      })
      .execute(),
  );
  return id;
}

export type InboundLog = {
  // null when the message arrived before we know whose it is (a webhook)
  clientId: number | null;
  provider: string;
  providerAccountId?: string;
  kind: 'api_response' | 'query_page' | 'webhook' | 'provider_post';
  providerEventId?: string;
  signatureVerified?: boolean;
  outboundRequestId?: string;
  transactionId?: string;
  statusCode?: number;
  headers?: Record<string, string>;
  remoteIp?: string;
  // a JSON value (see parseBody); redacted here
  body?: unknown;
  latencyMs?: number;
  error?: string;
  receivedAt?: Date; // default now
};

export async function logInboundMessage(db: Db, entry: InboundLog): Promise<string> {
  const id = uuidv7();
  const row = {
    client_id: entry.clientId,
    id,
    ...(entry.receivedAt ? { received_at: entry.receivedAt } : {}),
    provider_code: entry.provider,
    provider_account_id: entry.providerAccountId ?? null,
    kind: entry.kind,
    provider_event_id: entry.providerEventId ?? null,
    signature_verified: entry.signatureVerified ?? null,
    outbound_request_id: entry.outboundRequestId ?? null,
    transaction_id: entry.transactionId ?? null,
    status_code: entry.statusCode ?? null,
    headers: entry.headers ? JSON.stringify(redact(entry.headers)) : null,
    remote_ip: entry.remoteIp ?? null,
    body: entry.body === undefined ? null : JSON.stringify(redact(entry.body)),
    latency_ms: entry.latencyMs ?? null,
    error: entry.error ?? null,
  };
  if (entry.clientId === null) {
    // no RETURNING: app roles can't read a row without a client
    await db.insertInto('platform.inbound_messages').values(row).execute();
  } else {
    await withClient(db, entry.clientId, (tx) =>
      tx.insertInto('platform.inbound_messages').values(row).execute(),
    );
  }
  return id;
}
