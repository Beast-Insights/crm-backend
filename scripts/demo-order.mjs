// Places a sandbox order the way a checkout page would: a public test card goes to the VGS
// inbound host, VGS swaps the card number and CVV for aliases, and our API (via ngrok) charges
// NMI's sandbox through the VGS outbound proxy. Sandbox only: test cards, no real money.
//   npm run demo:order                 approved sale ($49.99, "Demo store")
//   npm run demo:order -- --decline    declined sale ($0.50, "Decline test": NMI declines under $1)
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
// fixed demo catalog ids from scripts/seed.mjs
const order = decline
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
  items: [{ offer_id: order.offer, quantity: 1 }],
  customer: { email: `demo+${Date.now()}@example.com`, first_name: 'Demo', last_name: 'Buyer' },
  billing_address: {
    line1: '1 Test Street',
    city: 'Austin',
    region: 'TX',
    postal_code: '78701',
    country: 'US',
  },
  // NMI's public test Visa; VGS replaces both values with aliases before they reach us
  payment: {
    type: 'card',
    card: { number: '4111111111111111', exp_month: 10, exp_year: 2030, cvv: '999' },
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
try {
  console.log(JSON.stringify(JSON.parse(text), null, 2));
} catch {
  console.log(text.slice(0, 2000));
}
