import { readFileSync } from 'node:fs';
import { rootCertificates } from 'node:tls';

import { ProxyAgent } from 'undici';

import type { Config } from '../../platform/config.js';
import type { Ctx } from '../../platform/context.js';
import type { Db } from '../../platform/db.js';
import { AppError } from '../../platform/errors.js';
import { callProvider } from '../../platform/provider-http.js';
import { brandFromBin } from './card-brand.js';

// VGS: the card vault. Card numbers and CVVs reach us only as aliases (tok_…).
// - outbound proxy: requests sent through it have their aliases revealed on the way to the
//   provider (NMI, or VGS's own card API). Routes are set in the VGS dashboard (docs/VGS.md).
// - card API (CMP): card details (BIN, last 4, brand, fingerprint) for an alias.

export type CardDetails = {
  cardId: string;
  panAlias: string;
  bin: string;
  last4: string;
  brand: string;
  funding: string | null;
  issuerName: string | null;
  issuerCountry: string | null;
  // personal or commercial, and the card's product (standard, platinum, …)
  segment: string | null;
  product: string | null;
  fingerprint: string | null;
};

export type Vgs = {
  outbound: ProxyAgent;
  cardDetails: (
    db: Db,
    ctx: Ctx,
    card: { panAlias: string; expMonth: number; expYear: number },
  ) => Promise<CardDetails>;
};

function need(value: string | undefined, name: string): string {
  if (!value) {
    throw new AppError('VGS_NOT_CONFIGURED', 500, `${name} is not set`);
  }
  return value;
}

export function createVgs(config: Config): Vgs {
  const vault = need(config.VGS_VAULT_ID, 'VGS_VAULT_ID');
  const ca = [readFileSync(config.VGS_CA_PATH, 'utf8'), ...rootCertificates];
  const basic = Buffer.from(
    `${need(config.VGS_PROXY_USERNAME, 'VGS_PROXY_USERNAME')}:${need(config.VGS_PROXY_PASSWORD, 'VGS_PROXY_PASSWORD')}`,
  ).toString('base64');
  const outbound = new ProxyAgent({
    uri: `https://${vault}.${config.VGS_ENV}.verygoodproxy.com:8443`,
    token: `Basic ${basic}`,
    requestTls: { ca },
    proxyTls: { ca },
  });
  const cmpBase = config.VGS_ENV === 'live' ? 'https://vgsapi.com' : 'https://sandbox.vgsapi.com';

  // CMP tokens last 20 minutes; reuse one until 1 minute before it expires
  let token: { value: string; expiresAt: number } | undefined;
  async function cmpToken(db: Db, ctx: Ctx): Promise<string> {
    if (token && token.expiresAt > Date.now() + 60_000) {
      return token.value;
    }
    const response = await callProvider(db, ctx, {
      provider: 'vgs',
      operation: 'cmp_token',
      method: 'POST',
      url: 'https://auth.verygoodsecurity.com/auth/realms/vgs/protocol/openid-connect/token',
      body: {
        type: 'form',
        data: {
          client_id: need(config.VGS_CMP_CLIENT_ID, 'VGS_CMP_CLIENT_ID'),
          client_secret: need(config.VGS_CMP_CLIENT_SECRET, 'VGS_CMP_CLIENT_SECRET'),
          grant_type: 'client_credentials',
        },
      },
    });
    const data = response.data as { access_token?: string; expires_in?: number };
    if (response.status !== 200 || !data.access_token) {
      throw new AppError('VGS_AUTH_FAILED', 502, `VGS token request failed (${response.status})`);
    }
    token = { value: data.access_token, expiresAt: Date.now() + (data.expires_in ?? 1200) * 1000 };
    return token.value;
  }

  // Creates the card in VGS's card API from its alias. The request goes through the outbound
  // proxy, whose route reveals data.attributes.pan, so the card number never reaches us.
  // The same card again returns 303 with the existing card (duplicate check).
  async function cardDetails(
    db: Db,
    ctx: Ctx,
    card: { panAlias: string; expMonth: number; expYear: number },
  ): Promise<CardDetails> {
    const response = await callProvider(db, ctx, {
      provider: 'vgs',
      operation: 'card_details',
      method: 'POST',
      url: `${cmpBase}/cards`,
      headers: {
        authorization: `Bearer ${await cmpToken(db, ctx)}`,
        'content-type': 'application/vnd.api+json',
      },
      body: {
        type: 'json',
        data: {
          data: {
            attributes: {
              pan: card.panAlias,
              exp_month: card.expMonth,
              exp_year: card.expYear % 100,
            },
          },
        },
      },
      dispatcher: outbound,
    });
    if (response.status !== 201 && response.status !== 303) {
      throw new AppError('CARD_LOOKUP_FAILED', 502, `VGS card lookup failed (${response.status})`);
    }
    return readCardDetails(response.data, card.panAlias);
  }

  return { outbound, cardDetails };
}

// Reads a VGS card (POST/GET /cards answer). Bank and country sit in enriched_attributes
// (bank.issuer_name, card_properties.country_letter_code), seen in the sandbox on 14 Dec.
export function readCardDetails(data: unknown, panAlias: string): CardDetails {
  const body = (data ?? {}) as {
    data?: {
      id?: string;
      attributes?: Record<string, unknown> & {
        enriched_attributes?: {
          card_properties?: Record<string, unknown>;
          bank?: Record<string, unknown>;
        };
      };
    };
  };
  const attrs = body.data?.attributes;
  if (!attrs || !body.data?.id) {
    throw new AppError('CARD_LOOKUP_FAILED', 502, 'VGS returned no card');
  }
  const props = attrs.enriched_attributes?.card_properties ?? {};
  const bank = attrs.enriched_attributes?.bank ?? {};
  const text = (value: unknown): string | null =>
    typeof value === 'string' && value ? value : null;
  const bin = text(attrs.first8) ?? text(attrs.bin);
  const last4 = text(attrs.last4);
  // the BIN decides the brand when the vault's lookup has none (sandbox test cards)
  const brand =
    text(attrs.card_brand) ?? text(props.card_brand) ?? (bin ? brandFromBin(bin) : null);
  if (!bin || !last4 || !brand) {
    throw new AppError('CARD_LOOKUP_FAILED', 502, 'VGS returned no BIN, last 4 or brand');
  }
  return {
    cardId: body.data.id,
    panAlias: text(attrs.pan_alias) ?? panAlias,
    bin,
    last4,
    brand: brand.toLowerCase(),
    // a prepaid card is "prepaid", even when VGS also calls it debit or credit
    funding:
      props.prepaid_card === true
        ? 'prepaid'
        : ((text(attrs.card_type) ?? text(props.card_type))?.toLowerCase() ?? null),
    issuerName: text(bank.issuer_name),
    issuerCountry: text(props.country_letter_code),
    segment: text(props.card_segment_type)?.toLowerCase() ?? null,
    product: text(props.product_name)?.toLowerCase() ?? null,
    fingerprint: text(attrs.card_fingerprint),
  };
}
