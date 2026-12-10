-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- Fix: access.clients had FORCE RLS, so the SECURITY DEFINER lookups that run as the owner
-- (find_api_key, active_client_ids) saw no clients on servers where the owner is not a
-- superuser (the sandbox). App roles stay isolated by the policy; only the owner is exempt,
-- as on access.api_keys.
ALTER TABLE access.clients NO FORCE ROW LEVEL SECURITY;

-- migrate:down
ALTER TABLE access.clients FORCE ROW LEVEL SECURITY;
