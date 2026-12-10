import { sql } from 'kysely';

import { type Db, type Tx, withClient } from '../../platform/db.js';
import type { Logger } from '../../platform/logger.js';
import { activeClientIds } from '../clients.js';

// Reads platform.events (the outbox) for each consumer, client by client, in commit order.
// Each consumer keeps its position in platform.event_consumers (per client).
//
// Order and safety: events are read by (txid, seq), and only from transactions older than
// every transaction still running (txid < pg_snapshot_xmin). A transaction that commits late
// can't slip in behind the position, so no event is skipped.
// Delivery is at-least-once: the position moves in the same transaction as handle(); work
// sent outside the database (ClickHouse, webhooks) must accept repeats (event id is the key).

export type ConsumerName = 'clickhouse' | 'webhooks' | 'postbacks';

export type EventRow = {
  id: string;
  occurred_at: Date;
  seq: number;
  txid: string;
  event_type: string;
  event_version: number;
  entity_type: string;
  entity_id: string;
  order_id: string | null;
  customer_id: string | null;
  actor_type: string;
  actor_id: string | null;
  request_id: string | null;
  reason_code: string | null;
  payload: Record<string, unknown>;
};

export type Consumer = {
  name: ConsumerName;
  batchSize?: number;
  // Runs inside the client's transaction (RLS set). Throwing rolls back the batch and
  // leaves the position where it was, so the batch is retried on the next run.
  handle: (tx: Tx, clientId: number, events: EventRow[]) => Promise<void>;
};

// Runs one batch for one client. Returns how many events were handled
// (0 also when another worker holds this consumer's position).
export async function consumeBatch(db: Db, consumer: Consumer, clientId: number): Promise<number> {
  return withClient(db, clientId, async (tx) => {
    await tx
      .insertInto('platform.event_consumers')
      .values({ client_id: clientId, name: consumer.name })
      .onConflict((oc) => oc.doNothing())
      .execute();

    const { rows: positions } = await sql<{ last_txid: string | null; last_seq: number }>`
      SELECT last_txid::text AS last_txid, last_seq
        FROM platform.event_consumers
       WHERE client_id = ${clientId} AND name = ${consumer.name}
         FOR UPDATE SKIP LOCKED`.execute(tx);
    const position = positions[0];
    if (!position) {
      return 0;
    }

    const { rows: events } = await sql<EventRow>`
      SELECT id, occurred_at, seq, txid::text AS txid, event_type, event_version, entity_type,
             entity_id, order_id, customer_id, actor_type, actor_id, request_id, reason_code, payload
        FROM platform.events
       WHERE client_id = ${clientId}
         AND (txid, seq) > (${position.last_txid ?? '0'}::xid8, ${position.last_seq})
         AND txid < pg_snapshot_xmin(pg_current_snapshot())
       ORDER BY txid, seq
       LIMIT ${consumer.batchSize ?? 500}`.execute(tx);

    const last = events.at(-1);
    if (!last) {
      return 0;
    }
    await consumer.handle(tx, clientId, events);
    await sql`
      UPDATE platform.event_consumers
         SET last_txid = ${last.txid}::xid8, last_seq = ${last.seq}
       WHERE client_id = ${clientId} AND name = ${consumer.name}`.execute(tx);
    return events.length;
  });
}

// One pass over every active client for every consumer. A failing client is logged and
// skipped; the others continue.
export async function runConsumers(db: Db, log: Logger, consumers: Consumer[]): Promise<void> {
  if (consumers.length === 0) {
    return;
  }
  for (const clientId of await activeClientIds(db)) {
    for (const consumer of consumers) {
      try {
        const handled = await consumeBatch(db, consumer, clientId);
        if (handled > 0) {
          log.debug({ consumer: consumer.name, clientId, handled }, 'events handled');
        }
      } catch (error) {
        log.error({ err: error, consumer: consumer.name, clientId }, 'event consumer failed');
      }
    }
  }
}
