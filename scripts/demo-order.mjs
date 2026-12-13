// Places a sandbox order the way a checkout page would: a public test card goes to the VGS
// inbound host, VGS swaps the card number and CVV for aliases, and our API (via ngrok) charges
// NMI's sandbox through the VGS outbound proxy. Sandbox only: test cards, no real money.
//   npm run demo:order                 approved sale ($49.99, "Demo store")
//   npm run demo:order -- --decline    declined sale ($0.50, "Decline test": NMI declines under $1)
//   add --card mastercard|discover for another of NMI's test cards (default visa).
//   add --quantity 2 (or 3, …) for another amount: NMI blocks the same card + amount for 20 minutes.
//   npm run demo:order -- --subscription   $1.00 subscription ("Subscription test", rebills every 30 days)
//   add --upsell to then add the $19.99 upsell on the saved card: sent straight to the API
//   (SANDBOX_API_URL, default http://localhost:4100), with no card details.
// Needs in .env: VGS_VAULT_ID, SANDBOX_DEMO_API_KEY. The VGS routes: docs/VGS.md.
import { randomUUID } from 'node:crypto';

const vault = process.env.VGS_VAULT_ID;
const key = process.env.SANDBOX_DEMO_API_KEY;
if (!vault || !key) {
  console.error('Set VGS_VAULT_ID and SANDBOX_DEMO_API_KEY in .env');
  process.exit(1);
}
if (process.env.VGS_ENV === 'live') {
  console.error('demo:order runs against the VGS sandbox only');
  process.exit(1);
}

const decline = process.argv.includes('--decline');
const upsell = process.argv.includes('--upsell');
const TEST_CARDS = {
  visa: { number: '4111111111111111', cvv: '999' },
  mastercard: { number: '5431111111111111', cvv: '999' },
  discover: { number: '6011000991300009', cvv: '999' },
};
const cardName = process.argv.includes('--card')
  ? process.argv[process.argv.indexOf('--card') + 1]
  : 'visa';
const testCard = TEST_CARDS[cardName];
const quantity = process.argv.includes('--quantity')
  ? Number(process.argv[process.argv.indexOf('--quantity') + 1])
  : 1;
if (!testCard) {
  console.error(`--card must be one of ${Object.keys(TEST_CARDS).join(', ')}`);
  process.exit(1);
}
// fixed demo catalog ids from scripts/seed.mjs
const subscription = process.argv.includes('--subscription');
const order = subscription
  ? {
      campaign: 'cmp_01a25a53000070008000000000000320',
      offer: 'off_01a25a53000070008000000000000231',
    }
  : decline
    ? {
        campaign: 'cmp_01a25a53000070008000000000000310',
        offer: 'off_01a25a53000070008000000000000211',
      }
    : {
        campaign: 'cmp_01a25a53000070008000000000000300',
        offer: 'off_01a25a53000070008000000000000201',
      };

const body = {
  campaign_id: order.campaign,
  currency: 'USD',
  items: [{ offer_id: order.offer, quantity }],
  customer: { email: `demo+${Date.now()}@example.com`, first_name: 'Demo', last_name: 'Buyer' },
  billing_address: {
    line1: '1 Test Street',
    city: 'Austin',
    region: 'TX',
    postal_code: '78701',
    country: 'US',
  },
  // NMI's public test cards; VGS replaces both values with aliases before they reach us
  payment: {
    type: 'card',
    card: { number: testCard.number, exp_month: 10, exp_year: 2030, cvv: testCard.cvv },
  },
};

const url = `https://${vault}.sandbox.verygoodproxy.com/v1/orders`;
const started = Date.now();
const response = await fetch(url, {
  method: 'POST',
  headers: {
    authorization: `Bearer ${key}`,
    'content-type': 'application/json',
    'idempotency-key': randomUUID(),
  },
  body: JSON.stringify(body),
});
const text = await response.text();
console.log(`HTTP ${response.status} in ${Date.now() - started} ms`);
let placed;
try {
  placed = JSON.parse(text);
  console.log(JSON.stringify(placed, null, 2));
} catch {
  console.log(text.slice(0, 2000));
}

if (upsell) {
  if (placed?.status !== 'approved') {
    console.error('No upsell: the order is not approved');
    process.exit(1);
  }
  const api = process.env.SANDBOX_API_URL ?? 'http://localhost:4100';
  const upsellStarted = Date.now();
  const upsellResponse = await fetch(`${api}/v1/orders/${placed.id}/upsells`, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${key}`,
      'content-type': 'application/json',
      'idempotency-key': randomUUID(),
    },
    body: JSON.stringify({ offer_id: 'off_01a25a53000070008000000000000221', quantity: 1 }),
  });
  console.log(`\nupsell: HTTP ${upsellResponse.status} in ${Date.now() - upsellStarted} ms`);
  console.log(JSON.stringify(await upsellResponse.json(), null, 2));
}
