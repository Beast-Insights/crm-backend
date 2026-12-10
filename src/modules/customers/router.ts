import { Router } from 'express';

import { requireScope } from '../../api/middleware/auth.js';
import { validate } from '../../api/middleware/validate.js';
import { registry } from '../../api/openapi.js';
import { ctxOf } from '../../api/types.js';
import type { Db } from '../../platform/db.js';
import {
  CustomerIdParams,
  CustomerListResponse,
  CustomerResponse,
  ListCustomersQuery,
} from './schemas.js';
import { getCustomer, listCustomers } from './service.js';

registry.registerPath({
  method: 'get',
  path: '/v1/customers',
  summary: 'Search customers by email, phone, last name, card last 4 or customer number',
  tags: ['Customers'],
  request: { query: ListCustomersQuery },
  responses: {
    200: {
      description: 'Customers',
      content: { 'application/json': { schema: CustomerListResponse } },
    },
  },
});

registry.registerPath({
  method: 'get',
  path: '/v1/customers/{id}',
  summary: 'One customer with addresses and cards',
  tags: ['Customers'],
  request: { params: CustomerIdParams },
  responses: {
    200: {
      description: 'The customer',
      content: { 'application/json': { schema: CustomerResponse } },
    },
  },
});

export function customersRouter(db: Db): Router {
  const router = Router();

  router.get(
    '/v1/customers',
    requireScope('customers:read'),
    validate({ query: ListCustomersQuery }),
    async (req, res) => {
      const customers = await listCustomers(db, ctxOf(req), req.valid.query as ListCustomersQuery);
      res.json({ object: 'list', data: customers });
    },
  );

  router.get(
    '/v1/customers/:id',
    requireScope('customers:read'),
    validate({ params: CustomerIdParams }),
    async (req, res) => {
      const { id } = req.valid.params as { id: string };
      res.json(await getCustomer(db, ctxOf(req), id));
    },
  );

  return router;
}
