import type { Logger } from './logger.js';

export type Actor =
  | { type: 'api_key'; id: string }
  | { type: 'user'; id: string }
  | { type: 'system'; id?: undefined };

// Passed to every service call: who is acting, for which client, in which request.
export type Ctx = {
  clientId: number;
  actor: Actor;
  requestId: string;
  log: Logger;
};
