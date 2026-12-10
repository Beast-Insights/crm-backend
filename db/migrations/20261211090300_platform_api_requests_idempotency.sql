-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- Every call to our API, with every parameter (Bhautik, 10 Dec; SCHEMA-V4-CHANGES §8).
-- Bodies and headers are stored after redaction by src/platform/redact.ts.
-- client_id is NULL when the call was rejected before the client was known (e.g. 401).

CREATE TABLE platform.api_requests (
  client_id bigint,
  id uuid NOT NULL,
  received_at timestamptz NOT NULL,
  request_id text NOT NULL,
  api_key_id uuid,
  user_id uuid,
  method text NOT NULL,
  path text NOT NULL,
  route text,
  api_version text,
  ip inet,
  idempotency_key text,
  query jsonb,
  request_headers jsonb,
  request_body jsonb,
  response_code int NOT NULL,
  response_headers jsonb,
  response_body jsonb,
  error_code text,
  latency_ms int NOT NULL,
  CONSTRAINT api_requests_pkey PRIMARY KEY (id, received_at)
) PARTITION BY RANGE (received_at);

CREATE TABLE platform.api_requests_default PARTITION OF platform.api_requests DEFAULT;
SELECT platform.create_monthly_partitions('platform.api_requests', 3);
CREATE INDEX api_requests_client_id_received_at_idx ON platform.api_requests (client_id, received_at);
CREATE INDEX api_requests_request_id_idx ON platform.api_requests (request_id);

ALTER TABLE platform.api_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE platform.api_requests FORCE ROW LEVEL SECURITY;
CREATE POLICY client_isolation ON platform.api_requests
  USING (client_id = (SELECT platform.current_client_id()))
  WITH CHECK (client_id IS NULL OR client_id = (SELECT platform.current_client_id()));
SELECT platform.make_insert_only('platform.api_requests');

-- SCHEMA-SPEC §11 + v4: current_transaction_id says which charge attempt was in flight.
CREATE TABLE platform.idempotency_keys (
  client_id bigint NOT NULL,
  idempotency_key text NOT NULL,
  api_key_id uuid,
  request_method text NOT NULL,
  request_path text NOT NULL,
  request_hash text NOT NULL,
  recovery_point text NOT NULL DEFAULT 'started',
  current_transaction_id uuid,
  locked_at timestamptz,
  response_code int,
  response_body jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT idempotency_keys_pkey PRIMARY KEY (client_id, idempotency_key),
  CONSTRAINT idempotency_keys_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT idempotency_keys_recovery_point_check
    CHECK (recovery_point IN ('started', 'charge_sent', 'finished'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.idempotency_keys
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.idempotency_keys');
-- kept 7 days, then deleted by the worker (one of the listed delete exceptions)
GRANT DELETE ON platform.idempotency_keys TO crm_app_worker;

-- migrate:down
DROP TABLE platform.idempotency_keys;
DROP TABLE platform.api_requests;
