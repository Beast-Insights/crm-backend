import { SYNC_DEFAULTS, syncProviderAccounts } from '../../modules/provider-sync/service.js';
import type { Db } from '../../platform/db.js';
import { uuidv7 } from '../../platform/ids.js';
import type { Logger } from '../../platform/logger.js';
import { activeClientIds } from '../clients.js';

// NMI's own records compared with ours (docs/PAYMENTS.md, "Provider sync"). Never sends
// money. One client's failure doesn't stop the others.
export async function syncProvidersForAllClients(
  db: Db,
  log: Logger,
  env: NodeJS.ProcessEnv = process.env,
): Promise<void> {
  for (const clientId of await activeClientIds(db)) {
    const requestId = uuidv7();
    const clientLog = log.child({ clientId, requestId });
    try {
      const summary = await syncProviderAccounts(
        { db, env },
        { clientId, actor: { type: 'system' }, requestId, log: clientLog },
        SYNC_DEFAULTS,
      );
      if (summary.records > 0) {
        clientLog.info(summary, 'provider records synced');
      }
    } catch (error) {
      clientLog.error({ err: error }, 'provider sync failed');
    }
  }
}
