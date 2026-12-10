import { Router } from 'express';

import { requireScope } from '../../api/middleware/auth.js';
import { validate } from '../../api/middleware/validate.js';
import { registry } from '../../api/openapi.js';
import { ctxOf } from '../../api/types.js';
import type { Db } from '../../platform/db.js';
import { CreateNoteBody, ListNotesQuery, NoteListResponse, NoteResponse } from './schemas.js';
import { addNote, listNotes } from './service.js';

registry.registerPath({
  method: 'post',
  path: '/v1/notes',
  summary: 'Add a note to a customer, order, subscription or transaction',
  tags: ['Notes'],
  request: { body: { content: { 'application/json': { schema: CreateNoteBody } } } },
  responses: {
    201: { description: 'The note', content: { 'application/json': { schema: NoteResponse } } },
  },
});

registry.registerPath({
  method: 'get',
  path: '/v1/notes',
  summary: 'List the notes on one entity, newest first',
  tags: ['Notes'],
  request: { query: ListNotesQuery },
  responses: {
    200: { description: 'Notes', content: { 'application/json': { schema: NoteListResponse } } },
  },
});

export function notesRouter(db: Db): Router {
  const router = Router();

  router.post(
    '/v1/notes',
    requireScope('notes:write'),
    validate({ body: CreateNoteBody }),
    async (req, res) => {
      const note = await addNote(db, ctxOf(req), req.valid.body as CreateNoteBody);
      res.status(201).json(note);
    },
  );

  router.get(
    '/v1/notes',
    requireScope('notes:read'),
    validate({ query: ListNotesQuery }),
    async (req, res) => {
      const notes = await listNotes(db, ctxOf(req), req.valid.query as ListNotesQuery);
      res.json({ object: 'list', data: notes });
    },
  );

  return router;
}
