import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';

import pg from 'pg';
import type { TestProject } from 'vitest/node';

// Each test run gets a fresh database: roles → all migrations → a LOGIN role that is a
// normal app user (not a superuser), so RLS is really enforced in the tests.
const TEST_ROLE = 'crm_test_app';
const TEST_ROLE_PASSWORD = 'crm_test_app';

declare module 'vitest' {
  // module augmentation requires an interface
  // eslint-disable-next-line @typescript-eslint/consistent-type-definitions
  export interface ProvidedContext {
    appDatabaseUrl: string;
    adminDatabaseUrl: string;
  }
}

let adminUrl: URL;
let dbName: string;

export async function setup(project: TestProject): Promise<void> {
  if (existsSync('.env')) {
    process.loadEnvFile('.env');
  }
  const base = process.env.TEST_DATABASE_ADMIN_URL;
  if (!base) {
    throw new Error('Set TEST_DATABASE_ADMIN_URL (see .env.example)');
  }
  adminUrl = new URL(base);
  dbName = `crm_test_${Date.now()}_${process.pid}`;

  const admin = new pg.Client({ connectionString: adminUrl.toString() });
  await admin.connect();
  await admin.query(`CREATE DATABASE "${dbName}"`);
  await admin.query(readFileSync('db/roles.sql', 'utf8'));
  await admin.query(`
    DO $$ BEGIN
      IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${TEST_ROLE}') THEN
        CREATE ROLE ${TEST_ROLE} LOGIN PASSWORD '${TEST_ROLE_PASSWORD}';
      END IF;
    END $$;
    GRANT crm_app_rw, crm_app_auth, crm_app_webhook, crm_app_worker TO ${TEST_ROLE};
  `);
  await admin.end();

  const dbUrl = new URL(adminUrl.toString());
  dbUrl.pathname = `/${dbName}`;
  const result = spawnSync(
    'node_modules/.bin/dbmate',
    ['--url', dbUrl.toString(), '--migrations-dir', 'db/migrations', '--no-dump-schema', 'up'],
    { stdio: 'pipe', encoding: 'utf8' },
  );
  if (result.status !== 0) {
    throw new Error(`migrations failed:\n${result.stdout}\n${result.stderr}`);
  }

  const appUrl = new URL(dbUrl.toString());
  appUrl.username = TEST_ROLE;
  appUrl.password = TEST_ROLE_PASSWORD;
  project.provide('appDatabaseUrl', appUrl.toString());
  project.provide('adminDatabaseUrl', dbUrl.toString());
}

export async function teardown(): Promise<void> {
  const admin = new pg.Client({ connectionString: adminUrl.toString() });
  await admin.connect();
  await admin.query(`DROP DATABASE IF EXISTS "${dbName}" WITH (FORCE)`);
  await admin.end();
}
