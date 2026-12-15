// Database tasks. Usage:
//   npm run db:migrate                 local database (DATABASE_URL); creates it and the roles if missing
//   npm run db:migrate -- --env sandbox   sandbox database (SANDBOX_DATABASE_URL); by hand for now, see docs/DEPLOY.md
//   npm run db:migrate -- --env demo      the Vercel demo database (DEMO_DATABASE_URL); see docs/DEPLOY.md
//   npm run db:rollback                local only
//   npm run db:types                   regenerate src/platform/db-types.ts from the local database
//   npm run db:roles                   create the group roles on the local server
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';

import pg from 'pg';

const [command, ...args] = process.argv.slice(2);
const envName = args.includes('--env') ? args[args.indexOf('--env') + 1] : 'local';

const urls = {
  local: process.env.DATABASE_URL,
  sandbox: process.env.SANDBOX_DATABASE_URL,
  // the Vercel demo's own database (docs/DEPLOY.md), the owner login
  demo: process.env.DEMO_DATABASE_URL,
};
const url = urls[envName];
if (!url) {
  console.error(`No database URL for env "${envName}". Set it in .env (see .env.example).`);
  process.exit(1);
}

function run(bin, binArgs) {
  const result = spawnSync(`node_modules/.bin/${bin}`, binArgs, { stdio: 'inherit' });
  if (result.status !== 0) {
    process.exit(result.status ?? 1);
  }
}

async function ensureLocalDatabase() {
  const target = new URL(url);
  const dbName = target.pathname.slice(1);
  const admin = new URL(url);
  admin.pathname = '/postgres';
  const client = new pg.Client({ connectionString: admin.toString() });
  await client.connect();
  const { rowCount } = await client.query('SELECT 1 FROM pg_database WHERE datname = $1', [dbName]);
  if (rowCount === 0) {
    await client.query(`CREATE DATABASE "${dbName}"`);
    console.log(`created local database ${dbName}`);
  }
  await client.query(readFileSync('db/roles.sql', 'utf8'));
  await client.end();
}

const dbmate = [
  '--url',
  url,
  '--migrations-dir',
  'db/migrations',
  '--schema-file',
  'db/schema.sql',
];

switch (command) {
  case 'migrate':
    if (envName === 'local') {
      await ensureLocalDatabase();
      run('dbmate', [...dbmate, 'up']);
    } else {
      if (envName === 'demo') {
        // its own server (Neon): the group roles don't exist there until we create them
        const client = new pg.Client({ connectionString: url });
        await client.connect();
        await client.query(readFileSync('db/roles.sql', 'utf8'));
        await client.end();
      }
      run('dbmate', [...dbmate, '--no-dump-schema', 'up']);
    }
    break;
  case 'rollback':
    if (envName !== 'local') {
      console.error('Rollback runs on the local database only.');
      process.exit(1);
    }
    run('dbmate', [...dbmate, 'rollback']);
    break;
  case 'types':
    run('kysely-codegen', [
      '--url',
      url,
      '--dialect',
      'postgres',
      '--out-file',
      'src/platform/db-types.ts',
      '--type-mapping',
      '{"int8":"number"}',
      '--exclude-pattern',
      'public.*',
    ]);
    break;
  case 'roles':
    await ensureLocalDatabase();
    break;
  default:
    console.error('Usage: db.mjs migrate|rollback|types|roles [--env local|sandbox|demo]');
    process.exit(1);
}
