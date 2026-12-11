-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- squawk-ignore-file constraint-missing-not-valid, require-concurrent-index-creation

-- Settlement batches are built from the provider sync's `settle` actions (docs/PAYMENTS.md,
-- "Settlement batches"). Each batch is checked against our payments; the result is kept here.
ALTER TABLE provider.settlement_batches
  ADD COLUMN match_status text NOT NULL DEFAULT 'unchecked',
  ADD COLUMN our_net_amount bigint,
  ADD COLUMN problems jsonb NOT NULL DEFAULT '[]',
  ADD COLUMN checked_at timestamptz,
  ADD CONSTRAINT settlement_batches_match_status_check
    CHECK (match_status IN ('unchecked', 'matched', 'mismatch'));

-- the settle actions of one batch (partitioned table: no CONCURRENTLY; it is small today)
CREATE INDEX provider_record_actions_batch_idx
  ON provider.provider_record_actions (client_id, batch_ref)
  WHERE batch_ref IS NOT NULL;

CREATE INDEX settlement_batches_settled_on_idx
  ON provider.settlement_batches (client_id, settled_on DESC);

INSERT INTO ref.event_types (code, entity_type, description) VALUES
  ('settlement_batch.recorded', 'settlement_batch', 'A settlement batch was recorded from the provider, and it matches our payments'),
  ('settlement_batch.mismatch', 'settlement_batch', 'A settlement batch disagrees with our payments and needs a person to look');

-- migrate:down
DELETE FROM ref.event_types WHERE code IN ('settlement_batch.recorded', 'settlement_batch.mismatch');
DROP INDEX provider.settlement_batches_settled_on_idx;
DROP INDEX provider.provider_record_actions_batch_idx;
ALTER TABLE provider.settlement_batches
  DROP CONSTRAINT settlement_batches_match_status_check,
  DROP COLUMN checked_at,
  DROP COLUMN problems,
  DROP COLUMN our_net_amount,
  DROP COLUMN match_status;
