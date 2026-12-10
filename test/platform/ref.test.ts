import { sql } from 'kysely';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

import { type Db, withClient } from '../../src/platform/db.js';
import { uuidv7 } from '../../src/platform/ids.js';
import { adminDb, appDb, createClient } from '../setup/factories.js';

describe('ref tables', () => {
  let app: Db;
  let admin: Db;

  beforeAll(() => {
    app = appDb();
    admin = adminDb();
  });
  afterAll(async () => {
    await app.destroy();
    await admin.destroy();
  });

  it('has ISO currencies with their minor units, and countries', async () => {
    const rows = await app
      .selectFrom('ref.currencies')
      .select(['code', 'minor_units'])
      .where('code', 'in', ['USD', 'JPY', 'KWD', 'IQD'])
      .orderBy('code')
      .execute();
    expect(rows).toEqual([
      { code: 'IQD', minor_units: 3 },
      { code: 'JPY', minor_units: 0 },
      { code: 'KWD', minor_units: 3 },
      { code: 'USD', minor_units: 2 },
    ]);
    const us = await app
      .selectFrom('ref.countries')
      .select('name')
      .where('code', '=', 'US')
      .executeTakeFirst();
    expect(us?.name).toBe('United States');
  });

  it('does not let the app change global codes', async () => {
    await expect(
      app
        .insertInto('ref.currencies')
        .values({ code: 'ZZZ', name: 'Test', minor_units: 2 })
        .execute(),
    ).rejects.toThrow(/permission denied/);
  });

  it("shows global reason codes to every client and a client's own codes only to it", async () => {
    const clientA = await createClient(admin);
    const clientB = await createClient(admin);
    await withClient(app, clientA, (tx) =>
      tx
        .insertInto('ref.reason_codes')
        .values({ id: uuidv7(), client_id: clientA, category: 'refund', code: 'vip', name: 'VIP' })
        .execute(),
    );
    const codesFor = (clientId: number) =>
      withClient(app, clientId, (tx) =>
        tx.selectFrom('ref.reason_codes').select('code').where('category', '=', 'refund').execute(),
      );
    const seenByA = (await codesFor(clientA)).map((r) => r.code);
    const seenByB = (await codesFor(clientB)).map((r) => r.code);
    expect(seenByA).toContain('vip');
    expect(seenByA).toContain('customer_request');
    expect(seenByB).not.toContain('vip');
    expect(seenByB).toContain('customer_request');

    await expect(
      withClient(app, clientB, (tx) =>
        tx
          .insertInto('ref.reason_codes')
          .values({
            id: uuidv7(),
            client_id: null,
            category: 'refund',
            code: 'global_x',
            name: 'x',
          })
          .execute(),
      ),
    ).rejects.toThrow(/row-level security/);
  });

  it("check_reason_code stops a row pointing at another client's reason code", async () => {
    const clientA = await createClient(admin);
    const clientB = await createClient(admin);
    const codeOfA = uuidv7();
    await admin
      .insertInto('ref.reason_codes')
      .values({ id: codeOfA, client_id: clientA, category: 'cancel', code: 'only_a', name: 'A' })
      .execute();
    await sql`CREATE TABLE IF NOT EXISTS public.reason_use (client_id bigint, reason_code_id uuid)`.execute(
      admin,
    );
    await sql`DROP TRIGGER IF EXISTS check_reason_code ON public.reason_use`.execute(admin);
    await sql`CREATE TRIGGER check_reason_code BEFORE INSERT ON public.reason_use
      FOR EACH ROW EXECUTE FUNCTION platform.check_reason_code()`.execute(admin);

    await sql`INSERT INTO public.reason_use VALUES (${clientA}, ${codeOfA})`.execute(admin);
    await expect(
      sql`INSERT INTO public.reason_use VALUES (${clientB}, ${codeOfA})`.execute(admin),
    ).rejects.toThrow(/not available to client/);
  });
});
