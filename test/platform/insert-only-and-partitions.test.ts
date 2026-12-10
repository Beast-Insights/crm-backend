import { sql } from 'kysely';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

import { type Db, withClient } from '../../src/platform/db.js';
import { uuidv7 } from '../../src/platform/ids.js';
import { createLogger } from '../../src/platform/logger.js';
import { ensurePartitions } from '../../src/worker/jobs/partitions.js';
import { adminDb, appDb, createClient } from '../setup/factories.js';

describe('insert-only tables', () => {
  let app: Db;
  let admin: Db;
  let clientId: number;
  const noteId = uuidv7();

  beforeAll(async () => {
    app = appDb();
    admin = adminDb();
    clientId = await createClient(admin);
    await withClient(app, clientId, (tx) =>
      tx
        .insertInto('crm.notes')
        .values({
          client_id: clientId,
          id: noteId,
          entity_type: 'order',
          entity_id: uuidv7(),
          body: 'first',
          author_api_key_id: uuidv7(),
        })
        .execute(),
    );
  });
  afterAll(async () => {
    await app.destroy();
    await admin.destroy();
  });

  it('rejects an UPDATE', async () => {
    await expect(
      withClient(app, clientId, (tx) =>
        tx.updateTable('crm.notes').set({ body: 'changed' }).where('id', '=', noteId).execute(),
      ),
    ).rejects.toThrow(/insert-only/);
  });

  it('rejects a DELETE, even from a superuser', async () => {
    await expect(admin.deleteFrom('crm.notes').where('id', '=', noteId).execute()).rejects.toThrow(
      /insert-only/,
    );
  });

  it('gives app roles no DELETE privilege', async () => {
    await expect(
      withClient(app, clientId, (tx) =>
        tx.deleteFrom('crm.notes').where('id', '=', noteId).execute(),
      ),
    ).rejects.toThrow(/permission denied/);
  });
});

describe('partitions', () => {
  let app: Db;
  let admin: Db;
  let clientId: number;

  beforeAll(async () => {
    app = appDb();
    admin = adminDb();
    clientId = await createClient(admin);
  });
  afterAll(async () => {
    await app.destroy();
    await admin.destroy();
  });

  it('stores a backdated event in the default partition instead of failing', async () => {
    const id = uuidv7();
    await withClient(app, clientId, (tx) =>
      tx
        .insertInto('platform.events')
        .values({
          client_id: clientId,
          id,
          occurred_at: new Date('2020-01-15T00:00:00Z'),
          event_type: 'test.backdated',
          entity_type: 'test',
          entity_id: uuidv7(),
          actor_type: 'system',
        })
        .execute(),
    );
    const { rows } = await sql<{ partition: string }>`
      SELECT tableoid::regclass::text AS partition FROM platform.events WHERE id = ${id}`.execute(
      admin,
    );
    expect(rows[0]?.partition).toBe('platform.events_default');
  });

  it('lets the worker role create upcoming partitions', async () => {
    // another test file may hold a lock on platform.events; the job then skips and retries
    await expect
      .poll(() => ensurePartitions(app, createLogger('silent'), 6), { timeout: 15_000 })
      .toEqual([]);
    const { rows } = await sql<{ count: number }>`
      SELECT count(*)::int AS count FROM pg_inherits
       WHERE inhparent = 'platform.events'::regclass`.execute(admin);
    expect(rows[0]?.count).toBeGreaterThanOrEqual(7);
  });
});
