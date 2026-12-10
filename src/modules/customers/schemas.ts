import { z } from 'zod';

import { idIn, idOut } from '../../platform/public-id.js';

export const ListCustomersQuery = z.strictObject({
  // email, phone, last name, card last 4 or customer number
  q: z.string().trim().min(1).max(200).optional(),
  limit: z.coerce.number().int().min(1).max(200).default(50),
});
export type ListCustomersQuery = z.infer<typeof ListCustomersQuery>;

export const CustomerIdParams = z.strictObject({ id: idIn('customer') });

export const AddressResponse = z.object({
  id: idOut('address'),
  type: z.enum(['billing', 'shipping']),
  line1: z.string(),
  line2: z.string().nullable(),
  city: z.string(),
  region: z.string().nullable(),
  postal_code: z.string(),
  country: z.string(),
});

export const PaymentMethodResponse = z.object({
  id: idOut('payment_method'),
  display_label: z.string(),
  brand: z.string(),
  last4: z.string(),
  exp_month: z.number().int(),
  exp_year: z.number().int(),
  funding: z.string().nullable(),
  status: z.string(),
  created_at: z.iso.datetime(),
});
export type PaymentMethodResponse = z.infer<typeof PaymentMethodResponse>;

export const CustomerSummaryResponse = z.object({
  object: z.literal('customer'),
  id: idOut('customer'),
  customer_no: z.string(),
  email: z.string(),
  first_name: z.string().nullable(),
  last_name: z.string().nullable(),
  phone: z.string().nullable(),
  status: z.enum(['active', 'blocked', 'inactive']),
  created_at: z.iso.datetime(),
});
export type CustomerSummaryResponse = z.infer<typeof CustomerSummaryResponse>;

export const CustomerResponse = CustomerSummaryResponse.extend({
  addresses: z.array(AddressResponse),
  payment_methods: z.array(PaymentMethodResponse),
});
export type CustomerResponse = z.infer<typeof CustomerResponse>;

export const CustomerListResponse = z.object({
  object: z.literal('list'),
  data: z.array(CustomerSummaryResponse),
});
