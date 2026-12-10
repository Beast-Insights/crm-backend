import type { Ctx } from './context.js';
import type { Tx } from './db.js';

// Called in the same transaction that writes the charge row, BEFORE the charge is sent.
// From here on, a repeat of the request never re-runs: it waits for the result instead
// (docs/PAYMENTS.md, "never charge twice").
export async function markChargeSent(tx: Tx, ctx: Ctx, transactionId: string): Promise<void> {
  if (!ctx.idempotencyKey) {
    return;
  }
  await tx
    .updateTable('platform.idempotency_keys')
    .set({ recovery_point: 'charge_sent', current_transaction_id: transactionId })
    .where('client_id', '=', ctx.clientId)
    .where('idempotency_key', '=', ctx.idempotencyKey)
    .execute();
}
