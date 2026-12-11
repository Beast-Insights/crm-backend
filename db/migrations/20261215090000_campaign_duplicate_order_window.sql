-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- squawk-ignore-file constraint-missing-not-valid

-- How long a repeat checkout counts as a duplicate: same customer, campaign and amount while
-- an earlier order is pending or paid is refused (DUPLICATE_ORDER), so a double submit can't
-- charge twice. NMI's own duplicate rule no longer catches it once "Include Order ID" is on
-- (docs/PAYMENTS.md). 0 turns the check off. Default 20 minutes, NMI's old window.
ALTER TABLE catalog.campaigns
  ADD COLUMN duplicate_order_window_seconds int NOT NULL DEFAULT 1200,
  ADD CONSTRAINT campaigns_duplicate_order_window_check
    CHECK (duplicate_order_window_seconds BETWEEN 0 AND 86400);

-- migrate:down
ALTER TABLE catalog.campaigns
  DROP CONSTRAINT campaigns_duplicate_order_window_check,
  DROP COLUMN duplicate_order_window_seconds;
