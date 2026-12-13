import type { Dispatcher } from 'undici';

import type { Ctx } from '../../platform/context.js';
import type { Db } from '../../platform/db.js';
import { fromMinorUnits } from '../../platform/money.js';
import { callProvider, ProviderCallError } from '../../platform/provider-http.js';
import { type ChargeResult, mapNmiResponse, type NmiFields } from './map-response.js';

// NMI Payment API (transact.php). Rules from the sandbox tests (docs/PAYMENTS.md):
// - orderid is always OUR transaction id, for sales, refunds and voids
// - never send email (NMI would email its own receipt)
// - card data only as VGS aliases, sent through the VGS outbound proxy
// - a ProviderCallError from callProvider means the result is unknown: never send it again

export type NmiAccount = {
  providerAccountId: string;
  apiBaseUrl: string;
  securityKey: string;
};

export type SaleRequest = {
  transactionId: string;
  processorId: string | null;
  amount: number;
  currency: string;
  panAlias: string;
  // only on the first customer-initiated attempt, before the alias expires (QSA rule)
  cvvAlias: string | null;
  expMonth: number;
  expYear: number;
  billing: {
    firstName: string;
    lastName: string;
    line1: string;
    line2: string | null;
    city: string;
    region: string | null;
    postalCode: string;
    country: string;
    phone: string | null;
  };
  ip: string | null;
  initiatedBy: 'customer' | 'merchant';
  storedCredential: 'stored' | 'used';
  initialProviderTxnId: string | null;
  // NMI's billing_method: initial_recurring on the customer's first charge of a subscription
  // (it starts the recurring sequence), recurring on each rebill after it
  billingMethod?: 'initial_recurring' | 'recurring';
};

export type NmiResult = ChargeResult & { outboundRequestId: string };

async function transact(
  db: Db,
  ctx: Ctx,
  account: NmiAccount,
  operation: string,
  transactionId: string,
  fields: Record<string, string>,
  dispatcher?: Dispatcher,
): Promise<NmiResult> {
  const response = await callProvider(db, ctx, {
    provider: 'nmi',
    operation,
    method: 'POST',
    url: `${account.apiBaseUrl}/transact.php`,
    body: { type: 'form', data: { security_key: account.securityKey, ...fields } },
    providerAccountId: account.providerAccountId,
    transactionId,
    dispatcher,
    timeoutMs: 45_000,
  });
  // An answer we can't read is no answer: NMI may have done it (a void we misread as failed
  // was really voided). Same path as a timeout: unknown, never re-sent, the resolver decides.
  const answer = response.data as Partial<NmiFields> | null;
  if (!answer || !['1', '2', '3'].includes(answer.response ?? '')) {
    throw new ProviderCallError(
      `NMI ${operation}: unreadable answer (HTTP ${response.status})`,
      response.outboundRequestId,
    );
  }
  return { ...mapNmiResponse(answer), outboundRequestId: response.outboundRequestId };
}

export function nmiSale(
  db: Db,
  ctx: Ctx,
  account: NmiAccount,
  sale: SaleRequest,
  vgsOutbound: Dispatcher,
): Promise<NmiResult> {
  const fields: Record<string, string> = {
    type: 'sale',
    amount: fromMinorUnits(sale.amount, sale.currency),
    currency: sale.currency,
    orderid: sale.transactionId,
    ccnumber: sale.panAlias,
    ccexp: `${String(sale.expMonth).padStart(2, '0')}${String(sale.expYear % 100).padStart(2, '0')}`,
    first_name: sale.billing.firstName,
    last_name: sale.billing.lastName,
    address1: sale.billing.line1,
    city: sale.billing.city,
    zip: sale.billing.postalCode,
    country: sale.billing.country,
    initiated_by: sale.initiatedBy,
    stored_credential_indicator: sale.storedCredential,
  };
  if (sale.cvvAlias) {
    fields.cvv = sale.cvvAlias;
  }
  if (sale.processorId) {
    fields.processor_id = sale.processorId;
  }
  if (sale.billing.line2) {
    fields.address2 = sale.billing.line2;
  }
  if (sale.billing.region) {
    fields.state = sale.billing.region;
  }
  if (sale.billing.phone) {
    fields.phone = sale.billing.phone;
  }
  if (sale.ip) {
    fields.ipaddress = sale.ip;
  }
  if (sale.initialProviderTxnId) {
    fields.initial_transaction_id = sale.initialProviderTxnId;
  }
  if (sale.billingMethod) {
    fields.billing_method = sale.billingMethod;
  }
  return transact(db, ctx, account, 'sale', sale.transactionId, fields, vgsOutbound);
}

// Refunds and voids carry no card data, so they go to NMI directly.
export function nmiRefund(
  db: Db,
  ctx: Ctx,
  account: NmiAccount,
  refund: { transactionId: string; saleProviderTxnId: string; amount: number; currency: string },
): Promise<NmiResult> {
  return transact(db, ctx, account, 'refund', refund.transactionId, {
    type: 'refund',
    transactionid: refund.saleProviderTxnId,
    amount: fromMinorUnits(refund.amount, refund.currency),
    orderid: refund.transactionId,
  });
}

export function nmiVoid(
  db: Db,
  ctx: Ctx,
  account: NmiAccount,
  voidRequest: { transactionId: string; saleProviderTxnId: string },
): Promise<NmiResult> {
  return transact(db, ctx, account, 'void', voidRequest.transactionId, {
    type: 'void',
    transactionid: voidRequest.saleProviderTxnId,
    orderid: voidRequest.transactionId,
  });
}
