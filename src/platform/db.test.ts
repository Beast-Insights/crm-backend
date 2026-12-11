import { sql } from 'kysely';
import { describe, expect, inject, it } from 'vitest';

import { createDb, withClient } from './db.js';

describe('createDb', () => {
  it('survives an idle connection being dropped, and reconnects', async () => {
    const dropped: Error[] = [];
    const db = createDb(inject('appDatabaseUrl'), 2, (error) => dropped.push(error));
    const admin = createDb(inject('adminDatabaseUrl'), 1);
    try {
      const { rows } = await sql<{ pid: number }>`SELECT pg_backend_pid() AS pid`.execute(db);
      const pid = rows[0]?.pid;
      // the server ends the now-idle connection, as a network drop would
      await sql`SELECT pg_terminate_backend(${pid})`.execute(admin);
      await expect.poll(() => dropped.length).toBe(1);
      const again = await sql<{ one: number }>`SELECT 1 AS one`.execute(db);
      expect(again.rows[0]?.one).toBe(1);
    } finally {
      await db.destroy();
      await admin.destroy();
    }
  });

  it('survives a connection dropped mid-transaction: the transaction fails, the app goes on', async () => {
    const dropped: Error[] = [];
    const db = createDb(inject('appDatabaseUrl'), 2, (error) => dropped.push(error));
    const admin = createDb(inject('adminDatabaseUrl'), 1);
    try {
      const run = withClient(db, 1, async (tx) => {
        const { rows } = await sql<{ pid: number }>`SELECT pg_backend_pid() AS pid`.execute(tx);
        // between two statements, the server ends this checked-out connection
        await sql`SELECT pg_terminate_backend(${rows[0]?.pid})`.execute(admin);
        await expect.poll(() => dropped.length).toBe(1);
        await sql`SELECT 1`.execute(tx);
      });
      await expect(run).rejects.toThrow();
      const again = await sql<{ one: number }>`SELECT 1 AS one`.execute(db);
      expect(again.rows[0]?.one).toBe(1);
    } finally {
      await db.destroy();
      await admin.destroy();
    }
  });
});
