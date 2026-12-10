-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- SCHEMA-SPEC §2. access.clients is the client itself (id = the Beast client id).

CREATE TABLE access.clients (
  id bigint NOT NULL,
  name text NOT NULL,
  status text NOT NULL DEFAULT 'active',
  reporting_timezone text NOT NULL DEFAULT 'UTC',
  default_currency text NOT NULL DEFAULT 'USD',
  settings jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deactivated_at timestamptz,
  CONSTRAINT clients_pkey PRIMARY KEY (id),
  CONSTRAINT clients_status_check CHECK (status IN ('active', 'suspended', 'inactive')),
  CONSTRAINT clients_settings_check CHECK (jsonb_typeof(settings) = 'object')
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.clients
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
-- a client sees only its own row
ALTER TABLE access.clients ENABLE ROW LEVEL SECURITY;
ALTER TABLE access.clients FORCE ROW LEVEL SECURITY;
CREATE POLICY client_isolation ON access.clients
  USING (id = (SELECT platform.current_client_id()))
  WITH CHECK (id = (SELECT platform.current_client_id()));

CREATE TABLE access.api_keys (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  name text NOT NULL,
  key_prefix text NOT NULL,
  key_hash text NOT NULL,
  kind text NOT NULL DEFAULT 'client',
  scopes text[] NOT NULL DEFAULT '{}',
  status text NOT NULL DEFAULT 'active',
  environment text NOT NULL,
  allowed_ips cidr[],
  api_version text NOT NULL DEFAULT '2026-12-01',
  rate_limit_per_minute int,
  created_by_user_id uuid,
  last_used_at timestamptz,
  expires_at timestamptz,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  CONSTRAINT api_keys_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT api_keys_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT api_keys_key_hash_key UNIQUE (key_hash),
  CONSTRAINT api_keys_kind_check CHECK (kind IN ('client', 'provider', 'internal')),
  CONSTRAINT api_keys_status_check CHECK (status IN ('active', 'revoked')),
  CONSTRAINT api_keys_environment_check CHECK (environment IN ('sandbox', 'live'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.api_keys
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
-- Not FORCE: the SECURITY DEFINER lookup below runs as the owner and must read across
-- clients. App roles are still isolated by the policy.
SELECT platform.enable_client_rls('access.api_keys', force => false);

-- Finds an active key by its sha256 hash, before the client is known (spec v3.1 app_auth).
-- Returns only what auth needs; reads nothing else.
CREATE FUNCTION platform.find_api_key(p_key_hash text)
  RETURNS TABLE (client_id bigint, api_key_id uuid, scopes text[], environment text, allowed_ips cidr[])
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
  AS $$
    SELECT k.client_id, k.id, k.scopes, k.environment, k.allowed_ips
      FROM access.api_keys k
      JOIN access.clients c ON c.id = k.client_id
     WHERE k.key_hash = p_key_hash
       AND k.status = 'active'
       AND (k.expires_at IS NULL OR k.expires_at > now())
       AND c.status = 'active'
  $$;
REVOKE ALL ON FUNCTION platform.find_api_key(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION platform.find_api_key(text) TO crm_app_auth;

-- migrate:down
DROP FUNCTION platform.find_api_key(text);
DROP TABLE access.api_keys;
DROP TABLE access.clients;
