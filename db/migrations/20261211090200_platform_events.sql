-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- SCHEMA-SPEC §11 platform.events, with the v4 fixes:
--   seq uses a sequence (identity on partitioned tables isn't supported on PG16),
--   a DEFAULT partition catches any row outside the created months,
--   event_consumers keeps one position per consumer AND client.

CREATE SEQUENCE platform.events_seq;

CREATE TABLE platform.events (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  occurred_at timestamptz NOT NULL DEFAULT now(),
  seq bigint NOT NULL DEFAULT nextval('platform.events_seq'),
  txid xid8 NOT NULL DEFAULT pg_current_xact_id(),
  event_type text NOT NULL,
  event_version int NOT NULL DEFAULT 1,
  entity_type text NOT NULL,
  entity_id uuid NOT NULL,
  order_id uuid,
  customer_id uuid,
  actor_type text NOT NULL,
  actor_id uuid,
  request_id text,
  reason_code text,
  payload jsonb NOT NULL DEFAULT '{}',
  CONSTRAINT events_pkey PRIMARY KEY (client_id, id, occurred_at),
  CONSTRAINT events_actor_type_check CHECK (actor_type IN ('user', 'api_key', 'system', 'provider')),
  CONSTRAINT events_payload_check CHECK (jsonb_typeof(payload) = 'object')
) PARTITION BY RANGE (occurred_at);

CREATE TABLE platform.events_default PARTITION OF platform.events DEFAULT;
SELECT platform.create_monthly_partitions('platform.events', 3);

CREATE INDEX events_client_id_entity_idx ON platform.events (client_id, entity_type, entity_id, occurred_at);
CREATE INDEX events_client_id_seq_idx ON platform.events (client_id, seq);

SELECT platform.enable_client_rls('platform.events');
SELECT platform.make_insert_only('platform.events');

CREATE TABLE platform.event_consumers (
  client_id bigint NOT NULL,
  name text NOT NULL,
  last_txid xid8,
  last_seq bigint NOT NULL DEFAULT 0,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT event_consumers_pkey PRIMARY KEY (client_id, name),
  CONSTRAINT event_consumers_name_check CHECK (name IN ('clickhouse', 'webhooks', 'postbacks'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.event_consumers
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.event_consumers');

-- migrate:down
DROP TABLE platform.event_consumers;
DROP TABLE platform.events;
DROP SEQUENCE platform.events_seq;
