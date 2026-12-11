import { z } from 'zod';

// The API shows ids with a prefix naming the object (docs/API-DESIGN.md): ord_<32 hex>.
// Inside the app and the database they are plain UUIDs. Convert only at the API edge.
export const ID_PREFIX = {
  customer: 'cus',
  address: 'addr',
  payment_method: 'pm',
  order: 'ord',
  order_item: 'oi',
  transaction: 'txn',
  subscription: 'sub',
  campaign: 'cmp',
  offer: 'off',
  product: 'prd',
  affiliate: 'aff',
  note: 'note',
  event: 'evt',
  user: 'usr',
  api_key: 'key',
  mid: 'mid',
  settlement_batch: 'stb',
} as const;
export type IdKind = keyof typeof ID_PREFIX;

const HEX32 = /^[0-9a-f]{32}$/;

export function toPublicId(kind: IdKind, uuid: string): string {
  return `${ID_PREFIX[kind]}_${uuid.replace(/-/g, '')}`;
}

export function fromPublicId(kind: IdKind, value: string): string | null {
  const prefix = `${ID_PREFIX[kind]}_`;
  if (!value.startsWith(prefix)) {
    return null;
  }
  const hex = value.slice(prefix.length).toLowerCase();
  if (!HEX32.test(hex)) {
    return null;
  }
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

const pattern = (kind: IdKind) => new RegExp(`^${ID_PREFIX[kind]}_[0-9a-f]{32}$`);

// Request field or path param: takes "ord_…", hands the service the UUID.
export const idIn = (kind: IdKind) =>
  z
    .string()
    .regex(pattern(kind), `An id starting with ${ID_PREFIX[kind]}_`)
    .transform((value) => fromPublicId(kind, value) ?? '');

// Response field
export const idOut = (kind: IdKind) => z.string().regex(pattern(kind));
