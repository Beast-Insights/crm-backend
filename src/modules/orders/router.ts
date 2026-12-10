import { Router } from 'express';

import { requireScope } from '../../api/middleware/auth.js';
import { validate } from '../../api/middleware/validate.js';
import { registry } from '../../api/openapi.js';
import { ctxOf } from '../../api/types.js';
import {
  AddUpsellBody,
  CreateOrderBody,
  ListOrdersQuery,
  OrderIdParams,
  OrderListResponse,
  OrderResponse,
  RefundBody,
  TransactionIdParams,
  VoidBody,
} from './schemas.js';
import {
  addUpsell,
  adjustSale,
  createOrder,
  getOrder,
  listOrders,
  type PaymentsDeps,
} from './service.js';

const orderContent = { 'application/json': { schema: OrderResponse } };

registry.registerPath({
  method: 'post',
  path: '/v1/orders',
  summary: 'Create an order and charge it. Send cards through the card host (VGS inbound route).',
  tags: ['Orders'],
  request: { body: { content: { 'application/json': { schema: CreateOrderBody } } } },
  responses: {
    201: {
      description: 'Processed: read status (a decline is not an HTTP error)',
      content: orderContent,
    },
    202: { description: 'Sent, result not known yet. Do not charge again.', content: orderContent },
  },
});

registry.registerPath({
  method: 'get',
  path: '/v1/orders',
  summary: 'Search orders, newest first',
  tags: ['Orders'],
  request: { query: ListOrdersQuery },
  responses: {
    200: { description: 'Orders', content: { 'application/json': { schema: OrderListResponse } } },
  },
});

registry.registerPath({
  method: 'get',
  path: '/v1/orders/{id}',
  summary: 'One order with its items and transactions',
  tags: ['Orders'],
  request: { params: OrderIdParams },
  responses: { 200: { description: 'The order', content: orderContent } },
});

registry.registerPath({
  method: 'post',
  path: '/v1/orders/{id}/upsells',
  summary:
    "Add an upsell to a paid order and charge it on the order's saved card (no card details sent)",
  tags: ['Orders'],
  request: {
    params: OrderIdParams,
    body: { content: { 'application/json': { schema: AddUpsellBody } } },
  },
  responses: {
    201: {
      description:
        "Processed: read the new item's status (paid, failed, or cancelled by the blocklist)",
      content: orderContent,
    },
    202: { description: 'Sent, result not known yet. Do not charge again.', content: orderContent },
  },
});

registry.registerPath({
  method: 'post',
  path: '/v1/transactions/{id}/refund',
  summary: 'Refund an approved sale, in full or in part',
  tags: ['Refunds'],
  request: {
    params: TransactionIdParams,
    body: { content: { 'application/json': { schema: RefundBody } } },
  },
  responses: {
    201: { description: 'The order after the refund', content: orderContent },
    202: { description: 'Sent, result not known yet', content: orderContent },
  },
});

registry.registerPath({
  method: 'post',
  path: '/v1/transactions/{id}/void',
  summary: 'Cancel an approved sale before it settles',
  tags: ['Refunds'],
  request: {
    params: TransactionIdParams,
    body: { content: { 'application/json': { schema: VoidBody } } },
  },
  responses: {
    201: { description: 'The order after the void', content: orderContent },
    202: { description: 'Sent, result not known yet', content: orderContent },
  },
});

export function ordersRouter(deps: PaymentsDeps): Router {
  const router = Router();

  router.post(
    '/v1/orders',
    requireScope('orders:write'),
    validate({ body: CreateOrderBody }),
    async (req, res) => {
      const { httpStatus, order } = await createOrder(
        deps,
        ctxOf(req),
        req.valid.body as CreateOrderBody,
      );
      res.status(httpStatus).json(order);
    },
  );

  router.get(
    '/v1/orders',
    requireScope('orders:read'),
    validate({ query: ListOrdersQuery }),
    async (req, res) => {
      const orders = await listOrders(deps.db, ctxOf(req), req.valid.query as ListOrdersQuery);
      res.json({ object: 'list', data: orders });
    },
  );

  router.get(
    '/v1/orders/:id',
    requireScope('orders:read'),
    validate({ params: OrderIdParams }),
    async (req, res) => {
      const { id } = req.valid.params as { id: string };
      res.json(await getOrder(deps.db, ctxOf(req), id));
    },
  );

  router.post(
    '/v1/orders/:id/upsells',
    requireScope('orders:write'),
    validate({ params: OrderIdParams, body: AddUpsellBody }),
    async (req, res) => {
      const { id } = req.valid.params as { id: string };
      const { httpStatus, order } = await addUpsell(
        deps,
        ctxOf(req),
        id,
        req.valid.body as AddUpsellBody,
      );
      res.status(httpStatus).json(order);
    },
  );

  router.post(
    '/v1/transactions/:id/refund',
    requireScope('refunds:write'),
    validate({ params: TransactionIdParams, body: RefundBody }),
    async (req, res) => {
      const { id } = req.valid.params as { id: string };
      const { httpStatus, order } = await adjustSale(
        deps,
        ctxOf(req),
        'refund',
        id,
        req.valid.body as RefundBody,
      );
      res.status(httpStatus).json(order);
    },
  );

  router.post(
    '/v1/transactions/:id/void',
    requireScope('refunds:write'),
    validate({ params: TransactionIdParams, body: VoidBody }),
    async (req, res) => {
      const { id } = req.valid.params as { id: string };
      const { httpStatus, order } = await adjustSale(
        deps,
        ctxOf(req),
        'void',
        id,
        req.valid.body as VoidBody,
      );
      res.status(httpStatus).json(order);
    },
  );

  return router;
}
