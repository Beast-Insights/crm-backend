import { type Dispatcher, fetch, type Response } from 'undici';

import type { Ctx } from './context.js';
import type { Db } from './db.js';
import { logInboundMessage, logOutboundRequest } from './provider-log.js';
import { parseBody, redact } from './redact.js';

// The only way to call an outside service (NMI, VGS, Beast routing, email, …).
// 1. writes platform.outbound_requests and commits it BEFORE the call
// 2. sends the request
// 3. writes the answer (or the error) to platform.inbound_messages
// Adapters in src/adapters/* use this; nothing calls fetch directly.

export type ProviderRequest = {
  provider: string;
  operation: string;
  method: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE';
  url: string;
  headers?: Record<string, string>;
  // json: sent as application/json; form: sent as application/x-www-form-urlencoded (NMI)
  body?: { type: 'json'; data: unknown } | { type: 'form'; data: Record<string, string> };
  timeoutMs?: number;
  providerAccountId?: string;
  transactionId?: string;
  // e.g. the VGS outbound proxy, which reveals card aliases on the way to the provider
  dispatcher?: Dispatcher;
};

export type ProviderResponse = {
  outboundRequestId: string;
  status: number;
  headers: Record<string, string>;
  text: string;
  // the body as a JSON value (not redacted): parsed JSON, a form/query string as an object, else { _raw }
  data: unknown;
  latencyMs: number;
};

// The call may or may not have reached the provider. For a charge, the transaction
// becomes `unknown` and is settled by a status query, never by sending it again.
export class ProviderCallError extends Error {
  constructor(
    message: string,
    readonly outboundRequestId: string,
    options?: { cause?: unknown },
  ) {
    super(message, options);
    this.name = 'ProviderCallError';
  }
}

const DEFAULT_TIMEOUT_MS = 30_000;

export async function callProvider(
  db: Db,
  ctx: Ctx,
  request: ProviderRequest,
): Promise<ProviderResponse> {
  const headers: Record<string, string> = { ...request.headers };
  // fetch refuses user:password in a URL; send them as Basic auth instead (redacted in the log)
  const target = new URL(request.url);
  if (target.username || target.password) {
    const credentials = `${decodeURIComponent(target.username)}:${decodeURIComponent(target.password)}`;
    if (!Object.keys(headers).some((name) => name.toLowerCase() === 'authorization')) {
      headers.authorization = `Basic ${Buffer.from(credentials).toString('base64')}`;
    }
    target.username = '';
    target.password = '';
  }
  const url = target.toString();
  let payload: string | undefined;
  let loggedBody: unknown;
  if (request.body?.type === 'json') {
    headers['content-type'] ??= 'application/json';
    payload = JSON.stringify(request.body.data);
    loggedBody = request.body.data;
  } else if (request.body?.type === 'form') {
    headers['content-type'] ??= 'application/x-www-form-urlencoded';
    payload = new URLSearchParams(request.body.data).toString();
    loggedBody = request.body.data;
  }

  const outboundRequestId = await logOutboundRequest(db, {
    clientId: ctx.clientId,
    requestId: ctx.requestId,
    provider: request.provider,
    providerAccountId: request.providerAccountId,
    operation: request.operation,
    transactionId: request.transactionId,
    method: request.method,
    url,
    headers,
    body: loggedBody,
  });

  const common = {
    clientId: ctx.clientId,
    provider: request.provider,
    providerAccountId: request.providerAccountId,
    kind: 'api_response' as const,
    outboundRequestId,
    transactionId: request.transactionId,
  };
  const started = Date.now();

  let response: Response;
  let text: string;
  try {
    response = await fetch(url, {
      method: request.method,
      headers,
      body: payload,
      signal: AbortSignal.timeout(request.timeoutMs ?? DEFAULT_TIMEOUT_MS),
      dispatcher: request.dispatcher,
      // a provider's 3xx is an answer to log and hand back, never a request to repeat
      redirect: 'manual',
    });
    text = await response.text();
  } catch (error) {
    const message = error instanceof Error ? `${error.name}: ${error.message}` : String(error);
    await logInboundMessage(db, {
      ...common,
      latencyMs: Date.now() - started,
      error: message,
    }).catch((logError: unknown) => {
      ctx.log.error({ err: logError, outboundRequestId }, 'failed to log provider error');
    });
    throw new ProviderCallError(
      `${request.provider} ${request.operation} failed: ${message}`,
      outboundRequestId,
      {
        cause: error,
      },
    );
  }

  const latencyMs = Date.now() - started;
  const responseHeaders = Object.fromEntries(response.headers.entries());
  const data = parseBody(text, response.headers.get('content-type'));
  try {
    await logInboundMessage(db, {
      ...common,
      statusCode: response.status,
      headers: responseHeaders,
      body: data,
      latencyMs,
    });
  } catch (error) {
    // Never lose a provider's answer (it may be an approved charge): return it anyway and
    // keep a copy in the app log.
    ctx.log.error(
      { err: error, outboundRequestId, status: response.status, body: redact(data) },
      'failed to log provider response',
    );
  }

  return {
    outboundRequestId,
    status: response.status,
    headers: responseHeaders,
    text,
    data,
    latencyMs,
  };
}
