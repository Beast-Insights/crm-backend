import { z } from 'zod';

import { idIn, idOut } from '../../platform/public-id.js';

// Card fields reach us only as VGS aliases (the card host swaps them). Anything else is
// rejected: it means a raw card got past VGS (ADR 0003). The request log stores the
// rejected value as [REJECTED_RAW_CARD].
const alias = z
  .string()
  .regex(
    /^tok_[A-Za-z0-9_]+$/,
    'Send cards through the card host; only VGS aliases are accepted here',
  );

const Money = z.string().regex(/^\d+(\.\d{1,4})?$/, 'An amount like "54.04"');

const Address = z.strictObject({
  line1: z.string().trim().min(1).max(200),
  line2: z.string().trim().max(200).optional(),
  city: z.string().trim().min(1).max(100),
  region: z.string().trim().max(100).optional(),
  postal_code: z.string().trim().min(1).max(20),
  country: z.string().regex(/^[A-Z]{2}$/, 'ISO 3166 two-letter code'),
});

export const CreateOrderBody = z.strictObject({
  campaign_id: idIn('campaign'),
  client_order_ref: z.string().trim().max(100).optional(),
  currency: z.string().regex(/^[A-Z]{3}$/),
  items: z
    .array(
      z.strictObject({
        offer_id: idIn('offer'),
        quantity: z.number().int().min(1).max(10).default(1),
      }),
    )
    .length(1),
  customer: z.strictObject({
    email: z.email().max(254),
    first_name: z.string().trim().min(1).max(100),
    last_name: z.string().trim().min(1).max(100),
    phone: z.string().trim().max(30).optional(),
  }),
  billing_address: Address,
  payment: z.strictObject({
    type: z.literal('card'),
    card: z.strictObject({
      number: alias,
      exp_month: z.number().int().min(1).max(12),
      exp_year: z.number().int().min(2024).max(2100),
      cvv: alias.optional(),
    }),
  }),
  context: z
    .strictObject({
      ip: z.union([z.ipv4(), z.ipv6()]).optional(),
      user_agent: z.string().max(1000).optional(),
      landing_url: z.string().max(2000).optional(),
    })
    .optional(),
  attribution: z
    .strictObject({
      affiliate_ref: z.string().max(100).optional(),
      sub_id: z.string().max(200).optional(),
      click_id: z.string().max(200).optional(),
    })
    .optional(),
});
export type CreateOrderBody = z.infer<typeof CreateOrderBody>;

// POST /v1/orders/{id}/upsells: an upsell offer of the order's campaign, on the saved card
export const AddUpsellBody = z.strictObject({
  offer_id: idIn('offer'),
  quantity: z.number().int().min(1).max(10).default(1),
});
export type AddUpsellBody = z.infer<typeof AddUpsellBody>;

export const ListOrdersQuery = z.strictObject({
  customer_id: idIn('customer').optional(),
  status: z
    .enum(['pending', 'approved', 'declined', 'partially_refunded', 'refunded', 'voided', 'failed'])
    .optional(),
  // order number or customer email
  q: z.string().trim().min(1).max(200).optional(),
  limit: z.coerce.number().int().min(1).max(200).default(50),
});
export type ListOrdersQuery = z.infer<typeof ListOrdersQuery>;

export const OrderIdParams = z.strictObject({ id: idIn('order') });
export const TransactionIdParams = z.strictObject({ id: idIn('transaction') });

export const RefundBody = z.strictObject({
  // default: everything not refunded yet
  amount: Money.optional(),
  reason_code: z.string().regex(/^[a-z][a-z0-9_]*$/),
  note: z.string().trim().max(2000).optional(),
});
export type RefundBody = z.infer<typeof RefundBody>;

export const VoidBody = z.strictObject({
  reason_code: z.string().regex(/^[a-z][a-z0-9_]*$/),
  note: z.string().trim().max(2000).optional(),
});
export type VoidBody = z.infer<typeof VoidBody>;

const TRANSACTION_STATUSES = [
  'pending',
  'requires_action',
  'processing',
  'unknown',
  'approved',
  'declined',
  'failed',
  'cancelled',
] as const;

export const TransactionResponse = z.object({
  object: z.literal('transaction'),
  id: idOut('transaction'),
  type: z.enum(['sale', 'refund', 'void']),
  status: z.enum(TRANSACTION_STATUSES),
  amount: z.string(),
  currency: z.string(),
  attempt_no: z.number().int(),
  retry_kind: z.string().nullable(),
  parent_transaction_id: idOut('transaction').nullable(),
  // set on a correction: NMI's result for a payment we recorded wrongly (that one keeps its status)
  corrects: idOut('transaction').nullable(),
  decline_code: z.string().nullable(),
  customer_message: z.string().nullable(),
  response_text: z.string().nullable(),
  auth_code: z.string().nullable(),
  avs: z.string().nullable(),
  cvv: z.string().nullable(),
  cvv_sent: z.boolean(),
  descriptor: z.string().nullable(),
  // sales only: what can still be refunded
  refundable_amount: z.string().nullable(),
  reason_code: z.string().nullable(),
  created_at: z.iso.datetime(),
});
export type TransactionResponse = z.infer<typeof TransactionResponse>;

const ORDER_STATUSES = [
  'pending',
  'approved',
  'declined',
  'partially_refunded',
  'refunded',
  'voided',
  'cancelled',
  'rejected',
  'failed',
] as const;

export const OrderCustomer = z.object({
  id: idOut('customer'),
  customer_no: z.string(),
  email: z.string(),
  first_name: z.string().nullable(),
  last_name: z.string().nullable(),
});

export const OrderPaymentMethod = z.object({
  id: idOut('payment_method'),
  display_label: z.string(),
  brand: z.string(),
  last4: z.string(),
  exp_month: z.number().int(),
  exp_year: z.number().int(),
});

export const OrderSummaryResponse = z.object({
  object: z.literal('order'),
  id: idOut('order'),
  order_no: z.number().int(),
  client_order_ref: z.string().nullable(),
  status: z.enum(ORDER_STATUSES),
  currency: z.string(),
  total_amount: z.string(),
  customer: OrderCustomer,
  payment_method: OrderPaymentMethod.nullable(),
  placed_at: z.iso.datetime(),
});
export type OrderSummaryResponse = z.infer<typeof OrderSummaryResponse>;

export const OrderResponse = OrderSummaryResponse.extend({
  campaign_id: idOut('campaign'),
  subtotal_amount: z.string(),
  shipping_amount: z.string(),
  tax_amount: z.string(),
  billing_address: z.record(z.string(), z.string().nullable()).nullable(),
  items: z.array(
    z.object({
      id: idOut('order_item'),
      offer_id: idOut('offer'),
      product_name: z.string(),
      role: z.enum(['main', 'upsell']),
      status: z.string(),
      quantity: z.number().int(),
      total_amount: z.string(),
    }),
  ),
  transactions: z.array(TransactionResponse),
  can_retry: z.boolean(),
  needs_new_card: z.boolean(),
});
export type OrderResponse = z.infer<typeof OrderResponse>;

export const OrderListResponse = z.object({
  object: z.literal('list'),
  data: z.array(OrderSummaryResponse),
});
