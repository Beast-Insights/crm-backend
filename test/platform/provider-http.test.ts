import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';

import { afterAll, beforeAll, describe, expect, it } from 'vitest';

import type { Ctx } from '../../src/platform/context.js';
import type { Db } from '../../src/platform/db.js';
import { createLogger } from '../../src/platform/logger.js';
import { callProvider, ProviderCallError } from '../../src/platform/provider-http.js';
import { logInboundMessage } from '../../src/platform/provider-log.js';
import { CVV_ALIAS, REDACTED } from '../../src/platform/redact.js';
import { adminDb, appDb, createClient } from '../setup/factories.js';

// A fake provider that answers like NMI: text/html with a key=value&… body.
function startFakeProvider(): Promise<Server> {
  const server = createServer((req, res) => {
    let body = '';
    req.on('data', (chunk: Buffer) => (body += chunk.toString()));
    req.on('end', () => {
      if (req.url?.startsWith('/slow')) {
        setTimeout(() => res.end('late'), 2_000);
        return;
      }
      res.setHeader('content-type', 'text/html; charset=UTF-8');
      res.end('response=1&responsetext=SUCCESS&transactionid=11111&token=keep-me');
    });
  });
  return new Promise((resolve) =>
    server.listen(0, '127.0.0.1', () => {
      resolve(server);
    }),
  );
}

describe('callProvider', () => {
  let app: Db;
  let admin: Db;
  let server: Server;
  let baseUrl: string;
  let ctx: Ctx;

  beforeAll(async () => {
    app = appDb();
    admin = adminDb();
    server = await startFakeProvider();
    baseUrl = `http://127.0.0.1:${String((server.address() as AddressInfo).port)}`;
    ctx = {
      clientId: await createClient(admin),
      actor: { type: 'system' },
      requestId: 'req_test',
      log: createLogger('silent'),
    };
  });
  afterAll(async () => {
    server.close();
    await app.destroy();
    await admin.destroy();
  });

  it('logs the request before the call and the full answer after it', async () => {
    const url = baseUrl.replace('http://', 'http://user:pass@') + '/api/transact.php';
    const result = await callProvider(app, ctx, {
      provider: 'nmi',
      operation: 'sale',
      method: 'POST',
      url,
      body: {
        type: 'form',
        data: {
          security_key: 'secret-key',
          ccnumber: 'tok_pan_abc',
          cvv: 'tok_cvv_xyz',
          amount: '54.04',
        },
      },
    });

    // the caller gets the answer as sent, not redacted
    expect(result.status).toBe(200);
    expect(result.data).toMatchObject({ response: '1', transactionid: '11111', token: 'keep-me' });

    const outbound = await admin
      .selectFrom('platform.outbound_requests')
      .selectAll()
      .where('id', '=', result.outboundRequestId)
      .executeTakeFirstOrThrow();
    expect(outbound.url).not.toContain('pass');
    expect(outbound.request_headers).toMatchObject({ authorization: REDACTED });
    expect(outbound.request_body).toEqual({
      security_key: REDACTED,
      ccnumber: 'tok_pan_abc',
      cvv: CVV_ALIAS,
      amount: '54.04',
    });

    const inbound = await admin
      .selectFrom('platform.inbound_messages')
      .selectAll()
      .where('outbound_request_id', '=', result.outboundRequestId)
      .executeTakeFirstOrThrow();
    expect(inbound.kind).toBe('api_response');
    expect(inbound.status_code).toBe(200);
    expect(inbound.body).toMatchObject({ responsetext: 'SUCCESS', token: REDACTED });
    expect(inbound.headers).toHaveProperty('content-type');
    expect(inbound.latency_ms).toBeGreaterThanOrEqual(0);
  });

  it('logs a timeout as an answer with an error, and throws ProviderCallError', async () => {
    const call = callProvider(app, ctx, {
      provider: 'nmi',
      operation: 'sale',
      method: 'POST',
      url: `${baseUrl}/slow`,
      timeoutMs: 200,
    });
    await expect(call).rejects.toBeInstanceOf(ProviderCallError);
    const error = (await call.catch((e: unknown) => e)) as ProviderCallError;

    const inbound = await admin
      .selectFrom('platform.inbound_messages')
      .selectAll()
      .where('outbound_request_id', '=', error.outboundRequestId)
      .executeTakeFirstOrThrow();
    expect(inbound.status_code).toBeNull();
    expect(inbound.error).toMatch(/TimeoutError/);
  });
});

describe('logInboundMessage', () => {
  it('stores a webhook before its client is known, invisible to app roles', async () => {
    const app = appDb();
    const admin = adminDb();
    try {
      const id = await logInboundMessage(app, {
        clientId: null,
        provider: 'nmi',
        kind: 'webhook',
        providerEventId: 'evt_1',
        signatureVerified: false,
        headers: { 'webhook-signature': 't=1,s=abc', cookie: 'session' },
        remoteIp: '203.0.113.9',
        body: { event_type: 'transaction.sale.success' },
      });
      const visibleToApp = await app
        .selectFrom('platform.inbound_messages')
        .select('id')
        .where('id', '=', id)
        .execute();
      expect(visibleToApp).toHaveLength(0);
      const row = await admin
        .selectFrom('platform.inbound_messages')
        .selectAll()
        .where('id', '=', id)
        .executeTakeFirstOrThrow();
      expect(row.signature_verified).toBe(false);
      expect(row.headers).toEqual({ 'webhook-signature': 't=1,s=abc', cookie: REDACTED });
    } finally {
      await app.destroy();
      await admin.destroy();
    }
  });
});
