import { randomBytes } from 'node:crypto';

import { inject } from 'vitest';

import { hashApiKey } from '../../src/api/middleware/auth.js';
import { createDb, type Db } from '../../src/platform/db.js';
import { uuidv7 } from '../../src/platform/ids.js';

// appDb connects as a normal app role (RLS applies). adminDb is a superuser connection,
// used only to seed data across clients.
export const appDb = (): Db => createDb(inject('appDatabaseUrl'), 5);
export const adminDb = (): Db => createDb(inject('adminDatabaseUrl'), 2);

let nextClientId = 900_000 + Math.floor(Math.random() * 50_000);

export async function createClient(db: Db): Promise<number> {
  nextClientId += 1;
  await db
    .insertInto('access.clients')
    .values({ id: nextClientId, name: `Test client ${nextClientId}` })
    .execute();
  return nextClientId;
}

export async function createApiKey(
  db: Db,
  clientId: number,
  scopes: string[] = ['notes:read', 'notes:write'],
): Promise<string> {
  const key = `sk_test_${randomBytes(24).toString('hex')}`;
  await db
    .insertInto('access.api_keys')
    .values({
      client_id: clientId,
      id: uuidv7(),
      name: 'test key',
      key_prefix: key.slice(0, 12),
      key_hash: hashApiKey(key),
      scopes,
      environment: 'sandbox',
    })
    .execute();
  return key;
}
