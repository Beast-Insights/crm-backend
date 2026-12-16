import { describe, expect, it } from 'vitest';

import { readCardDetails } from './vgs.js';

// A real sandbox answer from POST /cards (NMI's public test Visa), 14 Dec 2026
const SANDBOX_CARD = {
  data: {
    id: 'CRDkSEKyFhmPeKryazMMshRm2',
    type: 'cards',
    attributes: {
      exp_month: 12,
      exp_year: 28,
      pan_alias: 'tok_sandbox_52kWu7h37afoYZRagZh1re',
      bin: '411111',
      first8: '41111111',
      last4: '1111',
      card_fingerprint: '2kTtLt8gVQNo7VaGwRjP6XnLrrtHgQ18dcYMZMvSmDFX',
      card_brand: 'VISA',
      card_type: 'DEBIT',
      enriched_attributes: {
        card_properties: {
          card_segment_type: 'PERSONAL',
          prepaid_card: false,
          product_name: 'STANDARD',
          country_letter_code: 'PL',
          country_name: 'POLAND',
        },
        bank: { issuer_name: 'CONOTOXIA SP. Z O.O' },
      },
    },
  },
};

// the sandbox card without some of its attributes
function cardWithout(...keys: string[]): unknown {
  const attributes = Object.fromEntries(
    Object.entries(SANDBOX_CARD.data.attributes).filter(([key]) => !keys.includes(key)),
  );
  return { data: { ...SANDBOX_CARD.data, attributes } };
}

describe('readCardDetails', () => {
  it('reads every field of a real sandbox card, bank and country included', () => {
    expect(readCardDetails(SANDBOX_CARD, 'tok_fallback')).toEqual({
      cardId: 'CRDkSEKyFhmPeKryazMMshRm2',
      panAlias: 'tok_sandbox_52kWu7h37afoYZRagZh1re',
      bin: '41111111',
      last4: '1111',
      brand: 'visa',
      funding: 'debit',
      issuerName: 'CONOTOXIA SP. Z O.O',
      issuerCountry: 'PL',
      segment: 'personal',
      product: 'standard',
      fingerprint: '2kTtLt8gVQNo7VaGwRjP6XnLrrtHgQ18dcYMZMvSmDFX',
    });
  });

  it('leaves bank and country empty when VGS has no enrichment', () => {
    const card = readCardDetails(cardWithout('enriched_attributes'), 'tok_x');
    expect(card.issuerName).toBeNull();
    expect(card.issuerCountry).toBeNull();
    expect(card.segment).toBeNull();
    expect(card.product).toBeNull();
    expect(card.funding).toBe('debit');
    expect(card.brand).toBe('visa');
  });

  it('marks a prepaid card as prepaid, whatever its credit/debit type', () => {
    const props = SANDBOX_CARD.data.attributes.enriched_attributes.card_properties;
    const prepaid = {
      data: {
        ...SANDBOX_CARD.data,
        attributes: {
          ...SANDBOX_CARD.data.attributes,
          enriched_attributes: {
            ...SANDBOX_CARD.data.attributes.enriched_attributes,
            card_properties: { ...props, prepaid_card: true },
          },
        },
      },
    };
    expect(readCardDetails(prepaid, 'tok_x').funding).toBe('prepaid');
  });

  it('refuses an answer with no card, or no BIN / last 4', () => {
    expect(() => readCardDetails({}, 'tok_x')).toThrow('VGS returned no card');
    expect(() => readCardDetails(cardWithout('last4'), 'tok_x')).toThrow('no BIN, last 4 or brand');
  });
});
