import { sql } from 'kysely';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

import { type Db, withClient } from '../../src/platform/db.js';
import { uuidv7 } from '../../src/platform/ids.js';
import { adminDb, appDb, createClient } from '../setup/factories.js';

describe('client isolation (RLS)', () => {
  let app: Db;
  let admin: Db;
  let clientA: number;
  let clientB: number;
  const noteFor = (clientId: number) => ({
    client_id: clientId,
    id: uuidv7(),
    entity_type: 'customer',
    entity_id: uuidv7(),
    body: 'hello',
    author_api_key_id: uuidv7(),
  });

  beforeAll(async () => {
    app = appDb();
    admin = adminDb();
    clientA = await createClient(admin);
    clientB = await createClient(admin);
    await admin
      .insertInto('crm.notes')
      .values([noteFor(clientA), noteFor(clientB)])
      .execute();
  });
  afterAll(async () => {
    await app.destroy();
    await admin.destroy();
  });

  it('returns no rows when no client is set', async () => {
    const rows = await app.selectFrom('crm.notes').selectAll().execute();
    expect(rows).toHaveLength(0);
  });

  it('rejects a write when no client is set', async () => {
    await expect(app.insertInto('crm.notes').values(noteFor(clientA)).execute()).rejects.toThrow(
      /row-level security/,
    );
  });

  it('shows a client only its own rows', async () => {
    const rows = await withClient(app, clientA, (tx) =>
      tx.selectFrom('crm.notes').select('client_id').execute(),
    );
    expect(rows.length).toBeGreaterThan(0);
    expect(rows.every((row) => row.client_id === clientA)).toBe(true);
  });

  it('rejects writing a row for another client', async () => {
    await expect(
      withClient(app, clientA, (tx) =>
        tx.insertInto('crm.notes').values(noteFor(clientB)).execute(),
      ),
    ).rejects.toThrow(/row-level security/);
  });

  it('keeps the client setting inside its transaction only', async () => {
    await withClient(app, clientA, () => Promise.resolve(undefined));
    const { rows } = await sql<{ id: string | null }>`
      SELECT current_setting('app.client_id', true) AS id`.execute(app);
    expect(rows[0]?.id ?? '').toBe('');
  });
});
