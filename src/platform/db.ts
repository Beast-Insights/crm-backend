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

// The server or network can drop an idle pooled connection (a sleeping laptop, Azure's idle
// timeout). pg then emits 'error' on the pool; with no listener Node exits. The pool has
// already discarded that connection and opens a new one when needed, so report and go on.
// keepAlive makes such drops rarer.
// A connection can also drop while checked out, between two statements of a transaction (a
// laptop asleep mid-run, 12 Dec): pg then emits 'error' on the client itself, which the pool
// does not listen to while it's lent out. Every client gets a listener; the transaction's
// next statement fails, it rolls back, and the pool discards the broken connection.
export function createDb(
  connectionString: string,
  max = 10,
  onConnectionError: (error: Error) => void = () => undefined,
): Db {
  const pool = new pg.Pool({ connectionString, max, keepAlive: true });
  // reported once, by the client's own listener below; this one only keeps Node alive
  pool.on('error', () => undefined);
  pool.on('connect', (client) => {
    client.on('error', onConnectionError);
  });
  return new Kysely<DB>({ dialect: new PostgresDialect({ pool }) });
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
