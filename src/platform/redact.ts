// The single redaction function for every log row (api_requests, outbound_requests,
// inbound_messages, webhook attempts, app logs). SCHEMA-V4-CHANGES §8:
// everything is stored as sent, except card data, the CVV alias, secrets and passwords.
// The card alias (tok_… in a card number field) IS kept: it lets us rebuild any charge.

export const REDACTED = '[REDACTED]';
export const RAW_CARD = '[REJECTED_RAW_CARD]';
export const CVV_ALIAS = '[CVV_ALIAS]';

const SECRET_KEYS = new Set([
  'authorization',
  'cookie',
  'set-cookie',
  'x-api-key',
  'password',
  'new_password',
  'current_password',
  'password_hash',
  'mfa_code',
  'totp_code',
  'otp',
  'recovery_code',
  'secret',
  'client_secret',
  'security_key',
  'signing_key',
  'webhook_secret',
  'api_key',
  'token',
  'access_token',
  'refresh_token',
]);

const CVV_KEYS = new Set(['cvv', 'cvc', 'cvv2', 'cvc2', 'security_code', 'card_cvv']);

function luhnValid(digits: string): boolean {
  let sum = 0;
  let double = false;
  for (let i = digits.length - 1; i >= 0; i -= 1) {
    let d = Number(digits[i]);
    if (double) {
      d *= 2;
      if (d > 9) {
        d -= 9;
      }
    }
    sum += d;
    double = !double;
  }
  return sum % 10 === 0;
}

// 13–19 digits (spaces or dashes allowed) that pass the Luhn check
const CARD_LIKE = /\b(?:\d[ -]?){12,18}\d\b/g;

export function looksLikeRawCard(value: string): boolean {
  for (const match of value.matchAll(CARD_LIKE)) {
    if (luhnValid(match[0].replace(/[ -]/g, ''))) {
      return true;
    }
  }
  return false;
}

function redactString(value: string): string {
  return looksLikeRawCard(value) ? RAW_CARD : value;
}

export function redact(value: unknown, key?: string): unknown {
  const lowerKey = key?.toLowerCase();
  if (lowerKey !== undefined && SECRET_KEYS.has(lowerKey)) {
    return value === null || value === undefined ? value : REDACTED;
  }
  if (lowerKey !== undefined && CVV_KEYS.has(lowerKey)) {
    if (value === null || value === undefined || value === '') {
      return value;
    }
    return typeof value === 'string' && value.startsWith('tok_') ? CVV_ALIAS : RAW_CARD;
  }
  if (typeof value === 'string') {
    return redactString(value);
  }
  if (Array.isArray(value)) {
    return value.map((item) => redact(item));
  }
  if (value !== null && typeof value === 'object') {
    return Object.fromEntries(
      Object.entries(value as Record<string, unknown>).map(([k, v]) => [k, redact(v, k)]),
    );
  }
  return value;
}
