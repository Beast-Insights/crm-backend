import { describe, expect, it } from 'vitest';

import { fromPublicId, idIn, toPublicId } from './public-id.js';

const UUID = '01a25f13-04a1-7506-b962-66ff3e8c8e22';

describe('public ids', () => {
  it('round-trips', () => {
    const id = toPublicId('order', UUID);
    expect(id).toBe('ord_01a25f1304a17506b96266ff3e8c8e22');
    expect(fromPublicId('order', id)).toBe(UUID);
  });

  it('rejects the wrong prefix, a bare uuid and bad hex', () => {
    expect(fromPublicId('customer', toPublicId('order', UUID))).toBeNull();
    expect(idIn('order').safeParse(UUID).success).toBe(false);
    expect(idIn('order').safeParse('ord_xyz').success).toBe(false);
  });

  it('parses into the uuid', () => {
    expect(idIn('transaction').parse(toPublicId('transaction', UUID))).toBe(UUID);
  });
});
