import type { Vgs } from '../../adapters/vgs/vgs.js';
import { REBILL_DEFAULTS, runRebills } from '../../modules/orders/service.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import type { Logger } from '../../platform/logger.js';
import { activeClientIds } from '../clients.js';

// Due subscriptions billed on their saved cards (M7, docs/PAYMENTS.md "Rebills").
// Moves money. One client's failure doesn't stop the others.
export async function runRebillsForAllClients(
  db: Db,
  vgs: Vgs,
  log: Logger,
  env: NodeJS.ProcessEnv = process.env,
): Promise<void> {
  for (const clientId of await activeClientIds(db)) {
    const requestId = uuidv7();
    const clientLog = log.child({ clientId, requestId });
    try {
      const summary = await runRebills(
        { db, vgs, env },
        { clientId, actor: { type: 'system' }, requestId, log: clientLog },
        REBILL_DEFAULTS,
      );
      if (summary.due > 0 || summary.resumed > 0) {
        clientLog.info(summary, 'rebills run');
      }
    } catch (error) {
      clientLog.error({ err: error }, 'rebill run failed');
    }
  }
}
