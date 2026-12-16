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
// What the fake answers: an NMI key=value body, DROP (NMI did it, but the answer was lost:
// the dangerous case), GARBAGE (did it; an answer we can't read) or NEVER_ARRIVED (the
// connection broke before NMI got it: nothing done).
export const DROP = Symbol('drop');
export const GARBAGE = Symbol('garbage');
export const NEVER_ARRIVED = Symbol('never-arrived');
export type NmiAnswer = string | typeof DROP | typeof GARBAGE | typeof NEVER_ARRIVED;

// What the fake NMI holds, as its Query API reports it (only the fields we read)
export type FakeRecord = {
  transaction_id: string;
  order_id: string;
  condition: string;
  authorization_code: string;
  avs_response: string;
  csc_response: string;
  processor_id: string;
  currency: string;
  cc_number: string;
  actions: {
    action_type: string;
    amount: string;
    success: '0' | '1';
    response_code: string;
    response_text: string;
    date: string; // UTC, YYYYMMDDhhmmss
    batch_id: string;
  }[];
};

// NMI's date format, UTC
export const nmiDate = (date: Date = new Date()) =>
  date.toISOString().replace(/[-:T]/g, '').slice(0, 14);

export type FakeNmi = {
  url: string;
  // transact.php calls (money); query.php calls are in `queries`
  calls: NmiCall[];
  queries: NmiCall[];
  records: FakeRecord[];
  // decides each answer; reset() restores the default
  answer: (call: NmiCall) => NmiAnswer;
  // null: answer queries from `records`; otherwise this raw body (e.g. an error page)
  queryAnswer: string | null;
  // runs before a query is answered (e.g. a late live answer landing meanwhile)
  beforeQuery: (() => Promise<void>) | null;
  reset: () => void;
  close: () => Promise<void>;
};

let nextNmiId = 50_000_000;

// The sandbox's behaviour: a sale is approved unless the amount is under $1.00 (declined);
// a refund gets its own id; a void answers with the SALE's id, as NMI does.
export function defaultNmiAnswer(call: NmiCall): string {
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

// What NMI keeps after a transact.php call: a sale or refund is a record of its own; a void
// is an action on the sale's record, and sending one (even refused) rewrites the sale
// record's order_id to the void's (sandbox findings, docs/PAYMENTS.md).
function keep(records: FakeRecord[], call: NmiCall, outcome: string) {
  const answer = Object.fromEntries(new URLSearchParams(outcome.replaceAll(' ', '%20')));
  const success = answer.response === '1' ? '1' : '0';
  const action = {
    action_type: call.type ?? '',
    amount: call.type === 'refund' ? `-${call.amount ?? '0'}` : (call.amount ?? ''),
    success,
    response_code: answer.response_code ?? '',
    response_text: answer.responsetext ?? '',
    date: nmiDate(),
    batch_id: '0',
  } as const;
  if (call.type === 'void') {
    const sale = records.find((r) => r.transaction_id === call.transactionid);
    if (sale) {
      sale.order_id = call.orderid ?? sale.order_id;
      sale.actions.push({ ...action, amount: sale.actions[0]?.amount ?? '' });
      if (success === '1') {
        sale.condition = 'canceled';
      }
    }
    return;
  }
  records.push({
    transaction_id: answer.transactionid ?? '',
    order_id: call.orderid ?? '',
    condition: success === '1' ? 'pendingsettlement' : 'failed',
    authorization_code: answer.authcode ?? '',
    avs_response: answer.avsresponse ?? '',
    csc_response: answer.cvvresponse ?? '',
    // a refund is on its sale's processor, as on the real sandbox (12 Dec)
    processor_id:
      call.processor_id ??
      records.find((r) => r.transaction_id === call.transactionid)?.processor_id ??
      '',
    currency: call.currency ?? 'USD',
    cc_number: '4xxxxxxxxxxx1111',
    actions: [action],
  });
}

// NMI closing a batch (documented, not yet seen on a real batch: the sandbox account can't
// settle): every record still pending settlement gets a `settle` action with the batch id,
// for the record's own amount (a refund negative), and becomes `complete`.
export function settleBatch(
  nmi: Pick<FakeNmi, 'records'>,
  batchId: string,
  options: { at?: Date; only?: string[]; amount?: (record: FakeRecord) => string } = {},
): FakeRecord[] {
  const settled = nmi.records.filter(
    (r) =>
      r.condition === 'pendingsettlement' &&
      (!options.only || options.only.includes(r.transaction_id)),
  );
  for (const record of settled) {
    record.actions.push({
      action_type: 'settle',
      amount: options.amount?.(record) ?? record.actions[0]?.amount ?? '0.00',
      success: '1',
      response_code: '100',
      response_text: '',
      date: nmiDate(options.at),
      batch_id: batchId,
    });
    record.condition = 'complete';
  }
  return settled;
}

const xml = (value: string) =>
  value.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

// By order_id, by transaction_id, or (as NMI does) every record with ANY action dated in
// start_date..end_date, a page at a time (result_limit, page_number from 0)
function queryXml(records: FakeRecord[], query: NmiCall): string {
  let found: FakeRecord[];
  if (query.start_date) {
    const from = query.start_date;
    const until = query.end_date ?? '99999999999999';
    const size = Number(query.result_limit ?? '1000');
    const page = Number(query.page_number ?? '0');
    found = records
      .filter((r) => r.actions.some((a) => a.date >= from && a.date <= until))
      .slice(page * size, (page + 1) * size);
  } else {
    found = records.filter((r) =>
      query.order_id ? r.order_id === query.order_id : r.transaction_id === query.transaction_id,
    );
  }
  const body = found
    .map((r) => {
      const { actions, ...fields } = r;
      const tags = Object.entries(fields).map(([k, v]) => `<${k}>${xml(v)}</${k}>`);
      const acts = actions.map(
        (a) =>
          `<action>${Object.entries(a)
            .map(([k, v]) => `<${k}>${xml(v)}</${k}>`)
            .join('')}</action>`,
      );
      return `<transaction><transaction_type>cc</transaction_type>${tags.join('')}${acts.join('')}</transaction>`;
    })
    .join('');
  return `<?xml version="1.0" encoding="UTF-8"?>\n<nm_response>${body}</nm_response>`;
}

export async function startFakeNmi(): Promise<FakeNmi> {
  const fake = {
    calls: [] as NmiCall[],
    queries: [] as NmiCall[],
    records: [] as FakeRecord[],
    answer: defaultNmiAnswer as (call: NmiCall) => NmiAnswer,
    queryAnswer: null as string | null,
    beforeQuery: null as (() => Promise<void>) | null,
  };
  const server: Server = createServer((req, res) => {
    let body = '';
    req.on('data', (chunk: Buffer) => (body += chunk.toString()));
    req.on('end', () => {
      const call = Object.fromEntries(new URLSearchParams(body));
      if (req.url?.endsWith('/query.php')) {
        fake.queries.push(call);
        void (fake.beforeQuery?.() ?? Promise.resolve()).then(() => {
          res.setHeader('content-type', 'text/xml;charset=utf-8');
          res.end(fake.queryAnswer ?? queryXml(fake.records, call));
        });
        return;
      }
      fake.calls.push(call);
      const answer = fake.answer(call);
      if (answer === NEVER_ARRIVED) {
        req.socket.destroy();
        return;
      }
      // NMI did it, whatever happens to the answer on the way back
      keep(fake.records, call, typeof answer === 'string' ? answer : defaultNmiAnswer(call));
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
      fake.queries.length = 0;
      fake.answer = defaultNmiAnswer;
      fake.queryAnswer = null;
      fake.beforeQuery = null;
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
        segment: 'personal',
        product: 'standard',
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
  upsellOfferId: string; // $19.99, the campaign's upsell
  ids: { campaign: string; product: string; upsellProduct: string; mids: string[] }; // internal
};

const ALL_SCOPES = [
  'catalog:read',
  'customers:read',
  'orders:read',
  'orders:write',
  'refunds:write',
  'settlements:read',
  'subscriptions:read',
  'subscriptions:write',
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
    upsellProduct: uuidv7(),
    upsellOffer: uuidv7(),
    upsellCycle: uuidv7(),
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
    await tx
      .insertInto('catalog.products')
      .values({
        client_id: clientId,
        id: ids.upsellProduct,
        product_no: 2,
        sku: 'TEST-UP',
        name: 'Test night cream',
        default_price_amount: 1999,
        currency: 'USD',
      })
      .execute();
    await tx
      .insertInto('catalog.offers')
      .values({
        client_id: clientId,
        id: ids.upsellOffer,
        name: 'Night cream add-on',
        offer_kind: 'one_time',
      })
      .execute();
    await tx
      .insertInto('catalog.offer_cycles')
      .values({
        client_id: clientId,
        id: ids.upsellCycle,
        offer_id: ids.upsellOffer,
        cycle_no: 0,
        product_id: ids.upsellProduct,
        price_amount: 1999,
        currency: 'USD',
      })
      .execute();
    await tx
      .insertInto('catalog.campaign_offers')
      .values({
        client_id: clientId,
        id: uuidv7(),
        campaign_id: ids.campaign,
        offer_id: ids.upsellOffer,
        role: 'upsell',
        position: 1,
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
    upsellOfferId: toPublicId('offer', ids.upsellOffer),
    ids: {
      campaign: ids.campaign,
      product: ids.product,
      upsellProduct: ids.upsellProduct,
      mids: [ids.midA, ids.midB],
    },
  };
}

export type TestCycle = {
  price: number; // cents
  daysToNext?: number | null;
  repeating?: boolean;
  trial?: boolean;
};

// A campaign of the test client whose main offer bills in cycles (cycle 0 = the first
// order), on the same MIDs. Returns the public campaign and offer ids.
export async function addRecurringCampaign(
  admin: Db,
  client: PaymentsClient,
  cycles: TestCycle[],
  offerKind: 'trial_then_recurring' | 'recurring' | 'prepaid' | 'one_time' = 'recurring',
) {
  const campaignId = uuidv7();
  const offerId = uuidv7();
  await admin.transaction().execute(async (tx) => {
    const { next } = await tx
      .selectFrom('catalog.campaigns')
      .select((eb) => eb.fn.coalesce(eb.fn.max('campaign_no'), eb.val(0)).as('next'))
      .where('client_id', '=', client.clientId)
      .executeTakeFirstOrThrow();
    await tx
      .insertInto('catalog.offers')
      .values({
        client_id: client.clientId,
        id: offerId,
        name: 'Serum club',
        offer_kind: offerKind,
      })
      .execute();
    for (const [cycleNo, c] of cycles.entries()) {
      await tx
        .insertInto('catalog.offer_cycles')
        .values({
          client_id: client.clientId,
          id: uuidv7(),
          offer_id: offerId,
          cycle_no: cycleNo,
          product_id: client.ids.product,
          price_amount: c.price,
          currency: 'USD',
          days_to_next: c.daysToNext ?? null,
          is_repeating: c.repeating ?? false,
          is_trial: c.trial ?? false,
        })
        .execute();
    }
    await tx
      .insertInto('catalog.campaigns')
      .values({
        client_id: client.clientId,
        id: campaignId,
        campaign_no: next + 1,
        name: 'Club',
        currency: 'USD',
      })
      .execute();
    await tx
      .insertInto('catalog.campaign_offers')
      .values({
        client_id: client.clientId,
        id: uuidv7(),
        campaign_id: campaignId,
        offer_id: offerId,
        role: 'main',
        position: 0,
      })
      .execute();
    for (const mid of client.ids.mids) {
      await tx
        .insertInto('catalog.campaign_mids')
        .values({ client_id: client.clientId, id: uuidv7(), campaign_id: campaignId, mid_id: mid })
        .execute();
    }
  });
  return { campaignId: toPublicId('campaign', campaignId), offerId: toPublicId('offer', offerId) };
}
