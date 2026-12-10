import type { Ctx } from './context.js';
import type { Tx } from './db.js';
import { uuidv7 } from './ids.js';
import { redact } from './redact.js';

export type NewEvent = {
  eventType: string;
  entityType: string;
  entityId: string;
  orderId?: string;
  customerId?: string;
  reasonCode?: string;
  payload?: Record<string, unknown>;
};

// Writes one platform.events row in the caller's transaction (the outbox).
// The change and its event commit together or not at all.
export async function writeEvent(tx: Tx, ctx: Ctx, event: NewEvent): Promise<string> {
  const id = uuidv7();
  await tx
    .insertInto('platform.events')
    .values({
      client_id: ctx.clientId,
      id,
      event_type: event.eventType,
      entity_type: event.entityType,
      entity_id: event.entityId,
      order_id: event.orderId ?? null,
      customer_id: event.customerId ?? null,
      actor_type: ctx.actor.type,
      actor_id: ctx.actor.id ?? null,
      request_id: ctx.requestId,
      reason_code: event.reasonCode ?? null,
      payload: JSON.stringify(redact(event.payload ?? {})),
    })
    .execute();
  return id;
}
