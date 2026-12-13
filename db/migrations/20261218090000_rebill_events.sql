-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- The rebill engine (M7 step 3, docs/PAYMENTS.md "Rebills"): a cycle billed, and a declined
-- order charged again (a restart, later a retry) as a new attempt on the same order.
INSERT INTO ref.event_types (code, entity_type, description) VALUES
  ('subscription.rebilled', 'subscription', 'A subscription cycle was billed'),
  ('order.reattempted', 'order', 'A declined order is being charged again, as a new attempt');

-- migrate:down
DELETE FROM ref.event_types WHERE code IN ('subscription.rebilled', 'order.reattempted');
