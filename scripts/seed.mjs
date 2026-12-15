// Demo data so anyone can call the API. Safe to re-run.
//   npm run db:seed                      local database (DATABASE_URL)
//   npm run db:seed -- --env sandbox     sandbox database (SANDBOX_DATABASE_URL, the owner login)
//   npm run db:seed -- --env demo        the Vercel demo database (DEMO_DATABASE_URL, the owner login)
//   add --new-key to issue a fresh demo API key (shown once; only its hash is stored)
// Never run against live: the demo client exists only in local, sandbox and demo.
import { createHash, randomBytes, randomUUID } from 'node:crypto';

import pg from 'pg';

const args = process.argv.slice(2);
const envName = args.includes('--env') ? args[args.indexOf('--env') + 1] : 'local';
const urls = {
  local: process.env.DATABASE_URL,
  sandbox: process.env.SANDBOX_DATABASE_URL,
  // the Vercel demo's own database (docs/DEPLOY.md), the owner login
  demo: process.env.DEMO_DATABASE_URL,
};
const url = urls[envName];
if (!url) {
  console.error(`No database URL for env "${envName}" (local, sandbox and demo only).`);
  process.exit(1);
}

const DEMO_CLIENT_ID = 999_001;
// Every scope the API has. Add a module's scopes here; re-running the seed updates the demo key.
const DEMO_SCOPES = [
  'notes:read',
  'notes:write',
  'catalog:read',
  'customers:read',
  'orders:read',
  'orders:write',
  'refunds:write',
  'settlements:read',
  'subscriptions:read',
  'subscriptions:write',
];

// Fixed ids, so re-running changes nothing and the demo always has the same campaign ids.
const id = (n) => `01a25a53-0000-7000-8000-${n.toString(16).padStart(12, '0')}`;
const DEMO = {
  providerAccount: id(0x100),
  midA: id(0x101),
  midB: id(0x102),
  product: id(0x200),
  offer: id(0x201),
  cycle: id(0x202),
  declineProduct: id(0x210),
  declineOffer: id(0x211),
  declineCycle: id(0x212),
  upsellProduct: id(0x220),
  upsellOffer: id(0x221),
  upsellCycle: id(0x222),
  campaign: id(0x300),
  campaignOffer: id(0x301),
  declineCampaign: id(0x310),
  declineCampaignOffer: id(0x311),
  upsellCampaignOffer: id(0x302),
  subscriptionOffer: id(0x231),
  subscriptionCycle0: id(0x232),
  subscriptionCycle1: id(0x233),
  subscriptionCampaign: id(0x320),
  subscriptionCampaignOffer: id(0x321),
};

// The demo catalog and the NMI sandbox account with its two test processors.
// The NMI key is never stored: credentials_secret_ref names the env var that holds it.
async function seedCatalog(db) {
  await db.query(`SELECT set_config('app.client_id', $1, true)`, [String(DEMO_CLIENT_ID)]);
  const c = DEMO_CLIENT_ID;
  const insert = (sql, values) => db.query(`${sql} ON CONFLICT DO NOTHING`, values);
  await insert(
    `INSERT INTO merchant.provider_accounts
       (client_id, id, provider_code, connector_type, name, environment, api_base_url, credentials_secret_ref)
     VALUES ($1, $2, 'nmi', 'payment_processor', 'NMI sandbox', 'test', 'https://sandbox.nmi.com/api',
             'env:NMI_SANDBOX_SECURITY_KEY')`,
    [c, DEMO.providerAccount],
  );
  for (const [mid, no, processor, name] of [
    [DEMO.midA, 1, 'ccprocessora', 'Sandbox MID A'],
    [DEMO.midB, 2, 'ccprocessorb', 'Sandbox MID B'],
  ]) {
    await insert(
      `INSERT INTO merchant.mids (client_id, id, provider_account_id, gateway_no, external_ref, name,
                                  descriptor, settlement_currency, presentment_currencies, accepted_card_brands)
       VALUES ($1, $2, $3, $4, $5, $6, 'BEASTDEMO*SERUM', 'USD', '{USD}', '{visa,mastercard,amex,discover}')`,
      [c, mid, DEMO.providerAccount, no, processor, name],
    );
  }
  const products = [
    [
      DEMO.product,
      DEMO.offer,
      DEMO.cycle,
      1,
      'DEMO-SERUM-30',
      'Glow Serum 30 ml',
      'Glow Serum, one-time',
      4999,
    ],
    [
      DEMO.declineProduct,
      DEMO.declineOffer,
      DEMO.declineCycle,
      2,
      'DEMO-DECLINE',
      'Decline test item',
      'Decline test (NMI sandbox declines under $1.00)',
      50,
    ],
    [
      DEMO.upsellProduct,
      DEMO.upsellOffer,
      DEMO.upsellCycle,
      3,
      'DEMO-NIGHT-CREAM',
      'Night Cream 50 ml',
      'Night Cream add-on (upsell)',
      1999,
    ],
  ];
  for (const [product, offer, cycle, no, sku, productName, offerName, price] of products) {
    await insert(
      `INSERT INTO catalog.products (client_id, id, product_no, sku, name, default_price_amount, currency)
       VALUES ($1, $2, $3, $4, $5, $6, 'USD')`,
      [c, product, no, sku, productName, price],
    );
    await insert(
      `INSERT INTO catalog.offers (client_id, id, name, offer_kind) VALUES ($1, $2, $3, 'one_time')`,
      [c, offer, offerName],
    );
    await insert(
      `INSERT INTO catalog.offer_cycles (client_id, id, offer_id, cycle_no, product_id, price_amount, currency)
       VALUES ($1, $2, $3, 0, $4, $5, 'USD')`,
      [c, cycle, offer, product, price],
    );
  }
  const campaigns = [
    [DEMO.campaign, DEMO.campaignOffer, DEMO.offer, 1, 'Demo store'],
    [DEMO.declineCampaign, DEMO.declineCampaignOffer, DEMO.declineOffer, 2, 'Decline test'],
  ];
  for (const [campaign, campaignOffer, offer, no, name] of campaigns) {
    await insert(
      `INSERT INTO catalog.campaigns (client_id, id, campaign_no, name, currency) VALUES ($1, $2, $3, $4, 'USD')`,
      [c, campaign, no, name],
    );
    await insert(
      `INSERT INTO catalog.campaign_offers (client_id, id, campaign_id, offer_id, role, position)
       VALUES ($1, $2, $3, $4, 'main', 0)`,
      [c, campaignOffer, campaign, offer],
    );
    for (const [i, mid] of [DEMO.midA, DEMO.midB].entries()) {
      await insert(
        `INSERT INTO catalog.campaign_mids (client_id, id, campaign_id, mid_id) VALUES ($1, $2, $3, $4)`,
        [c, id(Number.parseInt(campaign.slice(-3), 16) * 16 + i + 1), campaign, mid],
      );
    }
  }
}

// A subscription to try rebills on: $1.00 now, then $1.00 every 30 days (NMI's sandbox
// declines under $1.00). Same product and MIDs as the Demo store.
async function seedSubscription(db) {
  const c = DEMO_CLIENT_ID;
  const insert = (sql, values) => db.query(`${sql} ON CONFLICT DO NOTHING`, values);
  await insert(
    `INSERT INTO catalog.offers (client_id, id, name, offer_kind)
     VALUES ($1, $2, 'Glow Serum club, $1.00 every 30 days', 'recurring')`,
    [c, DEMO.subscriptionOffer],
  );
  for (const [cycle, no, repeating] of [
    [DEMO.subscriptionCycle0, 0, false],
    [DEMO.subscriptionCycle1, 1, true],
  ]) {
    await insert(
      `INSERT INTO catalog.offer_cycles
         (client_id, id, offer_id, cycle_no, product_id, price_amount, currency, days_to_next, is_repeating)
       VALUES ($1, $2, $3, $4, $5, 100, 'USD', 30, $6)`,
      [c, cycle, DEMO.subscriptionOffer, no, DEMO.product, repeating],
    );
  }
  await insert(
    `INSERT INTO catalog.campaigns (client_id, id, campaign_no, name, currency)
     VALUES ($1, $2, 3, 'Subscription test', 'USD')`,
    [c, DEMO.subscriptionCampaign],
  );
  await insert(
    `INSERT INTO catalog.campaign_offers (client_id, id, campaign_id, offer_id, role, position)
     VALUES ($1, $2, $3, $4, 'main', 0)`,
    [c, DEMO.subscriptionCampaignOffer, DEMO.subscriptionCampaign, DEMO.subscriptionOffer],
  );
  for (const [i, mid] of [DEMO.midA, DEMO.midB].entries()) {
    await insert(
      `INSERT INTO catalog.campaign_mids (client_id, id, campaign_id, mid_id) VALUES ($1, $2, $3, $4)`,
      [c, id(0x320 * 16 + i + 1), DEMO.subscriptionCampaign, mid],
    );
  }
}

// The Demo store's upsell, offered after the first purchase (POST /v1/orders/{id}/upsells)
async function seedUpsell(db) {
  await db.query(
    `INSERT INTO catalog.campaign_offers (client_id, id, campaign_id, offer_id, role, position)
     VALUES ($1, $2, $3, $4, 'upsell', 1) ON CONFLICT DO NOTHING`,
    [DEMO_CLIENT_ID, DEMO.upsellCampaignOffer, DEMO.campaign, DEMO.upsellOffer],
  );
}

const client = new pg.Client({ connectionString: url });
await client.connect();
try {
  await client.query('BEGIN');
  await client.query(
    `INSERT INTO access.clients (id, name) VALUES ($1, 'Demo client (sandbox)')
     ON CONFLICT (id) DO NOTHING`,
    [DEMO_CLIENT_ID],
  );
  await seedCatalog(client);
  await seedUpsell(client);
  await seedSubscription(client);
  // NMI webhooks: a random token in the URL, and the signing key's env var (never the key)
  await client.query(
    `UPDATE merchant.provider_accounts
        SET webhook_token = coalesce(webhook_token, $2),
            webhook_secret_ref = coalesce(webhook_secret_ref, 'env:NMI_SANDBOX_WEBHOOK_SIGNING_KEY')
      WHERE client_id = $1 AND id = $3`,
    [DEMO_CLIENT_ID, randomBytes(24).toString('hex'), DEMO.providerAccount],
  );
  const { rows: hook } = await client.query(
    `SELECT webhook_token FROM merchant.provider_accounts WHERE client_id = $1 AND id = $2`,
    [DEMO_CLIENT_ID, DEMO.providerAccount],
  );
  await client.query(
    `UPDATE access.api_keys SET scopes = $2 WHERE client_id = $1 AND name = 'demo key' AND status = 'active'`,
    [DEMO_CLIENT_ID, DEMO_SCOPES],
  );
  const { rowCount } = await client.query(
    `SELECT 1 FROM access.api_keys WHERE client_id = $1 AND name = 'demo key' AND status = 'active'`,
    [DEMO_CLIENT_ID],
  );
  let newKey;
  if (rowCount === 0 || args.includes('--new-key')) {
    newKey = `sk_test_${randomBytes(24).toString('hex')}`;
    await client.query(
      `INSERT INTO access.api_keys (client_id, id, name, key_prefix, key_hash, scopes, environment)
       VALUES ($1, $2, 'demo key', $3, $4, $5, 'sandbox')`,
      [
        DEMO_CLIENT_ID,
        randomUUID(),
        newKey.slice(0, 12),
        createHash('sha256').update(newKey).digest('hex'),
        DEMO_SCOPES,
      ],
    );
  }
  await client.query('COMMIT');
  console.log(
    `demo client ${DEMO_CLIENT_ID} ready on ${envName} (scopes: ${DEMO_SCOPES.join(', ')})`,
  );
  console.log(
    `campaigns: "Demo store" cmp_${DEMO.campaign.replace(/-/g, '')} (offer off_${DEMO.offer.replace(/-/g, '')}, $49.99; ` +
      `upsell off_${DEMO.upsellOffer.replace(/-/g, '')}, $19.99), ` +
      `"Decline test" cmp_${DEMO.declineCampaign.replace(/-/g, '')} (offer off_${DEMO.declineOffer.replace(/-/g, '')}, $0.50), ` +
      `"Subscription test" cmp_${DEMO.subscriptionCampaign.replace(/-/g, '')} (offer off_${DEMO.subscriptionOffer.replace(/-/g, '')}, $1.00 every 30 days)`,
  );
  console.log(
    `NMI webhook URL (on the API host): /v1/webhooks/nmi/${DEMO_CLIENT_ID}/${hook[0]?.webhook_token ?? '?'}` +
      ' (signing key from env NMI_SANDBOX_WEBHOOK_SIGNING_KEY)',
  );
  if (newKey) {
    console.log(`new demo API key (shown once, keep it in your .env as DEMO_API_KEY):\n${newKey}`);
  } else {
    console.log('a demo key already exists; use --new-key for another');
  }
} catch (error) {
  await client.query('ROLLBACK');
  throw error;
} finally {
  await client.end();
}
