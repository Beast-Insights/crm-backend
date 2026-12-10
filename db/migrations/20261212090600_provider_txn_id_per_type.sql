-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- squawk-ignore-file ban-drop-constraint, require-concurrent-index-creation
-- (Before launch: the table holds no live traffic, so changing the key in one step locks
-- nothing anyone waits on. After launch, build the indexes CONCURRENTLY first.)
--
-- NMI answers a void (and a capture) with the SALE's transactionid, and a refused void
-- carries it too. Only refunds get a new id. So "one row per provider id" rejected every
-- approved void (found by the sandbox demo). What must hold: one APPROVED row per provider
-- id and payment type, so the same result can't be recorded twice. The plain index finds
-- every row for a provider id (webhooks, the resolver).

ALTER TABLE sales.transactions DROP CONSTRAINT transactions_provider_txn_key;
CREATE UNIQUE INDEX transactions_provider_txn_approved_key ON sales.transactions
  (client_id, provider_account_id, provider_txn_id, transaction_type)
  WHERE status = 'approved' AND provider_txn_id IS NOT NULL;
CREATE INDEX transactions_provider_txn_idx ON sales.transactions
  (client_id, provider_account_id, provider_txn_id)
  WHERE provider_txn_id IS NOT NULL;

-- migrate:down
DROP INDEX sales.transactions_provider_txn_idx;
DROP INDEX sales.transactions_provider_txn_approved_key;
ALTER TABLE sales.transactions ADD CONSTRAINT transactions_provider_txn_key
  UNIQUE (client_id, provider_account_id, provider_txn_id);
