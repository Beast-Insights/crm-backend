import { Router } from 'express';

import { requireScope } from '../../api/middleware/auth.js';
import { validate } from '../../api/middleware/validate.js';
import { registry } from '../../api/openapi.js';
import { ctxOf } from '../../api/types.js';
import type { Db } from '../../platform/db.js';
import { Create__Singular__Body, __Singular__Response } from './schemas.js';
import { create__Singular__ } from './service.js';

registry.registerPath({
  method: 'post',
  path: '/v1/__name__',
  summary: 'Create a __singular__',
  tags: ['__Name__'],
  request: { body: { content: { 'application/json': { schema: Create__Singular__Body } } } },
  responses: {
    201: { description: 'The __singular__', content: { 'application/json': { schema: __Singular__Response } } },
  },
});

export function __camel__Router(db: Db): Router {
  const router = Router();
  router.post(
    '/v1/__name__',
    requireScope('__name__:write'),
    validate({ body: Create__Singular__Body }),
    async (req, res) => {
      res.status(201).json(await create__Singular__(db, ctxOf(req), req.valid.body as Create__Singular__Body));
    },
  );
  return router;
}
