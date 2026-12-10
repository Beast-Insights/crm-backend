import type { Selectable } from 'kysely';

import type { Tx } from '../../platform/db.js';
import type { CrmNotes } from '../../platform/db-types.js';

export type NoteRow = Selectable<CrmNotes>;

export async function insertNote(
  tx: Tx,
  row: {
    client_id: number;
    id: string;
    entity_type: string;
    entity_id: string;
    body: string;
    author_user_id: string | null;
    author_api_key_id: string | null;
  },
): Promise<NoteRow> {
  return tx.insertInto('crm.notes').values(row).returningAll().executeTakeFirstOrThrow();
}

export async function findNotes(
  tx: Tx,
  filter: { entity_type: string; entity_id: string },
): Promise<NoteRow[]> {
  return tx
    .selectFrom('crm.notes')
    .selectAll()
    .where('entity_type', '=', filter.entity_type)
    .where('entity_id', '=', filter.entity_id)
    .orderBy('created_at', 'desc')
    .limit(200)
    .execute();
}
