import type { Ctx } from '../../platform/context.js';
import { type Db, withClient } from '../../platform/db.js';
import { writeEvent } from '../../platform/events.js';
import { uuidv7 } from '../../platform/ids.js';
import { findNotes, insertNote, type NoteRow } from './repo.js';
import type { CreateNoteBody, ListNotesQuery, NoteResponse } from './schemas.js';

// The notes module's public interface. Other modules call these functions, never repo.ts.

export async function addNote(db: Db, ctx: Ctx, input: CreateNoteBody): Promise<NoteResponse> {
  const note = await withClient(db, ctx.clientId, async (tx) => {
    const row = await insertNote(tx, {
      client_id: ctx.clientId,
      id: uuidv7(),
      entity_type: input.entity_type,
      entity_id: input.entity_id,
      body: input.body,
      author_user_id: ctx.actor.type === 'user' ? ctx.actor.id : null,
      author_api_key_id: ctx.actor.type === 'api_key' ? ctx.actor.id : null,
    });
    await writeEvent(tx, ctx, {
      eventType: 'note.added',
      entityType: 'note',
      entityId: row.id,
      payload: { entity_type: row.entity_type, entity_id: row.entity_id },
    });
    return row;
  });
  ctx.log.info({ noteId: note.id }, 'note added');
  return toResponse(note);
}

export async function listNotes(db: Db, ctx: Ctx, filter: ListNotesQuery): Promise<NoteResponse[]> {
  const rows = await withClient(db, ctx.clientId, (tx) => findNotes(tx, filter));
  return rows.map(toResponse);
}

function toResponse(row: NoteRow): NoteResponse {
  const author =
    row.author_user_id !== null
      ? { type: 'user' as const, id: row.author_user_id }
      : { type: 'api_key' as const, id: row.author_api_key_id ?? '' };
  return {
    object: 'note',
    id: row.id,
    entity_type: row.entity_type as NoteResponse['entity_type'],
    entity_id: row.entity_id,
    body: row.body,
    author,
    created_at: row.created_at.toISOString(),
  };
}
