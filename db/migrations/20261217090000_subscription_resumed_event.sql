-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- A paused subscription resumed (docs/API-REFERENCE.md §6b). Restarting is for a cancelled
-- or failed one, which already has subscription.restarted.
INSERT INTO ref.event_types (code, entity_type, description) VALUES
  ('subscription.resumed', 'subscription', 'A paused subscription was resumed');

-- migrate:down
DELETE FROM ref.event_types WHERE code = 'subscription.resumed';
