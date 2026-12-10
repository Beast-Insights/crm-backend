// Card brand from the BIN (the card's first digits), for when the vault's card lookup
// returns no brand (VGS sandbox: some test cards come back without enrichment).
// Public IIN ranges; returns null when the BIN matches none.
const RANGES: [brand: string, test: (bin: string) => boolean][] = [
  ['amex', (b) => /^3[47]/.test(b)],
  ['diners', (b) => /^(30[0-5]|309|36|3[89])/.test(b)],
  ['jcb', (b) => inRange(b, 4, 3528, 3589)],
  ['visa', (b) => b.startsWith('4')],
  ['mastercard', (b) => inRange(b, 2, 51, 55) || inRange(b, 4, 2221, 2720)],
  ['discover', (b) => b.startsWith('6011') || b.startsWith('65') || inRange(b, 3, 644, 649)],
  ['unionpay', (b) => b.startsWith('62')],
  ['maestro', (b) => /^(5018|5020|5038|5893|6304|6759|676[1-3])/.test(b)],
];

function inRange(bin: string, digits: number, low: number, high: number): boolean {
  const prefix = Number(bin.slice(0, digits));
  return bin.length >= digits && prefix >= low && prefix <= high;
}

export function brandFromBin(bin: string): string | null {
  if (!/^\d{6,8}$/.test(bin)) {
    return null;
  }
  return RANGES.find(([, test]) => test(bin))?.[0] ?? null;
}
