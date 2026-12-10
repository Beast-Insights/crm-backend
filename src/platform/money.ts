import { AppError } from './errors.js';

// Money is integer minor units (cents) everywhere in code and the database.
// Decimal strings like "54.04" exist only at the API edge.
const DECIMALS: Record<string, number> = { USD: 2, EUR: 2, GBP: 2, CAD: 2, AUD: 2, JPY: 0 };

function decimalsFor(currency: string): number {
  const decimals = DECIMALS[currency];
  if (decimals === undefined) {
    throw new AppError('UNSUPPORTED_CURRENCY', 400, `Currency ${currency} is not supported`);
  }
  return decimals;
}

export function toMinorUnits(amount: string, currency: string): number {
  const decimals = decimalsFor(currency);
  const pattern = decimals === 0 ? /^\d+$/ : new RegExp(`^\\d+(\\.\\d{1,${decimals}})?$`);
  if (!pattern.test(amount)) {
    throw new AppError('INVALID_AMOUNT', 400, `"${amount}" is not a valid ${currency} amount`);
  }
  const [whole = '0', fraction = ''] = amount.split('.');
  const minor = Number(whole) * 10 ** decimals + Number(fraction.padEnd(decimals, '0') || '0');
  if (!Number.isSafeInteger(minor)) {
    throw new AppError('INVALID_AMOUNT', 400, 'Amount is too large');
  }
  return minor;
}

export function fromMinorUnits(minor: number, currency: string): string {
  const decimals = decimalsFor(currency);
  if (decimals === 0) {
    return String(minor);
  }
  const sign = minor < 0 ? '-' : '';
  const abs = Math.abs(minor);
  const whole = Math.floor(abs / 10 ** decimals);
  const fraction = String(abs % 10 ** decimals).padStart(decimals, '0');
  return `${sign}${whole}.${fraction}`;
}
