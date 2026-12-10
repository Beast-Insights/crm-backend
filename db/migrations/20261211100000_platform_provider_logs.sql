-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- Every call we make to an outside service, and every message we receive from one
-- (SCHEMA-SPEC §11 + SCHEMA-V4-CHANGES §8). Stored with every parameter, after
-- redaction by src/platform/redact.ts. Written by src/platform/provider-http.ts and
-- src/platform/provider-log.ts only.

-- One row per request we send (NMI, VGS, Beast routing, email, …). Committed in its own
-- transaction BEFORE the call, so a crash can't erase it. The answer is the
-- inbound_messages row with this outbound_request_id; no answer = the call's outcome is unknown.
CREATE TABLE platform.outbound_requests (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  requested_at timestamptz NOT NULL DEFAULT now(),
  request_id text,
  provider_code text NOT NULL,
  provider_account_id uuid,
  operation text NOT NULL,
  transaction_id uuid,
  authentication_id uuid,
  method text NOT NULL,
  url text NOT NULL,
  request_headers jsonb,
  request_body jsonb,
  CONSTRAINT outbound_requests_pkey PRIMARY KEY (client_id, id, requested_at)
) PARTITION BY RANGE (requested_at);

CREATE TABLE platform.outbound_requests_default PARTITION OF platform.outbound_requests DEFAULT;
SELECT platform.create_monthly_partitions('platform.outbound_requests', 3);
CREATE INDEX outbound_requests_client_id_requested_at_idx
  ON platform.outbound_requests (client_id, requested_at);
CREATE INDEX outbound_requests_client_id_transaction_id_idx
  ON platform.outbound_requests (client_id, transaction_id) WHERE transaction_id IS NOT NULL;
SELECT platform.enable_client_rls('platform.outbound_requests');
SELECT platform.make_insert_only('platform.outbound_requests');

-- Every raw message from outside: answers to our calls, webhooks, query pages.
-- client_id is NULL until the account is looked up (a webhook arrives before we know whose it is).
-- Messages that fail the signature check are stored too (signature_verified = false).
CREATE TABLE platform.inbound_messages (
  client_id bigint,
  id uuid NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  provider_code text NOT NULL,
  provider_account_id uuid,
  kind text NOT NULL,
  provider_event_id text,
  signature_verified boolean,
  outbound_request_id uuid,
  transaction_id uuid,
  status_code int,
  headers jsonb,
  remote_ip inet,
  body jsonb,
  latency_ms int,
  error text,
  CONSTRAINT inbound_messages_pkey PRIMARY KEY (id, received_at),
  CONSTRAINT inbound_messages_kind_check
    CHECK (kind IN ('api_response', 'query_page', 'webhook', 'provider_post'))
) PARTITION BY RANGE (received_at);

CREATE TABLE platform.inbound_messages_default PARTITION OF platform.inbound_messages DEFAULT;
SELECT platform.create_monthly_partitions('platform.inbound_messages', 3);
CREATE INDEX inbound_messages_client_id_received_at_idx
  ON platform.inbound_messages (client_id, received_at);
CREATE INDEX inbound_messages_outbound_request_id_idx
  ON platform.inbound_messages (outbound_request_id) WHERE outbound_request_id IS NOT NULL;
CREATE INDEX inbound_messages_provider_event_id_idx
  ON platform.inbound_messages (provider_code, provider_event_id) WHERE provider_event_id IS NOT NULL;

-- Own policy: rows without a client may be written (webhooks before the account lookup).
-- Rows with no client are invisible to app roles; ops can read them (unclaimed_read) to see
-- webhooks we couldn't match to an account.
ALTER TABLE platform.inbound_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE platform.inbound_messages FORCE ROW LEVEL SECURITY;
CREATE POLICY client_isolation ON platform.inbound_messages
  USING (client_id = (SELECT platform.current_client_id()))
  WITH CHECK (client_id IS NULL OR client_id = (SELECT platform.current_client_id()));
CREATE POLICY unclaimed_read ON platform.inbound_messages
  FOR SELECT TO crm_ops_readonly USING (client_id IS NULL);
SELECT platform.make_insert_only('platform.inbound_messages');
GRANT INSERT ON platform.inbound_messages TO crm_app_webhook;

-- Webhook dedupe and processing state. Written only AFTER the signature (or API key) is
-- checked, so a fake message can't block a real one. Mutable plumbing.
CREATE TABLE platform.inbound_receipts (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  provider_code text NOT NULL,
  provider_account_id uuid,
  provider_event_id text NOT NULL,
  inbound_message_id uuid NOT NULL,
  inbound_received_at timestamptz NOT NULL,
  status text NOT NULL DEFAULT 'received',
  attempt_count int NOT NULL DEFAULT 0,
  next_attempt_at timestamptz,
  processed_at timestamptz,
  error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT inbound_receipts_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT inbound_receipts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT inbound_receipts_provider_event_key UNIQUE NULLS NOT DISTINCT
    (client_id, provider_code, provider_account_id, provider_event_id),
  CONSTRAINT inbound_receipts_status_check CHECK (status IN ('received', 'processed', 'failed'))
);
CREATE INDEX inbound_receipts_due_idx ON platform.inbound_receipts (next_attempt_at)
  WHERE status = 'received';
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.inbound_receipts
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.inbound_receipts');

-- migrate:down
DROP TABLE platform.inbound_receipts;
DROP TABLE platform.inbound_messages;
DROP TABLE platform.outbound_requests;
