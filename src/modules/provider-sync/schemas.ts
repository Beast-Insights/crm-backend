import { z } from 'zod';

import { idIn, idOut } from '../../platform/public-id.js';

// Settlement batches: NMI's batches, checked against our payments (docs/PAYMENTS.md).

export const ListSettlementBatchesQuery = z.strictObject({
  settled_from: z.iso.date().optional(),
  settled_to: z.iso.date().optional(),
  mid_id: idIn('mid').optional(),
  match_status: z.enum(['matched', 'mismatch']).optional(),
  limit: z.coerce.number().int().min(1).max(200).default(50),
});
export type ListSettlementBatchesQuery = z.infer<typeof ListSettlementBatchesQuery>;

export const SettlementBatchIdParams = z.strictObject({ id: idIn('settlement_batch') });

export const SettlementBatchResponse = z.object({
  object: z.literal('settlement_batch'),
  id: idOut('settlement_batch'),
  provider: z.literal('nmi'),
  batch_ref: z.string(),
  mid_id: idOut('mid').nullable(),
  processor_id: z.string().nullable(),
  settled_on: z.iso.date(),
  currency: z.string(),
  txn_count: z.number().int(),
  gross_amount: z.string(),
  refund_amount: z.string(),
  net_amount: z.string(),
  our_net_amount: z.string().nullable(),
  match_status: z.enum(['unchecked', 'matched', 'mismatch']),
  problems: z.array(z.string()),
  checked_at: z.iso.datetime().nullable(),
});
export type SettlementBatchResponse = z.infer<typeof SettlementBatchResponse>;

export const SettlementBatchListResponse = z.object({
  object: z.literal('list'),
  data: z.array(SettlementBatchResponse),
});

export const SettlementItemResponse = z.object({
  provider_txn_id: z.string(),
  type: z.enum(['sale', 'refund']),
  amount: z.string(),
  settled_at: z.iso.datetime(),
  transaction_id: idOut('transaction').nullable(),
  order_id: idOut('order').nullable(),
  match_status: z.enum(['matched', 'unmatched', 'mismatch', 'ignored']),
});

export const SettlementBatchDetailResponse = SettlementBatchResponse.extend({
  items: z.array(SettlementItemResponse),
});
export type SettlementBatchDetailResponse = z.infer<typeof SettlementBatchDetailResponse>;
