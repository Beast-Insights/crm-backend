import type { Tx } from '../../platform/db.js';

// SQL for __name__ only. No other module imports this file.
// Replace this stub once the migration exists and `npm run db:types` has run.
export function insert__Singular__(
  _tx: Tx,
  _row: { client_id: number; id: string; input: unknown },
): Promise<void> {
  return Promise.reject(new Error('insert__Singular__: write the SQL here'));
}
