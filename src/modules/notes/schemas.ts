import { z } from 'zod';

import { idOut } from '../../platform/public-id.js';

export const NOTE_ENTITY_TYPES = ['customer', 'order', 'subscription', 'transaction'] as const;

// the id of the thing the note is on: cus_…, ord_…, sub_… or txn_…, matching entity_type
const EntityId = z
  .string()
  .regex(/^(cus|ord|sub|txn)_[0-9a-f]{32}$/, 'A customer, order, subscription or transaction id');

export const CreateNoteBody = z.strictObject({
  entity_type: z.enum(NOTE_ENTITY_TYPES),
  entity_id: EntityId,
  body: z.string().trim().min(1).max(5000),
});
export type CreateNoteBody = z.infer<typeof CreateNoteBody>;

export const ListNotesQuery = z.strictObject({
  entity_type: z.enum(NOTE_ENTITY_TYPES),
  entity_id: EntityId,
});
export type ListNotesQuery = z.infer<typeof ListNotesQuery>;

export const NoteResponse = z.object({
  object: z.literal('note'),
  id: idOut('note'),
  entity_type: z.enum(NOTE_ENTITY_TYPES),
  entity_id: z.string(),
  body: z.string(),
  author: z.object({ type: z.enum(['user', 'api_key']), id: z.string() }),
  created_at: z.iso.datetime(),
});
export type NoteResponse = z.infer<typeof NoteResponse>;

export const NoteListResponse = z.object({
  object: z.literal('list'),
  data: z.array(NoteResponse),
});
