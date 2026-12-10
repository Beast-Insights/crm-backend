import type { Consumer } from './jobs/event-consumers.js';

// Event consumers the worker runs. Each module that reacts to events adds its consumer here
// (M8 feed → 'clickhouse', webhooks → 'webhooks', M9 affiliates → 'postbacks').
export const CONSUMERS: Consumer[] = [];
