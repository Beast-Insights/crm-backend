import { describe, expect, it } from 'vitest';

import { brandFromBin } from './card-brand.js';

describe('brandFromBin', () => {
  it.each([
    ['41111111', 'visa'],
    ['54311111', 'mastercard'],
    ['222100', 'mastercard'],
    ['272099', 'mastercard'],
    ['371449', 'amex'],
    ['601100', 'discover'],
    ['644000', 'discover'],
    ['353011', 'jcb'],
    ['305693', 'diners'],
    ['620000', 'unionpay'],
  ])('%s is %s', (bin, brand) => {
    expect(brandFromBin(bin)).toBe(brand);
  });

  it('returns null for an unknown range or a malformed BIN', () => {
    expect(brandFromBin('99999999')).toBeNull();
    expect(brandFromBin('4111')).toBeNull();
    expect(brandFromBin('tok_abc')).toBeNull();
  });
});
