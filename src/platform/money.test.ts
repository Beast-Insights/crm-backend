import { describe, expect, it } from 'vitest';

import { fromMinorUnits, toMinorUnits } from './money.js';

describe('money', () => {
  it('converts decimal strings to cents and back', () => {
    expect(toMinorUnits('54.04', 'USD')).toBe(5404);
    expect(toMinorUnits('54.4', 'USD')).toBe(5440);
    expect(toMinorUnits('54', 'USD')).toBe(5400);
    expect(fromMinorUnits(5404, 'USD')).toBe('54.04');
    expect(fromMinorUnits(5, 'USD')).toBe('0.05');
  });

  it('rejects amounts with too many decimals or bad input', () => {
    expect(() => toMinorUnits('54.041', 'USD')).toThrow(/valid/);
    expect(() => toMinorUnits('-1', 'USD')).toThrow(/valid/);
    expect(() => toMinorUnits('1e3', 'USD')).toThrow(/valid/);
  });
});
