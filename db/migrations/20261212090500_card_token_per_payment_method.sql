-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- squawk-ignore-file ban-drop-constraint, disallowed-unique-constraint, require-concurrent-index-creation
-- (Before launch: the table holds no live traffic, so changing the key in one step locks
-- nothing anyone waits on. After launch, build the index CONCURRENTLY first.)
--
-- A vault gives the same card the same alias, so one card used by two customers (a family,
-- one buyer with two emails) has the same token under two payment methods. The spec's key
-- (client, provider, account, token) made the second customer's order fail. The token is now
-- unique per payment method; the plain index keeps "which cards use this alias" fast.

ALTER TABLE crm.payment_method_tokens DROP CONSTRAINT payment_method_tokens_token_key;
ALTER TABLE crm.payment_method_tokens ADD CONSTRAINT payment_method_tokens_token_key
  UNIQUE NULLS NOT DISTINCT (client_id, payment_method_id, provider_code, provider_account_id, token);
CREATE INDEX payment_method_tokens_token_idx ON crm.payment_method_tokens (client_id, provider_code, token);

-- migrate:down
DROP INDEX crm.payment_method_tokens_token_idx;
ALTER TABLE crm.payment_method_tokens DROP CONSTRAINT payment_method_tokens_token_key;
ALTER TABLE crm.payment_method_tokens ADD CONSTRAINT payment_method_tokens_token_key
  UNIQUE NULLS NOT DISTINCT (client_id, provider_code, provider_account_id, token);
