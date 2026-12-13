import { z } from 'zod';

import { idIn, idOut } from '../../platform/public-id.js';

// Request and response schemas for subscriptions. Named <Action><Thing><Role>.

export const SUBSCRIPTION_STATUSES = [
  'active',
  'paused',
  'cancelled',
  'failed',
  'completed',
] as const;

export const ListSubscriptionsQuery = z.strictObject({
  customer_id: idIn('customer').optional(),
  status: z.enum(SUBSCRIPTION_STATUSES).optional(),
  limit: z.coerce.number().int().min(1).max(200).default(50),
});
export type ListSubscriptionsQuery = z.infer<typeof ListSubscriptionsQuery>;

export const SubscriptionIdParams = z.strictObject({ id: idIn('subscription') });

export const BillingCycleResponse = z.object({
  cycle_no: z.number().int(),
  price_amount: z.string(),
  days_to_next: z.number().int().nullable(),
  is_repeating: z.boolean(),
  is_trial: z.boolean(),
});

export const SubscriptionResponse = z.object({
  object: z.literal('subscription'),
  id: idOut('subscription'),
  status: z.enum(SUBSCRIPTION_STATUSES),
  customer_id: idOut('customer'),
  campaign_id: idOut('campaign'),
  offer_id: idOut('offer'),
  origin_order_id: idOut('order'),
  payment_method_id: idOut('payment_method'),
  quantity: z.number().int(),
  current_cycle_no: z.number().int(),
  next_bill_at: z.iso.datetime().nullable(),
  next_amount: z.string().nullable(),
  currency: z.string(),
  last_mid_id: idOut('mid').nullable(),
  billing_plan: z.array(BillingCycleResponse),
  // a declined rebill waiting to be tried again: which attempt, and when (= next_bill_at)
  retry: z.object({ attempt_no: z.number().int(), run_at: z.iso.datetime() }).nullable(),
  paused_at: z.iso.datetime().nullable(),
  resume_at: z.iso.datetime().nullable(),
  pause_reason_code: z.string().nullable(),
  cancelled_at: z.iso.datetime().nullable(),
  cancelled_by: z.string().nullable(),
  cancel_reason_code: z.string().nullable(),
  created_at: z.iso.datetime(),
});
export type SubscriptionResponse = z.infer<typeof SubscriptionResponse>;

export const SubscriptionListResponse = z.object({
  object: z.literal('list'),
  data: z.array(SubscriptionResponse),
});

const ReasonCode = z.string().regex(/^[a-z][a-z0-9_]*$/);
// a bill date the caller sets: from now to a year ahead
const FutureTime = z.iso
  .datetime({ offset: true })
  .refine((v) => Date.parse(v) >= Date.now() - 60_000, 'Must not be in the past')
  .refine((v) => Date.parse(v) <= Date.now() + 366 * 24 * 60 * 60_000, 'At most a year ahead');

export const CancelSubscriptionBody = z.strictObject({
  reason_code: ReasonCode,
  // who asked: the customer (the default), or the support agent's own decision
  cancelled_by: z.enum(['customer', 'agent']).default('customer'),
});
export type CancelSubscriptionBody = z.infer<typeof CancelSubscriptionBody>;

export const PauseSubscriptionBody = z.strictObject({
  reason_code: ReasonCode,
  // when it resumes by itself; none: paused until someone resumes it
  resume_at: FutureTime.optional(),
});
export type PauseSubscriptionBody = z.infer<typeof PauseSubscriptionBody>;

export const ResumeSubscriptionBody = z.strictObject({
  // default: the bill date it had, or now if that passed while it was paused
  next_bill_at: FutureTime.optional(),
});
export type ResumeSubscriptionBody = z.infer<typeof ResumeSubscriptionBody>;

export const RestartSubscriptionBody = z.strictObject({
  reason_code: ReasonCode,
  // required: restarting moves money, so the caller says when the next charge happens
  next_bill_at: FutureTime,
});
export type RestartSubscriptionBody = z.infer<typeof RestartSubscriptionBody>;
