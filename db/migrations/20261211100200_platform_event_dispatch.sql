-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- What the worker needs to read events per client (src/worker/jobs/event-consumers.ts).

-- Consumers read in commit order: (txid, seq), only from transactions older than every
-- running one, so an event committed late is never skipped.
-- Partitioned parents can't be indexed CONCURRENTLY; the table is still empty everywhere.
-- squawk-ignore require-concurrent-index-creation
CREATE INDEX events_client_id_txid_seq_idx ON platform.events (client_id, txid, seq);

-- The worker runs per client under RLS, so it needs the list of clients first.
-- Returns ids only.
CREATE FUNCTION platform.active_client_ids()
  RETURNS SETOF bigint
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
  AS $$ SELECT id FROM access.clients WHERE status = 'active' ORDER BY id $$;
REVOKE ALL ON FUNCTION platform.active_client_ids() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION platform.active_client_ids() TO crm_app_worker;

-- migrate:down
DROP FUNCTION platform.active_client_ids();
DROP INDEX platform.events_client_id_txid_seq_idx;
