import { checkPaymentStatuses, STATUS_CHECK_DEFAULTS } from '../../modules/orders/service.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import type { Logger } from '../../platform/logger.js';
import { activeClientIds } from '../clients.js';

// Payments still waiting for an answer: ask NMI and record what happened. Never sends money.
// One client's failure doesn't stop the others.
export async function checkPaymentStatusesForAllClients(
  db: Db,
  log: Logger,
  env: NodeJS.ProcessEnv = process.env,
): Promise<void> {
  for (const clientId of await activeClientIds(db)) {
    const requestId = uuidv7();
    const clientLog = log.child({ clientId, requestId });
    try {
      const summary = await checkPaymentStatuses(
        { db, env },
        { clientId, actor: { type: 'system' }, requestId, log: clientLog },
        STATUS_CHECK_DEFAULTS,
      );
      if (summary.checked > 0) {
        clientLog.info(summary, 'payment statuses checked');
      }
    } catch (error) {
      clientLog.error({ err: error }, 'payment status check failed');
    }
  }
}
