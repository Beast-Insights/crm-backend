-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- Webhooks we send to clients (SCHEMA-SPEC §11 + SCHEMA-V4-CHANGES §8 item 4).
-- The sender itself comes with the module that turns webhooks on; these tables are
-- foundation so every attempt is logged in full from the first one.

CREATE TABLE platform.webhook_endpoints (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  url text NOT NULL,
  event_types text[] NOT NULL DEFAULT '{}',
  -- where the signing secret lives (Key Vault name); the secret itself is never stored here
  secret_ref text NOT NULL,
  api_version text NOT NULL DEFAULT '2026-12-01',
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  CONSTRAINT webhook_endpoints_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT webhook_endpoints_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT webhook_endpoints_status_check CHECK (status IN ('active', 'disabled')),
  CONSTRAINT webhook_endpoints_url_check CHECK (url LIKE 'https://%')
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.webhook_endpoints
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.webhook_endpoints');

-- One row per (endpoint, event): the delivery's current state. Mutable plumbing.
CREATE TABLE platform.webhook_deliveries (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  webhook_endpoint_id uuid NOT NULL,
  event_id uuid NOT NULL,
  event_occurred_at timestamptz NOT NULL,
  event_type text NOT NULL,
  status text NOT NULL DEFAULT 'pending',
  attempt_count int NOT NULL DEFAULT 0,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_status_code int,
  delivered_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT webhook_deliveries_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT webhook_deliveries_endpoint_fkey FOREIGN KEY (client_id, webhook_endpoint_id)
    REFERENCES platform.webhook_endpoints (client_id, id),
  CONSTRAINT webhook_deliveries_endpoint_event_key UNIQUE (client_id, webhook_endpoint_id, event_id),
  CONSTRAINT webhook_deliveries_status_check CHECK (status IN ('pending', 'delivered', 'failed'))
);
CREATE INDEX webhook_deliveries_due_idx ON platform.webhook_deliveries (next_attempt_at)
  WHERE status = 'pending';
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.webhook_deliveries
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.webhook_deliveries');

-- Every attempt, with the full body and headers sent (signature included) and the full answer.
CREATE TABLE platform.webhook_delivery_attempts (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  attempted_at timestamptz NOT NULL DEFAULT now(),
  webhook_delivery_id uuid NOT NULL,
  attempt_no int NOT NULL,
  url text NOT NULL,
  request_headers jsonb,
  request_body jsonb,
  response_status int,
  response_headers jsonb,
  response_body jsonb,
  latency_ms int,
  error text,
  CONSTRAINT webhook_delivery_attempts_pkey PRIMARY KEY (client_id, id, attempted_at),
  CONSTRAINT webhook_delivery_attempts_delivery_fkey FOREIGN KEY (client_id, webhook_delivery_id)
    REFERENCES platform.webhook_deliveries (client_id, id)
) PARTITION BY RANGE (attempted_at);

CREATE TABLE platform.webhook_delivery_attempts_default
  PARTITION OF platform.webhook_delivery_attempts DEFAULT;
SELECT platform.create_monthly_partitions('platform.webhook_delivery_attempts', 3);
CREATE INDEX webhook_delivery_attempts_delivery_idx
  ON platform.webhook_delivery_attempts (client_id, webhook_delivery_id);
SELECT platform.enable_client_rls('platform.webhook_delivery_attempts');
SELECT platform.make_insert_only('platform.webhook_delivery_attempts');

-- migrate:down
DROP TABLE platform.webhook_delivery_attempts;
DROP TABLE platform.webhook_deliveries;
DROP TABLE platform.webhook_endpoints;
