import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';

import { ProxyAgent } from 'undici';

import type { CardDetails, Vgs } from '../../src/adapters/vgs/vgs.js';
import type { Db } from '../../src/platform/db.js';
import { uuidv7 } from '../../src/platform/ids.js';
import { toPublicId } from '../../src/platform/public-id.js';
import { createApiKey, createClient } from './factories.js';

// Test doubles for the money path. No network: NMI is a local fake server, and VGS is
// replaced by fixed card details plus a plain connection (the real one reveals aliases).

export type NmiCall = Record<string, string>;
// What the fake answers: an NMI key=value body, DROP (connection cut: no answer) or
// GARBAGE (an answer we can't read).
export const DROP = Symbol('drop');
export const GARBAGE = Symbol('garbage');
export type NmiAnswer = string | typeof DROP | typeof GARBAGE;

export type FakeNmi = {
  url: string;
  calls: NmiCall[];
  // decides each answer; reset() restores the default
  answer: (call: NmiCall) => NmiAnswer;
  reset: () => void;
  close: () => Promise<void>;
};

let nextNmiId = 50_000_000;

// The sandbox's behaviour: a sale is approved unless the amount is under $1.00 (declined);
// a refund gets its own id; a void answers with the SALE's id, as NMI does.
export function defaultNmiAnswer(call: NmiCall): NmiAnswer {
  nextNmiId += 1;
  if (call.type === 'sale') {
    return Number(call.amount) < 1
      ? `response=2&responsetext=DECLINE&response_code=200&transactionid=${String(nextNmiId)}&orderid=${call.orderid ?? ''}`
      : `response=1&responsetext=SUCCESS&authcode=123456&avsresponse=N&cvvresponse=${call.cvv ? 'M' : ''}&response_code=100&transactionid=${String(nextNmiId)}&orderid=${call.orderid ?? ''}`;
  }
  if (call.type === 'refund') {
    return `response=1&responsetext=SUCCESS&response_code=100&transactionid=${String(nextNmiId)}&orderid=${call.orderid ?? ''}`;
  }
  return `response=1&responsetext=Transaction Void Successful&authcode=123456&response_code=100&transactionid=${call.transactionid ?? ''}&orderid=${call.orderid ?? ''}`;
}

export async function startFakeNmi(): Promise<FakeNmi> {
  const fake = {
    calls: [] as NmiCall[],
    answer: defaultNmiAnswer,
  };
  const server: Server = createServer((req, res) => {
    let body = '';
    req.on('data', (chunk: Buffer) => (body += chunk.toString()));
    req.on('end', () => {
      const call = Object.fromEntries(new URLSearchParams(body));
      fake.calls.push(call);
      const answer = fake.answer(call);
      if (answer === DROP) {
        req.socket.destroy();
        return;
      }
      // NMI answers text/html, unencoded spaces and all
      res.setHeader('content-type', 'text/html; charset=UTF-8');
      res.end(answer === GARBAGE ? '<html>502 Bad Gateway</html>' : answer);
    });
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address() as AddressInfo;
  return Object.assign(fake, {
    url: `http://127.0.0.1:${String(port)}/api`,
    reset: () => {
      fake.calls.length = 0;
      fake.answer = defaultNmiAnswer;
    },
    close: () =>
      new Promise<void>((resolve) => {
        server.closeAllConnections();
        server.close(() => {
          resolve();
        });
      }),
  });
}

// proxyUrl: where the "VGS outbound proxy" is. Pass the fake NMI's url: it then gets each
// request as a proxy would (aliases unchanged; the real proxy reveals them).
export function fakeVgs(proxyUrl: string): Vgs & { lookups: string[] } {
  const lookups: string[] = [];
  return {
    lookups,
    // proxyTunnel off: plain proxy requests (no CONNECT), which the fake server answers
    outbound: new ProxyAgent({ uri: new URL(proxyUrl).origin, proxyTunnel: false }),
    cardDetails: (_db, _ctx, card) => {
      lookups.push(card.panAlias);
      const details: CardDetails = {
        cardId: `CRD${card.panAlias.slice(-8)}`,
        panAlias: card.panAlias,
        bin: '41111111',
        last4: '1111',
        brand: 'visa',
        funding: 'credit',
        issuerName: 'TEST BANK',
        issuerCountry: 'US',
        fingerprint: `fp_${card.panAlias}`,
      };
      return Promise.resolve(details);
    },
  };
}

export const NMI_KEY_ENV = 'TEST_NMI_SECURITY_KEY';

export type PaymentsClient = {
  clientId: number;
  key: string;
  campaignId: string; // public ids, as the API takes them
  offerId: string;
};

const ALL_SCOPES = [
  'catalog:read',
  'customers:read',
  'orders:read',
  'orders:write',
  'refunds:write',
];

// A client with an NMI account (pointing at the fake), MIDs A and B, and one $49.99 offer.
export async function seedPaymentsClient(admin: Db, nmiUrl: string): Promise<PaymentsClient> {
  process.env[NMI_KEY_ENV] = 'test-security-key';
  const clientId = await createClient(admin);
  const key = await createApiKey(admin, clientId, ALL_SCOPES);
  const ids = {
    account: uuidv7(),
    midA: uuidv7(),
    midB: uuidv7(),
    product: uuidv7(),
    offer: uuidv7(),
    cycle: uuidv7(),
    campaign: uuidv7(),
  };
  await admin.transaction().execute(async (tx) => {
    await tx
      .insertInto('merchant.provider_accounts')
      .values({
        client_id: clientId,
        id: ids.account,
        provider_code: 'nmi',
        connector_type: 'payment_processor',
        name: 'Fake NMI',
        environment: 'test',
        api_base_url: nmiUrl,
        credentials_secret_ref: `env:${NMI_KEY_ENV}`,
      })
      .execute();
    for (const [id, no, ref] of [
      [ids.midA, 1, 'ccprocessora'],
      [ids.midB, 2, 'ccprocessorb'],
    ] as const) {
      await tx
        .insertInto('merchant.mids')
        .values({
          client_id: clientId,
          id,
          provider_account_id: ids.account,
          gateway_no: no,
          external_ref: ref,
          name: `MID ${ref}`,
          descriptor: 'TEST*SHOP',
          settlement_currency: 'USD',
          presentment_currencies: ['USD'],
          accepted_card_brands: ['visa', 'mastercard'],
        })
        .execute();
    }
    await tx
      .insertInto('catalog.products')
      .values({
        client_id: clientId,
        id: ids.product,
        product_no: 1,
        sku: 'TEST-1',
        name: 'Test serum',
        default_price_amount: 4999,
        currency: 'USD',
      })
      .execute();
    await tx
      .insertInto('catalog.offers')
      .values({ client_id: clientId, id: ids.offer, name: 'Test serum', offer_kind: 'one_time' })
      .execute();
    await tx
      .insertInto('catalog.offer_cycles')
      .values({
        client_id: clientId,
        id: ids.cycle,
        offer_id: ids.offer,
        cycle_no: 0,
        product_id: ids.product,
        price_amount: 4999,
        currency: 'USD',
      })
      .execute();
    await tx
      .insertInto('catalog.campaigns')
      .values({
        client_id: clientId,
        id: ids.campaign,
        campaign_no: 1,
        name: 'Test',
        currency: 'USD',
      })
      .execute();
    await tx
      .insertInto('catalog.campaign_offers')
      .values({
        client_id: clientId,
        id: uuidv7(),
        campaign_id: ids.campaign,
        offer_id: ids.offer,
        role: 'main',
        position: 0,
      })
      .execute();
    for (const mid of [ids.midA, ids.midB]) {
      await tx
        .insertInto('catalog.campaign_mids')
        .values({ client_id: clientId, id: uuidv7(), campaign_id: ids.campaign, mid_id: mid })
        .execute();
    }
  });
  return {
    clientId,
    key,
    campaignId: toPublicId('campaign', ids.campaign),
    offerId: toPublicId('offer', ids.offer),
  };
}
