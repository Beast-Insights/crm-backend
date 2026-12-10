-- Group roles (NOLOGIN), shared by every CRM database on the server.
-- Privileges are granted per database by the migrations. Each environment gets its own
-- LOGIN users (crm_<env>_api, crm_<env>_worker), and only those users may CONNECT to that
-- environment's database, so a sandbox login can never open the live database.
-- Run once per server by a role with CREATEROLE (npm run db:roles). Safe to re-run.
DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY[
    'crm_app_rw',       -- the API: reads and writes client data, always under RLS
    'crm_app_auth',     -- finds the client from an API key hash or a login (SECURITY DEFINER lookups only)
    'crm_app_webhook',  -- writes inbound webhook messages before the client is known
    'crm_app_worker',   -- background jobs: scheduler, retries, reconciliation, publishers, partitions
    'crm_ops_readonly'  -- people reading data for support and debugging
  ] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('CREATE ROLE %I NOLOGIN', r);
    END IF;
  END LOOP;
END $$;
