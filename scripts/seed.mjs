// Demo data so anyone can call the API. Safe to re-run.
//   npm run db:seed                      local database (DATABASE_URL)
//   npm run db:seed -- --env sandbox     sandbox database (SANDBOX_DATABASE_URL, the owner login)
//   add --new-key to issue a fresh demo API key (shown once; only its hash is stored)
// Never run against live: the demo client exists only in local and sandbox.
import { createHash, randomBytes, randomUUID } from 'node:crypto';

import pg from 'pg';

const args = process.argv.slice(2);
const envName = args.includes('--env') ? args[args.indexOf('--env') + 1] : 'local';
const urls = { local: process.env.DATABASE_URL, sandbox: process.env.SANDBOX_DATABASE_URL };
const url = urls[envName];
if (!url) {
  console.error(`No database URL for env "${envName}" (local and sandbox only).`);
  process.exit(1);
}

const DEMO_CLIENT_ID = 999_001;
// Every scope the API has. Add a module's scopes here; re-running the seed updates the demo key.
const DEMO_SCOPES = ['notes:read', 'notes:write'];

const client = new pg.Client({ connectionString: url });
await client.connect();
try {
  await client.query('BEGIN');
  await client.query(
    `INSERT INTO access.clients (id, name) VALUES ($1, 'Demo client (sandbox)')
     ON CONFLICT (id) DO NOTHING`,
    [DEMO_CLIENT_ID],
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
