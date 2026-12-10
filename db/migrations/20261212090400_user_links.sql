-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- squawk-ignore-file constraint-missing-not-valid, adding-foreign-key-constraint, ban-drop-constraint
-- (Before launch: the tables altered here hold no live traffic, so adding a validated
-- constraint in one step locks nothing anyone waits on. After launch, use NOT VALID +
-- VALIDATE in separate migrations.)
-- Now that access.users exists, the "done by a team member" columns point at it.
-- Log tables (api_requests, events) keep the id without an FK: they are partitioned
-- evidence and must accept any row.

ALTER TABLE access.api_keys ADD CONSTRAINT api_keys_created_by_user_fkey
  FOREIGN KEY (client_id, created_by_user_id) REFERENCES access.users (client_id, id);

ALTER TABLE crm.notes ADD CONSTRAINT notes_author_user_fkey
  FOREIGN KEY (client_id, author_user_id) REFERENCES access.users (client_id, id);

ALTER TABLE crm.blocklist_entries ADD CONSTRAINT blocklist_entries_created_by_user_fkey
  FOREIGN KEY (client_id, created_by_user_id) REFERENCES access.users (client_id, id);

ALTER TABLE sales.orders ADD CONSTRAINT orders_created_by_user_fkey
  FOREIGN KEY (client_id, created_by_user_id) REFERENCES access.users (client_id, id);

ALTER TABLE sales.transactions ADD CONSTRAINT transactions_actor_user_fkey
  FOREIGN KEY (client_id, actor_user_id) REFERENCES access.users (client_id, id);

ALTER TABLE platform.import_batches ADD CONSTRAINT import_batches_created_by_user_fkey
  FOREIGN KEY (client_id, created_by_user_id) REFERENCES access.users (client_id, id);

-- migrate:down
ALTER TABLE platform.import_batches DROP CONSTRAINT import_batches_created_by_user_fkey;
ALTER TABLE sales.transactions DROP CONSTRAINT transactions_actor_user_fkey;
ALTER TABLE sales.orders DROP CONSTRAINT orders_created_by_user_fkey;
ALTER TABLE crm.blocklist_entries DROP CONSTRAINT blocklist_entries_created_by_user_fkey;
ALTER TABLE crm.notes DROP CONSTRAINT notes_author_user_fkey;
ALTER TABLE access.api_keys DROP CONSTRAINT api_keys_created_by_user_fkey;
