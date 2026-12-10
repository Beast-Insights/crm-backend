import { z } from 'zod';

export const NOTE_ENTITY_TYPES = ['customer', 'order', 'subscription', 'transaction'] as const;

export const CreateNoteBody = z.strictObject({
  entity_type: z.enum(NOTE_ENTITY_TYPES),
  entity_id: z.uuid(),
  body: z.string().trim().min(1).max(5000),
});
export type CreateNoteBody = z.infer<typeof CreateNoteBody>;

export const ListNotesQuery = z.strictObject({
  entity_type: z.enum(NOTE_ENTITY_TYPES),
  entity_id: z.uuid(),
});
export type ListNotesQuery = z.infer<typeof ListNotesQuery>;

export const NoteResponse = z.object({
  object: z.literal('note'),
  id: z.uuid(),
  entity_type: z.enum(NOTE_ENTITY_TYPES),
  entity_id: z.uuid(),
  body: z.string(),
  author: z.object({ type: z.enum(['user', 'api_key']), id: z.uuid() }),
  created_at: z.iso.datetime(),
});
export type NoteResponse = z.infer<typeof NoteResponse>;

export const NoteListResponse = z.object({
  object: z.literal('list'),
  data: z.array(NoteResponse),
});
