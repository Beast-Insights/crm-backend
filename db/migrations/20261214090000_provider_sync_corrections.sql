-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- squawk-ignore-file adding-foreign-key-constraint, constraint-missing-not-valid, require-concurrent-index-creation
-- (Before launch: sales.transactions holds no live traffic. After launch, add the key
-- NOT VALID and validate it separately, and build the index CONCURRENTLY.)
--
-- The provider sync compares NMI's records with ours. A payment's final status never
-- changes (trigger), so when NMI shows a result we recorded wrongly (sandbox order 100003:
-- a void NMI approved, recorded as failed), the sync adds a CORRECTION row with NMI's
-- result, linked to the wrong one. The wrong row stays as it was recorded.
ALTER TABLE sales.transactions ADD COLUMN corrects_transaction_id uuid;
ALTER TABLE sales.transactions ADD CONSTRAINT transactions_corrects_fkey
  FOREIGN KEY (client_id, corrects_transaction_id) REFERENCES sales.transactions (client_id, id);
-- a row is corrected at most once
CREATE UNIQUE INDEX transactions_corrects_key ON sales.transactions (client_id, corrects_transaction_id)
  WHERE corrects_transaction_id IS NOT NULL;

INSERT INTO ref.event_types (code, entity_type, description) VALUES
  ('transaction.corrected', 'transaction', 'The provider sync recorded the provider''s result for a payment we recorded wrongly'),
  ('provider_record.mismatch', 'provider_record', 'The provider''s record disagrees with ours and needs a person to look'),
  -- written since the upsell and blocklist work, not registered then
  ('blocklist.blocked', 'blocklist_entry', 'A charge was refused by the blocklist'),
  ('blocklist.flagged', 'blocklist_entry', 'A charge matched a review entry and went ahead'),
  ('order_item.added', 'order_item', 'An item (an upsell) was added to an order'),
  ('order_item.rejected', 'order_item', 'An item was refused by the blocklist before charging'),
  ('order_item.paid', 'order_item', 'An item was paid'),
  ('order_item.failed', 'order_item', 'An item''s charge was declined or failed');

-- migrate:down
DELETE FROM ref.event_types WHERE code IN ('transaction.corrected', 'provider_record.mismatch',
  'blocklist.blocked', 'blocklist.flagged', 'order_item.added', 'order_item.rejected',
  'order_item.paid', 'order_item.failed');
DROP INDEX sales.transactions_corrects_key;
ALTER TABLE sales.transactions DROP COLUMN corrects_transaction_id;
