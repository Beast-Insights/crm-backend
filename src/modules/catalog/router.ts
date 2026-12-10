import { Router } from 'express';

import { requireScope } from '../../api/middleware/auth.js';
import { registry } from '../../api/openapi.js';
import { ctxOf } from '../../api/types.js';
import type { Db } from '../../platform/db.js';
import { CampaignListResponse } from './schemas.js';
import { listCampaigns } from './service.js';

registry.registerPath({
  method: 'get',
  path: '/v1/campaigns',
  summary: 'List active campaigns with their offers and prices',
  tags: ['Catalog'],
  responses: {
    200: {
      description: 'Campaigns',
      content: { 'application/json': { schema: CampaignListResponse } },
    },
  },
});

export function catalogRouter(db: Db): Router {
  const router = Router();
  router.get('/v1/campaigns', requireScope('catalog:read'), async (req, res) => {
    const campaigns = await listCampaigns(db, ctxOf(req));
    res.json({ object: 'list', data: campaigns });
  });
  return router;
}
