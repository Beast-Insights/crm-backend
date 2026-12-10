import pg from 'pg';
import { afterAll, beforeAll, describe, expect, inject, it } from 'vitest';

import { type Db, withClient } from '../../src/platform/db.js';
import { writeEvent } from '../../src/platform/events.js';
import { uuidv7 } from '../../src/platform/ids.js';
import { createLogger } from '../../src/platform/logger.js';
import { activeClientIds } from '../../src/worker/clients.js';
import {
  consumeBatch,
  type Consumer,
  type EventRow,
} from '../../src/worker/jobs/event-consumers.js';
import { adminDb, appDb, createClient } from '../setup/factories.js';

describe('event consumers', () => {
  let app: Db;
  let admin: Db;
  const log = createLogger('silent');

  beforeAll(() => {
    app = appDb();
    admin = adminDb();
  });
  afterAll(async () => {
    await app.destroy();
    await admin.destroy();
  });

  async function addEvent(clientId: number, entityType = 'note'): Promise<string> {
    return withClient(app, clientId, (tx) =>
      writeEvent(
        tx,
        { clientId, actor: { type: 'system' }, requestId: 'req_test', log },
        { eventType: 'note.created', entityType, entityId: uuidv7() },
      ),
    );
  }

  function collector(): Consumer & { seen: EventRow[] } {
    const seen: EventRow[] = [];
    return {
      name: 'clickhouse',
      seen,
      handle: (_tx, _clientId, events) => {
        seen.push(...events);
        return Promise.resolve();
      },
    };
  }

  // Reads until `count` events have arrived. The cut-off is the oldest open transaction on
  // the whole server, and other test files run in parallel, so events may come in batches.
  async function drain(consumer: Consumer & { seen: EventRow[] }, clientId: number, count: number) {
    await expect
      .poll(
        async () => {
          await consumeBatch(app, consumer, clientId);
          return consumer.seen.length;
        },
        { timeout: 5_000 },
      )
      .toBe(count);
  }

  it('lists active clients for the worker', async () => {
    const clientId = await createClient(admin);
    expect(await activeClientIds(app)).toContain(clientId);
  });

  it('hands each event over once, in order, per client', async () => {
    const clientA = await createClient(admin);
    const clientB = await createClient(admin);
    const first = await addEvent(clientA);
    const second = await addEvent(clientA);
    await addEvent(clientB);

    const consumer = collector();
    await drain(consumer, clientA, 2);
    expect(consumer.seen.map((e) => e.id)).toEqual([first, second]);
    expect(await consumeBatch(app, consumer, clientA)).toBe(0);

    const third = await addEvent(clientA);
    await drain(consumer, clientA, 3);
    expect(consumer.seen.map((e) => e.id)).toEqual([first, second, third]);
  });

  it('keeps the position when the handler fails, so the batch is retried', async () => {
    const clientId = await createClient(admin);
    const id = await addEvent(clientId);
    const failing: Consumer = {
      name: 'clickhouse',
      handle: () => Promise.reject(new Error('down')),
    };
    await expect
      .poll(
        () =>
          consumeBatch(app, failing, clientId).then(
            () => 'handled',
            (error: unknown) => (error as Error).message,
          ),
        { timeout: 5_000 },
      )
      .toBe('down');

    const consumer = collector();
    await drain(consumer, clientId, 1);
    expect(consumer.seen[0]?.id).toBe(id);
  });

  it('never skips an event from a transaction that commits late', async () => {
    const clientId = await createClient(admin);
    const late = new pg.Client({ connectionString: inject('adminDatabaseUrl') });
    await late.connect();
    try {
      await late.query('BEGIN');
      await late.query(`SELECT set_config('app.client_id', $1, true)`, [String(clientId)]);
      const lateId = uuidv7();
      await late.query(
        `INSERT INTO platform.events (client_id, id, event_type, entity_type, entity_id, actor_type)
         VALUES ($1, $2, 'note.created', 'note', $3, 'system')`,
        [clientId, lateId, uuidv7()],
      );
      // an event committed after the late transaction started
      const early = await addEvent(clientId);

      const consumer = collector();
      // the late transaction is still open, so nothing after its start is handed over yet
      expect(await consumeBatch(app, consumer, clientId)).toBe(0);

      await late.query('COMMIT');
      // the cut-off is the oldest open transaction on the server (other test files run
      // in parallel), so wait for it like the worker does on its next pass
      await drain(consumer, clientId, 2);
      expect(consumer.seen.map((e) => e.id)).toEqual([lateId, early]);
    } finally {
      await late.end();
    }
  });
});
