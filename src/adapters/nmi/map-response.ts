// Turns an NMI transact.php answer into our transaction result (docs/PAYMENTS.md).
// Sandbox findings (crm-spikes, 9 Dec): response 1 = approved, 2 = declined by the bank,
// 3 = error. "Duplicate transaction" is NMI's own rule (same card + amount, 20 min), never
// an issuer decline. With the merchant setting "Include Order ID when performing Duplicate
// Transaction check" (11 Dec) the rule also needs the same orderid, and the text is
// "Duplicate order".

export type NmiFields = Record<string, string | undefined>;

export type ChargeResult = {
  status: 'approved' | 'declined' | 'failed';
  failureSource: 'issuer' | 'gateway_rule' | 'provider_error' | null;
  declineCode:
    'generic_decline' | 'duplicate_transaction' | 'invalid_card_data' | 'provider_error' | null;
  rawResponseCode: string | null;
  rawResponseText: string | null;
  providerTxnId: string | null;
  authCode: string | null;
  avsResultRaw: string | null;
  cvvResultRaw: string | null;
  cvvCheck: string | null;
  amountAuthorized: string | null;
  providerData: Record<string, string>;
};

const CVV_CHECK: Record<string, string> = {
  M: 'match',
  N: 'no_match',
  P: 'not_checked',
  S: 'not_provided',
  U: 'unavailable',
};

// fields we keep in columns; everything else goes to provider_data
const MAPPED = new Set([
  'response',
  'responsetext',
  'response_code',
  'transactionid',
  'authcode',
  'avsresponse',
  'cvvresponse',
  'amount_authorized',
  'orderid',
  'type',
]);

const blank = (value: string | undefined): string | null =>
  value === undefined || value === '' ? null : value;

export function mapNmiResponse(fields: NmiFields): ChargeResult {
  const text = fields.responsetext ?? '';
  let result: Pick<ChargeResult, 'status' | 'failureSource' | 'declineCode'>;
  if (fields.response === '1') {
    result = { status: 'approved', failureSource: null, declineCode: null };
  } else if (fields.response === '2') {
    result = { status: 'declined', failureSource: 'issuer', declineCode: 'generic_decline' };
  } else if (/duplicate (transaction|order)/i.test(text)) {
    result = {
      status: 'failed',
      failureSource: 'gateway_rule',
      declineCode: 'duplicate_transaction',
    };
  } else if (/cvv must be|invalid credit card|card number|ccexp|expiration/i.test(text)) {
    result = { status: 'failed', failureSource: 'gateway_rule', declineCode: 'invalid_card_data' };
  } else {
    result = { status: 'failed', failureSource: 'provider_error', declineCode: 'provider_error' };
  }
  const cvv = blank(fields.cvvresponse);
  return {
    ...result,
    rawResponseCode: blank(fields.response_code),
    rawResponseText: blank(text),
    providerTxnId: blank(fields.transactionid),
    authCode: blank(fields.authcode),
    avsResultRaw: blank(fields.avsresponse),
    cvvResultRaw: cvv,
    cvvCheck: cvv ? (CVV_CHECK[cvv] ?? 'unavailable') : null,
    amountAuthorized: blank(fields.amount_authorized),
    providerData: Object.fromEntries(
      Object.entries(fields).filter(
        (entry): entry is [string, string] => !MAPPED.has(entry[0]) && Boolean(entry[1]),
      ),
    ),
  };
}
