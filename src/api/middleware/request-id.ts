import type { RequestHandler } from 'express';

import { uuidv7 } from '../../platform/ids.js';
import type { Logger } from '../../platform/logger.js';

export function requestId(logger: Logger): RequestHandler {
  return (req, res, next) => {
    req.requestId = `req_${uuidv7().replaceAll('-', '')}`;
    req.receivedAt = new Date();
    req.log = logger.child({ requestId: req.requestId });
    req.valid = {};
    res.setHeader('Request-Id', req.requestId);
    next();
  };
}
