import { Kysely, PostgresDialect, sql, type Transaction } from 'kysely';
import pg from 'pg';

import type { DB } from './db-types.js';

// int8 (bigint) columns come back as numbers: client ids and money in cents.
// Fail loudly instead of losing precision.
pg.types.setTypeParser(pg.types.builtins.INT8, (value: string) => {
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed)) {
    throw new Error(`bigint ${value} is outside the safe integer range`);
  }
  return parsed;
});

export type Db = Kysely<DB>;
export type Tx = Transaction<DB>;

export function createDb(connectionString: string, max = 10): Db {
  return new Kysely<DB>({
    dialect: new PostgresDialect({ pool: new pg.Pool({ connectionString, max }) }),
  });
}

// Every query on client data runs through here. It opens a transaction and sets
// app.client_id for that transaction only (set_config(..., true)), so RLS applies.
// Never query client tables outside withClient.
export async function withClient<T>(
  db: Db,
  clientId: number,
  work: (tx: Tx) => Promise<T>,
): Promise<T> {
  return db.transaction().execute(async (tx) => {
    await sql`SELECT set_config('app.client_id', ${String(clientId)}, true)`.execute(tx);
    return work(tx);
  });
}
