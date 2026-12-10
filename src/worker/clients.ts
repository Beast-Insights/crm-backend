import { sql } from 'kysely';

import type { Db } from '../platform/db.js';

// Worker jobs run per client under RLS; this is the list to loop over.
export async function activeClientIds(db: Db): Promise<number[]> {
  const { rows } = await sql<{ id: number }>`
    SELECT platform.active_client_ids() AS id`.execute(db);
  return rows.map((row) => row.id);
}
