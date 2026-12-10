\restrict dbmate

-- Dumped from database version 16.12 (Homebrew)
-- Dumped by pg_dump version 18.1

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: access; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA access;


--
-- Name: catalog; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA catalog;


--
-- Name: crm; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA crm;


--
-- Name: disputes; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA disputes;


--
-- Name: merchant; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA merchant;


--
-- Name: platform; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA platform;


--
-- Name: provider; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA provider;


--
-- Name: ref; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA ref;


--
-- Name: sales; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA sales;


--
-- Name: active_client_ids(); Type: FUNCTION; Schema: platform; Owner: -
--

CREATE FUNCTION platform.active_client_ids() RETURNS SETOF bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$ SELECT id FROM access.clients WHERE status = 'active' ORDER BY id $$;


--
-- Name: check_reason_code(); Type: FUNCTION; Schema: platform; Owner: -
--

CREATE FUNCTION platform.check_reason_code() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
DECLARE
  owner_id bigint;
  found_row boolean;
BEGIN
  IF NEW.reason_code_id IS NULL THEN
    RETURN NEW;
  END IF;
  SELECT true, r.client_id INTO found_row, owner_id FROM ref.reason_codes r WHERE r.id = NEW.reason_code_id;
  IF found_row IS NULL OR (owner_id IS NOT NULL AND owner_id <> NEW.client_id) THEN
    RAISE EXCEPTION 'reason code % is not available to client %', NEW.reason_code_id, NEW.client_id
      USING ERRCODE = 'foreign_key_violation';
  END IF;
  RETURN NEW;
END $$;


--
-- Name: create_monthly_partitions(regclass, integer); Type: FUNCTION; Schema: platform; Owner: -
--

CREATE FUNCTION platform.create_monthly_partitions(parent regclass, months_ahead integer DEFAULT 3) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
DECLARE
  m date;
  part_name text;
  created int := 0;
  parent_schema text;
  parent_table text;
BEGIN
  SELECT n.nspname, c.relname INTO parent_schema, parent_table
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = parent;
  FOR i IN 0..months_ahead LOOP
    m := (date_trunc('month', now() AT TIME ZONE 'UTC') + make_interval(months => i))::date;
    part_name := format('%s_y%sm%s', parent_table, to_char(m, 'YYYY'), to_char(m, 'MM'));
    IF to_regclass(format('%I.%I', parent_schema, part_name)) IS NULL THEN
      EXECUTE format(
        'CREATE TABLE %I.%I PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        parent_schema, part_name, parent,
        (m::timestamp AT TIME ZONE 'UTC'),
        ((m + interval '1 month')::timestamp AT TIME ZONE 'UTC'));
      created := created + 1;
    END IF;
  END LOOP;
  RETURN created;
END $$;


--
-- Name: current_client_id(); Type: FUNCTION; Schema: platform; Owner: -
--

CREATE FUNCTION platform.current_client_id() RETURNS bigint
    LANGUAGE sql STABLE PARALLEL SAFE
    AS $$ SELECT nullif(current_setting('app.client_id', true), '')::bigint $$;


--
-- Name: enable_client_rls(regclass, boolean); Type: FUNCTION; Schema: platform; Owner: -
--

CREATE FUNCTION platform.enable_client_rls(tbl regclass, force boolean DEFAULT true) RETURNS void
    LANGUAGE plpgsql
    AS $$
BEGIN
  EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', tbl);
  IF force THEN
    EXECUTE format('ALTER TABLE %s FORCE ROW LEVEL SECURITY', tbl);
  END IF;
  EXECUTE format(
    'CREATE POLICY client_isolation ON %s USING (client_id = (SELECT platform.current_client_id())) '
    'WITH CHECK (client_id = (SELECT platform.current_client_id()))', tbl);
END $$;


--
-- Name: find_api_key(text); Type: FUNCTION; Schema: platform; Owner: -
--

CREATE FUNCTION platform.find_api_key(p_key_hash text) RETURNS TABLE(client_id bigint, api_key_id uuid, scopes text[], environment text, allowed_ips cidr[])
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
    SELECT k.client_id, k.id, k.scopes, k.environment, k.allowed_ips
      FROM access.api_keys k
      JOIN access.clients c ON c.id = k.client_id
     WHERE k.key_hash = p_key_hash
       AND k.status = 'active'
       AND (k.expires_at IS NULL OR k.expires_at > now())
       AND c.status = 'active'
  $$;


--
-- Name: forbid_change(); Type: FUNCTION; Schema: platform; Owner: -
--

CREATE FUNCTION platform.forbid_change() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION '%.% is insert-only: % is not allowed', TG_TABLE_SCHEMA, TG_TABLE_NAME, TG_OP
    USING ERRCODE = 'restrict_violation';
END $$;


--
-- Name: make_insert_only(regclass); Type: FUNCTION; Schema: platform; Owner: -
--

CREATE FUNCTION platform.make_insert_only(tbl regclass) RETURNS void
    LANGUAGE plpgsql
    AS $$
BEGIN
  EXECUTE format(
    'CREATE TRIGGER forbid_change BEFORE UPDATE OR DELETE ON %s FOR EACH ROW EXECUTE FUNCTION platform.forbid_change()',
    tbl);
END $$;


--
-- Name: set_updated_at(); Type: FUNCTION; Schema: platform; Owner: -
--

CREATE FUNCTION platform.set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: api_keys; Type: TABLE; Schema: access; Owner: -
--

CREATE TABLE access.api_keys (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    name text NOT NULL,
    key_prefix text NOT NULL,
    key_hash text NOT NULL,
    kind text DEFAULT 'client'::text NOT NULL,
    scopes text[] DEFAULT '{}'::text[] NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    environment text NOT NULL,
    allowed_ips cidr[],
    api_version text DEFAULT '2026-12-01'::text NOT NULL,
    rate_limit_per_minute integer,
    created_by_user_id uuid,
    last_used_at timestamp with time zone,
    expires_at timestamp with time zone,
    revoked_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    CONSTRAINT api_keys_environment_check CHECK ((environment = ANY (ARRAY['sandbox'::text, 'live'::text]))),
    CONSTRAINT api_keys_kind_check CHECK ((kind = ANY (ARRAY['client'::text, 'provider'::text, 'internal'::text]))),
    CONSTRAINT api_keys_status_check CHECK ((status = ANY (ARRAY['active'::text, 'revoked'::text])))
);


--
-- Name: clients; Type: TABLE; Schema: access; Owner: -
--

CREATE TABLE access.clients (
    id bigint NOT NULL,
    name text NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    reporting_timezone text DEFAULT 'UTC'::text NOT NULL,
    default_currency text DEFAULT 'USD'::text NOT NULL,
    settings jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT clients_settings_check CHECK ((jsonb_typeof(settings) = 'object'::text)),
    CONSTRAINT clients_status_check CHECK ((status = ANY (ARRAY['active'::text, 'suspended'::text, 'inactive'::text])))
);


--
-- Name: notes; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.notes (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    body text NOT NULL,
    author_user_id uuid,
    author_api_key_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT notes_author_check CHECK ((num_nonnulls(author_user_id, author_api_key_id) = 1)),
    CONSTRAINT notes_body_check CHECK (((length(body) >= 1) AND (length(body) <= 5000))),
    CONSTRAINT notes_entity_type_check CHECK ((entity_type = ANY (ARRAY['customer'::text, 'order'::text, 'subscription'::text, 'transaction'::text])))
);

ALTER TABLE ONLY crm.notes FORCE ROW LEVEL SECURITY;


--
-- Name: api_requests; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.api_requests (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone NOT NULL,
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
    response_code integer NOT NULL,
    response_headers jsonb,
    response_body jsonb,
    error_code text,
    latency_ms integer NOT NULL
)
PARTITION BY RANGE (received_at);

ALTER TABLE ONLY platform.api_requests FORCE ROW LEVEL SECURITY;


--
-- Name: api_requests_default; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.api_requests_default (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone NOT NULL,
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
    response_code integer NOT NULL,
    response_headers jsonb,
    response_body jsonb,
    error_code text,
    latency_ms integer NOT NULL
);


--
-- Name: api_requests_y2026m12; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.api_requests_y2026m12 (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone NOT NULL,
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
    response_code integer NOT NULL,
    response_headers jsonb,
    response_body jsonb,
    error_code text,
    latency_ms integer NOT NULL
);


--
-- Name: api_requests_y2027m01; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.api_requests_y2027m01 (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone NOT NULL,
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
    response_code integer NOT NULL,
    response_headers jsonb,
    response_body jsonb,
    error_code text,
    latency_ms integer NOT NULL
);


--
-- Name: api_requests_y2027m02; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.api_requests_y2027m02 (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone NOT NULL,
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
    response_code integer NOT NULL,
    response_headers jsonb,
    response_body jsonb,
    error_code text,
    latency_ms integer NOT NULL
);


--
-- Name: api_requests_y2027m03; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.api_requests_y2027m03 (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone NOT NULL,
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
    response_code integer NOT NULL,
    response_headers jsonb,
    response_body jsonb,
    error_code text,
    latency_ms integer NOT NULL
);


--
-- Name: event_consumers; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.event_consumers (
    client_id bigint NOT NULL,
    name text NOT NULL,
    last_txid xid8,
    last_seq bigint DEFAULT 0 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT event_consumers_name_check CHECK ((name = ANY (ARRAY['clickhouse'::text, 'webhooks'::text, 'postbacks'::text])))
);

ALTER TABLE ONLY platform.event_consumers FORCE ROW LEVEL SECURITY;


--
-- Name: events_seq; Type: SEQUENCE; Schema: platform; Owner: -
--

CREATE SEQUENCE platform.events_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: events; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.events (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    seq bigint DEFAULT nextval('platform.events_seq'::regclass) NOT NULL,
    txid xid8 DEFAULT pg_current_xact_id() NOT NULL,
    event_type text NOT NULL,
    event_version integer DEFAULT 1 NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    order_id uuid,
    customer_id uuid,
    actor_type text NOT NULL,
    actor_id uuid,
    request_id text,
    reason_code text,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT events_actor_type_check CHECK ((actor_type = ANY (ARRAY['user'::text, 'api_key'::text, 'system'::text, 'provider'::text]))),
    CONSTRAINT events_payload_check CHECK ((jsonb_typeof(payload) = 'object'::text))
)
PARTITION BY RANGE (occurred_at);

ALTER TABLE ONLY platform.events FORCE ROW LEVEL SECURITY;


--
-- Name: events_default; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.events_default (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    seq bigint DEFAULT nextval('platform.events_seq'::regclass) NOT NULL,
    txid xid8 DEFAULT pg_current_xact_id() NOT NULL,
    event_type text NOT NULL,
    event_version integer DEFAULT 1 NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    order_id uuid,
    customer_id uuid,
    actor_type text NOT NULL,
    actor_id uuid,
    request_id text,
    reason_code text,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT events_actor_type_check CHECK ((actor_type = ANY (ARRAY['user'::text, 'api_key'::text, 'system'::text, 'provider'::text]))),
    CONSTRAINT events_payload_check CHECK ((jsonb_typeof(payload) = 'object'::text))
);


--
-- Name: events_y2026m12; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.events_y2026m12 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    seq bigint DEFAULT nextval('platform.events_seq'::regclass) NOT NULL,
    txid xid8 DEFAULT pg_current_xact_id() NOT NULL,
    event_type text NOT NULL,
    event_version integer DEFAULT 1 NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    order_id uuid,
    customer_id uuid,
    actor_type text NOT NULL,
    actor_id uuid,
    request_id text,
    reason_code text,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT events_actor_type_check CHECK ((actor_type = ANY (ARRAY['user'::text, 'api_key'::text, 'system'::text, 'provider'::text]))),
    CONSTRAINT events_payload_check CHECK ((jsonb_typeof(payload) = 'object'::text))
);


--
-- Name: events_y2027m01; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.events_y2027m01 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    seq bigint DEFAULT nextval('platform.events_seq'::regclass) NOT NULL,
    txid xid8 DEFAULT pg_current_xact_id() NOT NULL,
    event_type text NOT NULL,
    event_version integer DEFAULT 1 NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    order_id uuid,
    customer_id uuid,
    actor_type text NOT NULL,
    actor_id uuid,
    request_id text,
    reason_code text,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT events_actor_type_check CHECK ((actor_type = ANY (ARRAY['user'::text, 'api_key'::text, 'system'::text, 'provider'::text]))),
    CONSTRAINT events_payload_check CHECK ((jsonb_typeof(payload) = 'object'::text))
);


--
-- Name: events_y2027m02; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.events_y2027m02 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    seq bigint DEFAULT nextval('platform.events_seq'::regclass) NOT NULL,
    txid xid8 DEFAULT pg_current_xact_id() NOT NULL,
    event_type text NOT NULL,
    event_version integer DEFAULT 1 NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    order_id uuid,
    customer_id uuid,
    actor_type text NOT NULL,
    actor_id uuid,
    request_id text,
    reason_code text,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT events_actor_type_check CHECK ((actor_type = ANY (ARRAY['user'::text, 'api_key'::text, 'system'::text, 'provider'::text]))),
    CONSTRAINT events_payload_check CHECK ((jsonb_typeof(payload) = 'object'::text))
);


--
-- Name: events_y2027m03; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.events_y2027m03 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    seq bigint DEFAULT nextval('platform.events_seq'::regclass) NOT NULL,
    txid xid8 DEFAULT pg_current_xact_id() NOT NULL,
    event_type text NOT NULL,
    event_version integer DEFAULT 1 NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    order_id uuid,
    customer_id uuid,
    actor_type text NOT NULL,
    actor_id uuid,
    request_id text,
    reason_code text,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT events_actor_type_check CHECK ((actor_type = ANY (ARRAY['user'::text, 'api_key'::text, 'system'::text, 'provider'::text]))),
    CONSTRAINT events_payload_check CHECK ((jsonb_typeof(payload) = 'object'::text))
);


--
-- Name: idempotency_keys; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.idempotency_keys (
    client_id bigint NOT NULL,
    idempotency_key text NOT NULL,
    api_key_id uuid,
    request_method text NOT NULL,
    request_path text NOT NULL,
    request_hash text NOT NULL,
    recovery_point text DEFAULT 'started'::text NOT NULL,
    current_transaction_id uuid,
    locked_at timestamp with time zone,
    response_code integer,
    response_body jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT idempotency_keys_recovery_point_check CHECK ((recovery_point = ANY (ARRAY['started'::text, 'charge_sent'::text, 'finished'::text])))
);

ALTER TABLE ONLY platform.idempotency_keys FORCE ROW LEVEL SECURITY;


--
-- Name: inbound_messages; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.inbound_messages (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    provider_code text NOT NULL,
    provider_account_id uuid,
    kind text NOT NULL,
    provider_event_id text,
    signature_verified boolean,
    outbound_request_id uuid,
    transaction_id uuid,
    status_code integer,
    headers jsonb,
    remote_ip inet,
    body jsonb,
    latency_ms integer,
    error text,
    CONSTRAINT inbound_messages_kind_check CHECK ((kind = ANY (ARRAY['api_response'::text, 'query_page'::text, 'webhook'::text, 'provider_post'::text])))
)
PARTITION BY RANGE (received_at);

ALTER TABLE ONLY platform.inbound_messages FORCE ROW LEVEL SECURITY;


--
-- Name: inbound_messages_default; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.inbound_messages_default (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    provider_code text NOT NULL,
    provider_account_id uuid,
    kind text NOT NULL,
    provider_event_id text,
    signature_verified boolean,
    outbound_request_id uuid,
    transaction_id uuid,
    status_code integer,
    headers jsonb,
    remote_ip inet,
    body jsonb,
    latency_ms integer,
    error text,
    CONSTRAINT inbound_messages_kind_check CHECK ((kind = ANY (ARRAY['api_response'::text, 'query_page'::text, 'webhook'::text, 'provider_post'::text])))
);


--
-- Name: inbound_messages_y2026m12; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.inbound_messages_y2026m12 (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    provider_code text NOT NULL,
    provider_account_id uuid,
    kind text NOT NULL,
    provider_event_id text,
    signature_verified boolean,
    outbound_request_id uuid,
    transaction_id uuid,
    status_code integer,
    headers jsonb,
    remote_ip inet,
    body jsonb,
    latency_ms integer,
    error text,
    CONSTRAINT inbound_messages_kind_check CHECK ((kind = ANY (ARRAY['api_response'::text, 'query_page'::text, 'webhook'::text, 'provider_post'::text])))
);


--
-- Name: inbound_messages_y2027m01; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.inbound_messages_y2027m01 (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    provider_code text NOT NULL,
    provider_account_id uuid,
    kind text NOT NULL,
    provider_event_id text,
    signature_verified boolean,
    outbound_request_id uuid,
    transaction_id uuid,
    status_code integer,
    headers jsonb,
    remote_ip inet,
    body jsonb,
    latency_ms integer,
    error text,
    CONSTRAINT inbound_messages_kind_check CHECK ((kind = ANY (ARRAY['api_response'::text, 'query_page'::text, 'webhook'::text, 'provider_post'::text])))
);


--
-- Name: inbound_messages_y2027m02; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.inbound_messages_y2027m02 (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    provider_code text NOT NULL,
    provider_account_id uuid,
    kind text NOT NULL,
    provider_event_id text,
    signature_verified boolean,
    outbound_request_id uuid,
    transaction_id uuid,
    status_code integer,
    headers jsonb,
    remote_ip inet,
    body jsonb,
    latency_ms integer,
    error text,
    CONSTRAINT inbound_messages_kind_check CHECK ((kind = ANY (ARRAY['api_response'::text, 'query_page'::text, 'webhook'::text, 'provider_post'::text])))
);


--
-- Name: inbound_messages_y2027m03; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.inbound_messages_y2027m03 (
    client_id bigint,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    provider_code text NOT NULL,
    provider_account_id uuid,
    kind text NOT NULL,
    provider_event_id text,
    signature_verified boolean,
    outbound_request_id uuid,
    transaction_id uuid,
    status_code integer,
    headers jsonb,
    remote_ip inet,
    body jsonb,
    latency_ms integer,
    error text,
    CONSTRAINT inbound_messages_kind_check CHECK ((kind = ANY (ARRAY['api_response'::text, 'query_page'::text, 'webhook'::text, 'provider_post'::text])))
);


--
-- Name: inbound_receipts; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.inbound_receipts (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    provider_code text NOT NULL,
    provider_account_id uuid,
    provider_event_id text NOT NULL,
    inbound_message_id uuid NOT NULL,
    inbound_received_at timestamp with time zone NOT NULL,
    status text DEFAULT 'received'::text NOT NULL,
    attempt_count integer DEFAULT 0 NOT NULL,
    next_attempt_at timestamp with time zone,
    processed_at timestamp with time zone,
    error text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT inbound_receipts_status_check CHECK ((status = ANY (ARRAY['received'::text, 'processed'::text, 'failed'::text])))
);

ALTER TABLE ONLY platform.inbound_receipts FORCE ROW LEVEL SECURITY;


--
-- Name: outbound_requests; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.outbound_requests (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    request_id text,
    provider_code text NOT NULL,
    provider_account_id uuid,
    operation text NOT NULL,
    transaction_id uuid,
    authentication_id uuid,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb
)
PARTITION BY RANGE (requested_at);

ALTER TABLE ONLY platform.outbound_requests FORCE ROW LEVEL SECURITY;


--
-- Name: outbound_requests_default; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.outbound_requests_default (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    request_id text,
    provider_code text NOT NULL,
    provider_account_id uuid,
    operation text NOT NULL,
    transaction_id uuid,
    authentication_id uuid,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb
);


--
-- Name: outbound_requests_y2026m12; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.outbound_requests_y2026m12 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    request_id text,
    provider_code text NOT NULL,
    provider_account_id uuid,
    operation text NOT NULL,
    transaction_id uuid,
    authentication_id uuid,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb
);


--
-- Name: outbound_requests_y2027m01; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.outbound_requests_y2027m01 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    request_id text,
    provider_code text NOT NULL,
    provider_account_id uuid,
    operation text NOT NULL,
    transaction_id uuid,
    authentication_id uuid,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb
);


--
-- Name: outbound_requests_y2027m02; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.outbound_requests_y2027m02 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    request_id text,
    provider_code text NOT NULL,
    provider_account_id uuid,
    operation text NOT NULL,
    transaction_id uuid,
    authentication_id uuid,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb
);


--
-- Name: outbound_requests_y2027m03; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.outbound_requests_y2027m03 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    request_id text,
    provider_code text NOT NULL,
    provider_account_id uuid,
    operation text NOT NULL,
    transaction_id uuid,
    authentication_id uuid,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb
);


--
-- Name: webhook_deliveries; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.webhook_deliveries (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    webhook_endpoint_id uuid NOT NULL,
    event_id uuid NOT NULL,
    event_occurred_at timestamp with time zone NOT NULL,
    event_type text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    attempt_count integer DEFAULT 0 NOT NULL,
    next_attempt_at timestamp with time zone DEFAULT now() NOT NULL,
    last_status_code integer,
    delivered_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT webhook_deliveries_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'delivered'::text, 'failed'::text])))
);

ALTER TABLE ONLY platform.webhook_deliveries FORCE ROW LEVEL SECURITY;


--
-- Name: webhook_delivery_attempts; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.webhook_delivery_attempts (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    webhook_delivery_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb,
    response_status integer,
    response_headers jsonb,
    response_body jsonb,
    latency_ms integer,
    error text
)
PARTITION BY RANGE (attempted_at);

ALTER TABLE ONLY platform.webhook_delivery_attempts FORCE ROW LEVEL SECURITY;


--
-- Name: webhook_delivery_attempts_default; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.webhook_delivery_attempts_default (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    webhook_delivery_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb,
    response_status integer,
    response_headers jsonb,
    response_body jsonb,
    latency_ms integer,
    error text
);


--
-- Name: webhook_delivery_attempts_y2026m12; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.webhook_delivery_attempts_y2026m12 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    webhook_delivery_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb,
    response_status integer,
    response_headers jsonb,
    response_body jsonb,
    latency_ms integer,
    error text
);


--
-- Name: webhook_delivery_attempts_y2027m01; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.webhook_delivery_attempts_y2027m01 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    webhook_delivery_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb,
    response_status integer,
    response_headers jsonb,
    response_body jsonb,
    latency_ms integer,
    error text
);


--
-- Name: webhook_delivery_attempts_y2027m02; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.webhook_delivery_attempts_y2027m02 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    webhook_delivery_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb,
    response_status integer,
    response_headers jsonb,
    response_body jsonb,
    latency_ms integer,
    error text
);


--
-- Name: webhook_delivery_attempts_y2027m03; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.webhook_delivery_attempts_y2027m03 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    webhook_delivery_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    url text NOT NULL,
    request_headers jsonb,
    request_body jsonb,
    response_status integer,
    response_headers jsonb,
    response_body jsonb,
    latency_ms integer,
    error text
);


--
-- Name: webhook_endpoints; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.webhook_endpoints (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    url text NOT NULL,
    event_types text[] DEFAULT '{}'::text[] NOT NULL,
    secret_ref text NOT NULL,
    api_version text DEFAULT '2026-12-01'::text NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    CONSTRAINT webhook_endpoints_status_check CHECK ((status = ANY (ARRAY['active'::text, 'disabled'::text]))),
    CONSTRAINT webhook_endpoints_url_check CHECK ((url ~~ 'https://%'::text))
);

ALTER TABLE ONLY platform.webhook_endpoints FORCE ROW LEVEL SECURITY;


--
-- Name: schema_migrations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schema_migrations (
    version character varying NOT NULL
);


--
-- Name: countries; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.countries (
    code text NOT NULL,
    name text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT countries_code_check CHECK ((code ~ '^[A-Z]{2}$'::text))
);


--
-- Name: currencies; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.currencies (
    code text NOT NULL,
    name text NOT NULL,
    minor_units smallint NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT currencies_code_check CHECK ((code ~ '^[A-Z]{3}$'::text)),
    CONSTRAINT currencies_minor_units_check CHECK ((minor_units = ANY (ARRAY[0, 2, 3, 4])))
);


--
-- Name: reason_codes; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.reason_codes (
    id uuid NOT NULL,
    client_id bigint,
    category text NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT reason_codes_category_check CHECK ((category = ANY (ARRAY['refund'::text, 'void'::text, 'cancel'::text, 'pause'::text, 'restart'::text, 'retry'::text, 'block'::text, 'date_change'::text, 'blocklist'::text, 'reject'::text, 'reship'::text, 'return'::text]))),
    CONSTRAINT reason_codes_code_check CHECK ((code ~ '^[a-z][a-z0-9_]*$'::text))
);


--
-- Name: api_requests_default; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests ATTACH PARTITION platform.api_requests_default DEFAULT;


--
-- Name: api_requests_y2026m12; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests ATTACH PARTITION platform.api_requests_y2026m12 FOR VALUES FROM ('2026-12-01 05:30:00+05:30') TO ('2027-01-01 05:30:00+05:30');


--
-- Name: api_requests_y2027m01; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests ATTACH PARTITION platform.api_requests_y2027m01 FOR VALUES FROM ('2027-01-01 05:30:00+05:30') TO ('2027-02-01 05:30:00+05:30');


--
-- Name: api_requests_y2027m02; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests ATTACH PARTITION platform.api_requests_y2027m02 FOR VALUES FROM ('2027-02-01 05:30:00+05:30') TO ('2027-03-01 05:30:00+05:30');


--
-- Name: api_requests_y2027m03; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests ATTACH PARTITION platform.api_requests_y2027m03 FOR VALUES FROM ('2027-03-01 05:30:00+05:30') TO ('2027-04-01 05:30:00+05:30');


--
-- Name: events_default; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events ATTACH PARTITION platform.events_default DEFAULT;


--
-- Name: events_y2026m12; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events ATTACH PARTITION platform.events_y2026m12 FOR VALUES FROM ('2026-12-01 05:30:00+05:30') TO ('2027-01-01 05:30:00+05:30');


--
-- Name: events_y2027m01; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events ATTACH PARTITION platform.events_y2027m01 FOR VALUES FROM ('2027-01-01 05:30:00+05:30') TO ('2027-02-01 05:30:00+05:30');


--
-- Name: events_y2027m02; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events ATTACH PARTITION platform.events_y2027m02 FOR VALUES FROM ('2027-02-01 05:30:00+05:30') TO ('2027-03-01 05:30:00+05:30');


--
-- Name: events_y2027m03; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events ATTACH PARTITION platform.events_y2027m03 FOR VALUES FROM ('2027-03-01 05:30:00+05:30') TO ('2027-04-01 05:30:00+05:30');


--
-- Name: inbound_messages_default; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages ATTACH PARTITION platform.inbound_messages_default DEFAULT;


--
-- Name: inbound_messages_y2026m12; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages ATTACH PARTITION platform.inbound_messages_y2026m12 FOR VALUES FROM ('2026-12-01 05:30:00+05:30') TO ('2027-01-01 05:30:00+05:30');


--
-- Name: inbound_messages_y2027m01; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages ATTACH PARTITION platform.inbound_messages_y2027m01 FOR VALUES FROM ('2027-01-01 05:30:00+05:30') TO ('2027-02-01 05:30:00+05:30');


--
-- Name: inbound_messages_y2027m02; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages ATTACH PARTITION platform.inbound_messages_y2027m02 FOR VALUES FROM ('2027-02-01 05:30:00+05:30') TO ('2027-03-01 05:30:00+05:30');


--
-- Name: inbound_messages_y2027m03; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages ATTACH PARTITION platform.inbound_messages_y2027m03 FOR VALUES FROM ('2027-03-01 05:30:00+05:30') TO ('2027-04-01 05:30:00+05:30');


--
-- Name: outbound_requests_default; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests ATTACH PARTITION platform.outbound_requests_default DEFAULT;


--
-- Name: outbound_requests_y2026m12; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests ATTACH PARTITION platform.outbound_requests_y2026m12 FOR VALUES FROM ('2026-12-01 05:30:00+05:30') TO ('2027-01-01 05:30:00+05:30');


--
-- Name: outbound_requests_y2027m01; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests ATTACH PARTITION platform.outbound_requests_y2027m01 FOR VALUES FROM ('2027-01-01 05:30:00+05:30') TO ('2027-02-01 05:30:00+05:30');


--
-- Name: outbound_requests_y2027m02; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests ATTACH PARTITION platform.outbound_requests_y2027m02 FOR VALUES FROM ('2027-02-01 05:30:00+05:30') TO ('2027-03-01 05:30:00+05:30');


--
-- Name: outbound_requests_y2027m03; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests ATTACH PARTITION platform.outbound_requests_y2027m03 FOR VALUES FROM ('2027-03-01 05:30:00+05:30') TO ('2027-04-01 05:30:00+05:30');


--
-- Name: webhook_delivery_attempts_default; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts ATTACH PARTITION platform.webhook_delivery_attempts_default DEFAULT;


--
-- Name: webhook_delivery_attempts_y2026m12; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts ATTACH PARTITION platform.webhook_delivery_attempts_y2026m12 FOR VALUES FROM ('2026-12-01 05:30:00+05:30') TO ('2027-01-01 05:30:00+05:30');


--
-- Name: webhook_delivery_attempts_y2027m01; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts ATTACH PARTITION platform.webhook_delivery_attempts_y2027m01 FOR VALUES FROM ('2027-01-01 05:30:00+05:30') TO ('2027-02-01 05:30:00+05:30');


--
-- Name: webhook_delivery_attempts_y2027m02; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts ATTACH PARTITION platform.webhook_delivery_attempts_y2027m02 FOR VALUES FROM ('2027-02-01 05:30:00+05:30') TO ('2027-03-01 05:30:00+05:30');


--
-- Name: webhook_delivery_attempts_y2027m03; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts ATTACH PARTITION platform.webhook_delivery_attempts_y2027m03 FOR VALUES FROM ('2027-03-01 05:30:00+05:30') TO ('2027-04-01 05:30:00+05:30');


--
-- Name: api_keys api_keys_key_hash_key; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.api_keys
    ADD CONSTRAINT api_keys_key_hash_key UNIQUE (key_hash);


--
-- Name: api_keys api_keys_pkey; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.api_keys
    ADD CONSTRAINT api_keys_pkey PRIMARY KEY (client_id, id);


--
-- Name: clients clients_pkey; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.clients
    ADD CONSTRAINT clients_pkey PRIMARY KEY (id);


--
-- Name: notes notes_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.notes
    ADD CONSTRAINT notes_pkey PRIMARY KEY (client_id, id);


--
-- Name: api_requests api_requests_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests
    ADD CONSTRAINT api_requests_pkey PRIMARY KEY (id, received_at);


--
-- Name: api_requests_default api_requests_default_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests_default
    ADD CONSTRAINT api_requests_default_pkey PRIMARY KEY (id, received_at);


--
-- Name: api_requests_y2026m12 api_requests_y2026m12_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests_y2026m12
    ADD CONSTRAINT api_requests_y2026m12_pkey PRIMARY KEY (id, received_at);


--
-- Name: api_requests_y2027m01 api_requests_y2027m01_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests_y2027m01
    ADD CONSTRAINT api_requests_y2027m01_pkey PRIMARY KEY (id, received_at);


--
-- Name: api_requests_y2027m02 api_requests_y2027m02_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests_y2027m02
    ADD CONSTRAINT api_requests_y2027m02_pkey PRIMARY KEY (id, received_at);


--
-- Name: api_requests_y2027m03 api_requests_y2027m03_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.api_requests_y2027m03
    ADD CONSTRAINT api_requests_y2027m03_pkey PRIMARY KEY (id, received_at);


--
-- Name: event_consumers event_consumers_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.event_consumers
    ADD CONSTRAINT event_consumers_pkey PRIMARY KEY (client_id, name);


--
-- Name: events events_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events
    ADD CONSTRAINT events_pkey PRIMARY KEY (client_id, id, occurred_at);


--
-- Name: events_default events_default_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events_default
    ADD CONSTRAINT events_default_pkey PRIMARY KEY (client_id, id, occurred_at);


--
-- Name: events_y2026m12 events_y2026m12_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events_y2026m12
    ADD CONSTRAINT events_y2026m12_pkey PRIMARY KEY (client_id, id, occurred_at);


--
-- Name: events_y2027m01 events_y2027m01_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events_y2027m01
    ADD CONSTRAINT events_y2027m01_pkey PRIMARY KEY (client_id, id, occurred_at);


--
-- Name: events_y2027m02 events_y2027m02_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events_y2027m02
    ADD CONSTRAINT events_y2027m02_pkey PRIMARY KEY (client_id, id, occurred_at);


--
-- Name: events_y2027m03 events_y2027m03_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.events_y2027m03
    ADD CONSTRAINT events_y2027m03_pkey PRIMARY KEY (client_id, id, occurred_at);


--
-- Name: idempotency_keys idempotency_keys_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.idempotency_keys
    ADD CONSTRAINT idempotency_keys_pkey PRIMARY KEY (client_id, idempotency_key);


--
-- Name: inbound_messages inbound_messages_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages
    ADD CONSTRAINT inbound_messages_pkey PRIMARY KEY (id, received_at);


--
-- Name: inbound_messages_default inbound_messages_default_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages_default
    ADD CONSTRAINT inbound_messages_default_pkey PRIMARY KEY (id, received_at);


--
-- Name: inbound_messages_y2026m12 inbound_messages_y2026m12_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages_y2026m12
    ADD CONSTRAINT inbound_messages_y2026m12_pkey PRIMARY KEY (id, received_at);


--
-- Name: inbound_messages_y2027m01 inbound_messages_y2027m01_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages_y2027m01
    ADD CONSTRAINT inbound_messages_y2027m01_pkey PRIMARY KEY (id, received_at);


--
-- Name: inbound_messages_y2027m02 inbound_messages_y2027m02_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages_y2027m02
    ADD CONSTRAINT inbound_messages_y2027m02_pkey PRIMARY KEY (id, received_at);


--
-- Name: inbound_messages_y2027m03 inbound_messages_y2027m03_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_messages_y2027m03
    ADD CONSTRAINT inbound_messages_y2027m03_pkey PRIMARY KEY (id, received_at);


--
-- Name: inbound_receipts inbound_receipts_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_receipts
    ADD CONSTRAINT inbound_receipts_pkey PRIMARY KEY (client_id, id);


--
-- Name: inbound_receipts inbound_receipts_provider_event_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_receipts
    ADD CONSTRAINT inbound_receipts_provider_event_key UNIQUE NULLS NOT DISTINCT (client_id, provider_code, provider_account_id, provider_event_id);


--
-- Name: outbound_requests outbound_requests_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests
    ADD CONSTRAINT outbound_requests_pkey PRIMARY KEY (client_id, id, requested_at);


--
-- Name: outbound_requests_default outbound_requests_default_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests_default
    ADD CONSTRAINT outbound_requests_default_pkey PRIMARY KEY (client_id, id, requested_at);


--
-- Name: outbound_requests_y2026m12 outbound_requests_y2026m12_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests_y2026m12
    ADD CONSTRAINT outbound_requests_y2026m12_pkey PRIMARY KEY (client_id, id, requested_at);


--
-- Name: outbound_requests_y2027m01 outbound_requests_y2027m01_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests_y2027m01
    ADD CONSTRAINT outbound_requests_y2027m01_pkey PRIMARY KEY (client_id, id, requested_at);


--
-- Name: outbound_requests_y2027m02 outbound_requests_y2027m02_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests_y2027m02
    ADD CONSTRAINT outbound_requests_y2027m02_pkey PRIMARY KEY (client_id, id, requested_at);


--
-- Name: outbound_requests_y2027m03 outbound_requests_y2027m03_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.outbound_requests_y2027m03
    ADD CONSTRAINT outbound_requests_y2027m03_pkey PRIMARY KEY (client_id, id, requested_at);


--
-- Name: webhook_deliveries webhook_deliveries_endpoint_event_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_endpoint_event_key UNIQUE (client_id, webhook_endpoint_id, event_id);


--
-- Name: webhook_deliveries webhook_deliveries_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_pkey PRIMARY KEY (client_id, id);


--
-- Name: webhook_delivery_attempts webhook_delivery_attempts_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts
    ADD CONSTRAINT webhook_delivery_attempts_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: webhook_delivery_attempts_default webhook_delivery_attempts_default_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts_default
    ADD CONSTRAINT webhook_delivery_attempts_default_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: webhook_delivery_attempts_y2026m12 webhook_delivery_attempts_y2026m12_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts_y2026m12
    ADD CONSTRAINT webhook_delivery_attempts_y2026m12_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: webhook_delivery_attempts_y2027m01 webhook_delivery_attempts_y2027m01_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts_y2027m01
    ADD CONSTRAINT webhook_delivery_attempts_y2027m01_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: webhook_delivery_attempts_y2027m02 webhook_delivery_attempts_y2027m02_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts_y2027m02
    ADD CONSTRAINT webhook_delivery_attempts_y2027m02_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: webhook_delivery_attempts_y2027m03 webhook_delivery_attempts_y2027m03_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_delivery_attempts_y2027m03
    ADD CONSTRAINT webhook_delivery_attempts_y2027m03_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: webhook_endpoints webhook_endpoints_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_endpoints
    ADD CONSTRAINT webhook_endpoints_pkey PRIMARY KEY (client_id, id);


--
-- Name: schema_migrations schema_migrations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schema_migrations
    ADD CONSTRAINT schema_migrations_pkey PRIMARY KEY (version);


--
-- Name: countries countries_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.countries
    ADD CONSTRAINT countries_pkey PRIMARY KEY (code);


--
-- Name: currencies currencies_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.currencies
    ADD CONSTRAINT currencies_pkey PRIMARY KEY (code);


--
-- Name: reason_codes reason_codes_client_category_code_key; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.reason_codes
    ADD CONSTRAINT reason_codes_client_category_code_key UNIQUE NULLS NOT DISTINCT (client_id, category, code);


--
-- Name: reason_codes reason_codes_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.reason_codes
    ADD CONSTRAINT reason_codes_pkey PRIMARY KEY (id);


--
-- Name: notes_client_id_entity_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX notes_client_id_entity_idx ON crm.notes USING btree (client_id, entity_type, entity_id, created_at);


--
-- Name: api_requests_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_client_id_received_at_idx ON ONLY platform.api_requests USING btree (client_id, received_at);


--
-- Name: api_requests_default_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_default_client_id_received_at_idx ON platform.api_requests_default USING btree (client_id, received_at);


--
-- Name: api_requests_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_request_id_idx ON ONLY platform.api_requests USING btree (request_id);


--
-- Name: api_requests_default_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_default_request_id_idx ON platform.api_requests_default USING btree (request_id);


--
-- Name: api_requests_y2026m12_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_y2026m12_client_id_received_at_idx ON platform.api_requests_y2026m12 USING btree (client_id, received_at);


--
-- Name: api_requests_y2026m12_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_y2026m12_request_id_idx ON platform.api_requests_y2026m12 USING btree (request_id);


--
-- Name: api_requests_y2027m01_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_y2027m01_client_id_received_at_idx ON platform.api_requests_y2027m01 USING btree (client_id, received_at);


--
-- Name: api_requests_y2027m01_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_y2027m01_request_id_idx ON platform.api_requests_y2027m01 USING btree (request_id);


--
-- Name: api_requests_y2027m02_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_y2027m02_client_id_received_at_idx ON platform.api_requests_y2027m02 USING btree (client_id, received_at);


--
-- Name: api_requests_y2027m02_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_y2027m02_request_id_idx ON platform.api_requests_y2027m02 USING btree (request_id);


--
-- Name: api_requests_y2027m03_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_y2027m03_client_id_received_at_idx ON platform.api_requests_y2027m03 USING btree (client_id, received_at);


--
-- Name: api_requests_y2027m03_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX api_requests_y2027m03_request_id_idx ON platform.api_requests_y2027m03 USING btree (request_id);


--
-- Name: events_client_id_entity_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_client_id_entity_idx ON ONLY platform.events USING btree (client_id, entity_type, entity_id, occurred_at);


--
-- Name: events_client_id_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_client_id_seq_idx ON ONLY platform.events USING btree (client_id, seq);


--
-- Name: events_client_id_txid_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_client_id_txid_seq_idx ON ONLY platform.events USING btree (client_id, txid, seq);


--
-- Name: events_default_client_id_entity_type_entity_id_occurred_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_default_client_id_entity_type_entity_id_occurred_at_idx ON platform.events_default USING btree (client_id, entity_type, entity_id, occurred_at);


--
-- Name: events_default_client_id_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_default_client_id_seq_idx ON platform.events_default USING btree (client_id, seq);


--
-- Name: events_default_client_id_txid_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_default_client_id_txid_seq_idx ON platform.events_default USING btree (client_id, txid, seq);


--
-- Name: events_y2026m12_client_id_entity_type_entity_id_occurred_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2026m12_client_id_entity_type_entity_id_occurred_at_idx ON platform.events_y2026m12 USING btree (client_id, entity_type, entity_id, occurred_at);


--
-- Name: events_y2026m12_client_id_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2026m12_client_id_seq_idx ON platform.events_y2026m12 USING btree (client_id, seq);


--
-- Name: events_y2026m12_client_id_txid_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2026m12_client_id_txid_seq_idx ON platform.events_y2026m12 USING btree (client_id, txid, seq);


--
-- Name: events_y2027m01_client_id_entity_type_entity_id_occurred_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2027m01_client_id_entity_type_entity_id_occurred_at_idx ON platform.events_y2027m01 USING btree (client_id, entity_type, entity_id, occurred_at);


--
-- Name: events_y2027m01_client_id_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2027m01_client_id_seq_idx ON platform.events_y2027m01 USING btree (client_id, seq);


--
-- Name: events_y2027m01_client_id_txid_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2027m01_client_id_txid_seq_idx ON platform.events_y2027m01 USING btree (client_id, txid, seq);


--
-- Name: events_y2027m02_client_id_entity_type_entity_id_occurred_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2027m02_client_id_entity_type_entity_id_occurred_at_idx ON platform.events_y2027m02 USING btree (client_id, entity_type, entity_id, occurred_at);


--
-- Name: events_y2027m02_client_id_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2027m02_client_id_seq_idx ON platform.events_y2027m02 USING btree (client_id, seq);


--
-- Name: events_y2027m02_client_id_txid_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2027m02_client_id_txid_seq_idx ON platform.events_y2027m02 USING btree (client_id, txid, seq);


--
-- Name: events_y2027m03_client_id_entity_type_entity_id_occurred_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2027m03_client_id_entity_type_entity_id_occurred_at_idx ON platform.events_y2027m03 USING btree (client_id, entity_type, entity_id, occurred_at);


--
-- Name: events_y2027m03_client_id_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2027m03_client_id_seq_idx ON platform.events_y2027m03 USING btree (client_id, seq);


--
-- Name: events_y2027m03_client_id_txid_seq_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX events_y2027m03_client_id_txid_seq_idx ON platform.events_y2027m03 USING btree (client_id, txid, seq);


--
-- Name: inbound_messages_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_client_id_received_at_idx ON ONLY platform.inbound_messages USING btree (client_id, received_at);


--
-- Name: inbound_messages_default_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_default_client_id_received_at_idx ON platform.inbound_messages_default USING btree (client_id, received_at);


--
-- Name: inbound_messages_outbound_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_outbound_request_id_idx ON ONLY platform.inbound_messages USING btree (outbound_request_id) WHERE (outbound_request_id IS NOT NULL);


--
-- Name: inbound_messages_default_outbound_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_default_outbound_request_id_idx ON platform.inbound_messages_default USING btree (outbound_request_id) WHERE (outbound_request_id IS NOT NULL);


--
-- Name: inbound_messages_provider_event_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_provider_event_id_idx ON ONLY platform.inbound_messages USING btree (provider_code, provider_event_id) WHERE (provider_event_id IS NOT NULL);


--
-- Name: inbound_messages_default_provider_code_provider_event_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_default_provider_code_provider_event_id_idx ON platform.inbound_messages_default USING btree (provider_code, provider_event_id) WHERE (provider_event_id IS NOT NULL);


--
-- Name: inbound_messages_y2026m12_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2026m12_client_id_received_at_idx ON platform.inbound_messages_y2026m12 USING btree (client_id, received_at);


--
-- Name: inbound_messages_y2026m12_outbound_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2026m12_outbound_request_id_idx ON platform.inbound_messages_y2026m12 USING btree (outbound_request_id) WHERE (outbound_request_id IS NOT NULL);


--
-- Name: inbound_messages_y2026m12_provider_code_provider_event_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2026m12_provider_code_provider_event_id_idx ON platform.inbound_messages_y2026m12 USING btree (provider_code, provider_event_id) WHERE (provider_event_id IS NOT NULL);


--
-- Name: inbound_messages_y2027m01_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2027m01_client_id_received_at_idx ON platform.inbound_messages_y2027m01 USING btree (client_id, received_at);


--
-- Name: inbound_messages_y2027m01_outbound_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2027m01_outbound_request_id_idx ON platform.inbound_messages_y2027m01 USING btree (outbound_request_id) WHERE (outbound_request_id IS NOT NULL);


--
-- Name: inbound_messages_y2027m01_provider_code_provider_event_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2027m01_provider_code_provider_event_id_idx ON platform.inbound_messages_y2027m01 USING btree (provider_code, provider_event_id) WHERE (provider_event_id IS NOT NULL);


--
-- Name: inbound_messages_y2027m02_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2027m02_client_id_received_at_idx ON platform.inbound_messages_y2027m02 USING btree (client_id, received_at);


--
-- Name: inbound_messages_y2027m02_outbound_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2027m02_outbound_request_id_idx ON platform.inbound_messages_y2027m02 USING btree (outbound_request_id) WHERE (outbound_request_id IS NOT NULL);


--
-- Name: inbound_messages_y2027m02_provider_code_provider_event_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2027m02_provider_code_provider_event_id_idx ON platform.inbound_messages_y2027m02 USING btree (provider_code, provider_event_id) WHERE (provider_event_id IS NOT NULL);


--
-- Name: inbound_messages_y2027m03_client_id_received_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2027m03_client_id_received_at_idx ON platform.inbound_messages_y2027m03 USING btree (client_id, received_at);


--
-- Name: inbound_messages_y2027m03_outbound_request_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2027m03_outbound_request_id_idx ON platform.inbound_messages_y2027m03 USING btree (outbound_request_id) WHERE (outbound_request_id IS NOT NULL);


--
-- Name: inbound_messages_y2027m03_provider_code_provider_event_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_messages_y2027m03_provider_code_provider_event_id_idx ON platform.inbound_messages_y2027m03 USING btree (provider_code, provider_event_id) WHERE (provider_event_id IS NOT NULL);


--
-- Name: inbound_receipts_due_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX inbound_receipts_due_idx ON platform.inbound_receipts USING btree (next_attempt_at) WHERE (status = 'received'::text);


--
-- Name: outbound_requests_client_id_requested_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_client_id_requested_at_idx ON ONLY platform.outbound_requests USING btree (client_id, requested_at);


--
-- Name: outbound_requests_client_id_transaction_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_client_id_transaction_id_idx ON ONLY platform.outbound_requests USING btree (client_id, transaction_id) WHERE (transaction_id IS NOT NULL);


--
-- Name: outbound_requests_default_client_id_requested_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_default_client_id_requested_at_idx ON platform.outbound_requests_default USING btree (client_id, requested_at);


--
-- Name: outbound_requests_default_client_id_transaction_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_default_client_id_transaction_id_idx ON platform.outbound_requests_default USING btree (client_id, transaction_id) WHERE (transaction_id IS NOT NULL);


--
-- Name: outbound_requests_y2026m12_client_id_requested_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_y2026m12_client_id_requested_at_idx ON platform.outbound_requests_y2026m12 USING btree (client_id, requested_at);


--
-- Name: outbound_requests_y2026m12_client_id_transaction_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_y2026m12_client_id_transaction_id_idx ON platform.outbound_requests_y2026m12 USING btree (client_id, transaction_id) WHERE (transaction_id IS NOT NULL);


--
-- Name: outbound_requests_y2027m01_client_id_requested_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_y2027m01_client_id_requested_at_idx ON platform.outbound_requests_y2027m01 USING btree (client_id, requested_at);


--
-- Name: outbound_requests_y2027m01_client_id_transaction_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_y2027m01_client_id_transaction_id_idx ON platform.outbound_requests_y2027m01 USING btree (client_id, transaction_id) WHERE (transaction_id IS NOT NULL);


--
-- Name: outbound_requests_y2027m02_client_id_requested_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_y2027m02_client_id_requested_at_idx ON platform.outbound_requests_y2027m02 USING btree (client_id, requested_at);


--
-- Name: outbound_requests_y2027m02_client_id_transaction_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_y2027m02_client_id_transaction_id_idx ON platform.outbound_requests_y2027m02 USING btree (client_id, transaction_id) WHERE (transaction_id IS NOT NULL);


--
-- Name: outbound_requests_y2027m03_client_id_requested_at_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_y2027m03_client_id_requested_at_idx ON platform.outbound_requests_y2027m03 USING btree (client_id, requested_at);


--
-- Name: outbound_requests_y2027m03_client_id_transaction_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX outbound_requests_y2027m03_client_id_transaction_id_idx ON platform.outbound_requests_y2027m03 USING btree (client_id, transaction_id) WHERE (transaction_id IS NOT NULL);


--
-- Name: webhook_deliveries_due_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX webhook_deliveries_due_idx ON platform.webhook_deliveries USING btree (next_attempt_at) WHERE (status = 'pending'::text);


--
-- Name: webhook_delivery_attempts_delivery_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX webhook_delivery_attempts_delivery_idx ON ONLY platform.webhook_delivery_attempts USING btree (client_id, webhook_delivery_id);


--
-- Name: webhook_delivery_attempts_def_client_id_webhook_delivery_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX webhook_delivery_attempts_def_client_id_webhook_delivery_id_idx ON platform.webhook_delivery_attempts_default USING btree (client_id, webhook_delivery_id);


--
-- Name: webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx1; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx1 ON platform.webhook_delivery_attempts_y2027m01 USING btree (client_id, webhook_delivery_id);


--
-- Name: webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx2; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx2 ON platform.webhook_delivery_attempts_y2027m02 USING btree (client_id, webhook_delivery_id);


--
-- Name: webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx3; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx3 ON platform.webhook_delivery_attempts_y2027m03 USING btree (client_id, webhook_delivery_id);


--
-- Name: webhook_delivery_attempts_y20_client_id_webhook_delivery_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX webhook_delivery_attempts_y20_client_id_webhook_delivery_id_idx ON platform.webhook_delivery_attempts_y2026m12 USING btree (client_id, webhook_delivery_id);


--
-- Name: api_requests_default_client_id_received_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_client_id_received_at_idx ATTACH PARTITION platform.api_requests_default_client_id_received_at_idx;


--
-- Name: api_requests_default_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_pkey ATTACH PARTITION platform.api_requests_default_pkey;


--
-- Name: api_requests_default_request_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_request_id_idx ATTACH PARTITION platform.api_requests_default_request_id_idx;


--
-- Name: api_requests_y2026m12_client_id_received_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_client_id_received_at_idx ATTACH PARTITION platform.api_requests_y2026m12_client_id_received_at_idx;


--
-- Name: api_requests_y2026m12_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_pkey ATTACH PARTITION platform.api_requests_y2026m12_pkey;


--
-- Name: api_requests_y2026m12_request_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_request_id_idx ATTACH PARTITION platform.api_requests_y2026m12_request_id_idx;


--
-- Name: api_requests_y2027m01_client_id_received_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_client_id_received_at_idx ATTACH PARTITION platform.api_requests_y2027m01_client_id_received_at_idx;


--
-- Name: api_requests_y2027m01_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_pkey ATTACH PARTITION platform.api_requests_y2027m01_pkey;


--
-- Name: api_requests_y2027m01_request_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_request_id_idx ATTACH PARTITION platform.api_requests_y2027m01_request_id_idx;


--
-- Name: api_requests_y2027m02_client_id_received_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_client_id_received_at_idx ATTACH PARTITION platform.api_requests_y2027m02_client_id_received_at_idx;


--
-- Name: api_requests_y2027m02_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_pkey ATTACH PARTITION platform.api_requests_y2027m02_pkey;


--
-- Name: api_requests_y2027m02_request_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_request_id_idx ATTACH PARTITION platform.api_requests_y2027m02_request_id_idx;


--
-- Name: api_requests_y2027m03_client_id_received_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_client_id_received_at_idx ATTACH PARTITION platform.api_requests_y2027m03_client_id_received_at_idx;


--
-- Name: api_requests_y2027m03_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_pkey ATTACH PARTITION platform.api_requests_y2027m03_pkey;


--
-- Name: api_requests_y2027m03_request_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.api_requests_request_id_idx ATTACH PARTITION platform.api_requests_y2027m03_request_id_idx;


--
-- Name: events_default_client_id_entity_type_entity_id_occurred_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_entity_idx ATTACH PARTITION platform.events_default_client_id_entity_type_entity_id_occurred_at_idx;


--
-- Name: events_default_client_id_seq_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_seq_idx ATTACH PARTITION platform.events_default_client_id_seq_idx;


--
-- Name: events_default_client_id_txid_seq_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_txid_seq_idx ATTACH PARTITION platform.events_default_client_id_txid_seq_idx;


--
-- Name: events_default_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_pkey ATTACH PARTITION platform.events_default_pkey;


--
-- Name: events_y2026m12_client_id_entity_type_entity_id_occurred_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_entity_idx ATTACH PARTITION platform.events_y2026m12_client_id_entity_type_entity_id_occurred_at_idx;


--
-- Name: events_y2026m12_client_id_seq_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_seq_idx ATTACH PARTITION platform.events_y2026m12_client_id_seq_idx;


--
-- Name: events_y2026m12_client_id_txid_seq_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_txid_seq_idx ATTACH PARTITION platform.events_y2026m12_client_id_txid_seq_idx;


--
-- Name: events_y2026m12_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_pkey ATTACH PARTITION platform.events_y2026m12_pkey;


--
-- Name: events_y2027m01_client_id_entity_type_entity_id_occurred_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_entity_idx ATTACH PARTITION platform.events_y2027m01_client_id_entity_type_entity_id_occurred_at_idx;


--
-- Name: events_y2027m01_client_id_seq_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_seq_idx ATTACH PARTITION platform.events_y2027m01_client_id_seq_idx;


--
-- Name: events_y2027m01_client_id_txid_seq_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_txid_seq_idx ATTACH PARTITION platform.events_y2027m01_client_id_txid_seq_idx;


--
-- Name: events_y2027m01_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_pkey ATTACH PARTITION platform.events_y2027m01_pkey;


--
-- Name: events_y2027m02_client_id_entity_type_entity_id_occurred_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_entity_idx ATTACH PARTITION platform.events_y2027m02_client_id_entity_type_entity_id_occurred_at_idx;


--
-- Name: events_y2027m02_client_id_seq_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_seq_idx ATTACH PARTITION platform.events_y2027m02_client_id_seq_idx;


--
-- Name: events_y2027m02_client_id_txid_seq_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_txid_seq_idx ATTACH PARTITION platform.events_y2027m02_client_id_txid_seq_idx;


--
-- Name: events_y2027m02_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_pkey ATTACH PARTITION platform.events_y2027m02_pkey;


--
-- Name: events_y2027m03_client_id_entity_type_entity_id_occurred_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_entity_idx ATTACH PARTITION platform.events_y2027m03_client_id_entity_type_entity_id_occurred_at_idx;


--
-- Name: events_y2027m03_client_id_seq_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_seq_idx ATTACH PARTITION platform.events_y2027m03_client_id_seq_idx;


--
-- Name: events_y2027m03_client_id_txid_seq_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_client_id_txid_seq_idx ATTACH PARTITION platform.events_y2027m03_client_id_txid_seq_idx;


--
-- Name: events_y2027m03_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.events_pkey ATTACH PARTITION platform.events_y2027m03_pkey;


--
-- Name: inbound_messages_default_client_id_received_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_client_id_received_at_idx ATTACH PARTITION platform.inbound_messages_default_client_id_received_at_idx;


--
-- Name: inbound_messages_default_outbound_request_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_outbound_request_id_idx ATTACH PARTITION platform.inbound_messages_default_outbound_request_id_idx;


--
-- Name: inbound_messages_default_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_pkey ATTACH PARTITION platform.inbound_messages_default_pkey;


--
-- Name: inbound_messages_default_provider_code_provider_event_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_provider_event_id_idx ATTACH PARTITION platform.inbound_messages_default_provider_code_provider_event_id_idx;


--
-- Name: inbound_messages_y2026m12_client_id_received_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_client_id_received_at_idx ATTACH PARTITION platform.inbound_messages_y2026m12_client_id_received_at_idx;


--
-- Name: inbound_messages_y2026m12_outbound_request_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_outbound_request_id_idx ATTACH PARTITION platform.inbound_messages_y2026m12_outbound_request_id_idx;


--
-- Name: inbound_messages_y2026m12_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_pkey ATTACH PARTITION platform.inbound_messages_y2026m12_pkey;


--
-- Name: inbound_messages_y2026m12_provider_code_provider_event_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_provider_event_id_idx ATTACH PARTITION platform.inbound_messages_y2026m12_provider_code_provider_event_id_idx;


--
-- Name: inbound_messages_y2027m01_client_id_received_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_client_id_received_at_idx ATTACH PARTITION platform.inbound_messages_y2027m01_client_id_received_at_idx;


--
-- Name: inbound_messages_y2027m01_outbound_request_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_outbound_request_id_idx ATTACH PARTITION platform.inbound_messages_y2027m01_outbound_request_id_idx;


--
-- Name: inbound_messages_y2027m01_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_pkey ATTACH PARTITION platform.inbound_messages_y2027m01_pkey;


--
-- Name: inbound_messages_y2027m01_provider_code_provider_event_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_provider_event_id_idx ATTACH PARTITION platform.inbound_messages_y2027m01_provider_code_provider_event_id_idx;


--
-- Name: inbound_messages_y2027m02_client_id_received_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_client_id_received_at_idx ATTACH PARTITION platform.inbound_messages_y2027m02_client_id_received_at_idx;


--
-- Name: inbound_messages_y2027m02_outbound_request_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_outbound_request_id_idx ATTACH PARTITION platform.inbound_messages_y2027m02_outbound_request_id_idx;


--
-- Name: inbound_messages_y2027m02_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_pkey ATTACH PARTITION platform.inbound_messages_y2027m02_pkey;


--
-- Name: inbound_messages_y2027m02_provider_code_provider_event_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_provider_event_id_idx ATTACH PARTITION platform.inbound_messages_y2027m02_provider_code_provider_event_id_idx;


--
-- Name: inbound_messages_y2027m03_client_id_received_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_client_id_received_at_idx ATTACH PARTITION platform.inbound_messages_y2027m03_client_id_received_at_idx;


--
-- Name: inbound_messages_y2027m03_outbound_request_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_outbound_request_id_idx ATTACH PARTITION platform.inbound_messages_y2027m03_outbound_request_id_idx;


--
-- Name: inbound_messages_y2027m03_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_pkey ATTACH PARTITION platform.inbound_messages_y2027m03_pkey;


--
-- Name: inbound_messages_y2027m03_provider_code_provider_event_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.inbound_messages_provider_event_id_idx ATTACH PARTITION platform.inbound_messages_y2027m03_provider_code_provider_event_id_idx;


--
-- Name: outbound_requests_default_client_id_requested_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_client_id_requested_at_idx ATTACH PARTITION platform.outbound_requests_default_client_id_requested_at_idx;


--
-- Name: outbound_requests_default_client_id_transaction_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_client_id_transaction_id_idx ATTACH PARTITION platform.outbound_requests_default_client_id_transaction_id_idx;


--
-- Name: outbound_requests_default_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_pkey ATTACH PARTITION platform.outbound_requests_default_pkey;


--
-- Name: outbound_requests_y2026m12_client_id_requested_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_client_id_requested_at_idx ATTACH PARTITION platform.outbound_requests_y2026m12_client_id_requested_at_idx;


--
-- Name: outbound_requests_y2026m12_client_id_transaction_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_client_id_transaction_id_idx ATTACH PARTITION platform.outbound_requests_y2026m12_client_id_transaction_id_idx;


--
-- Name: outbound_requests_y2026m12_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_pkey ATTACH PARTITION platform.outbound_requests_y2026m12_pkey;


--
-- Name: outbound_requests_y2027m01_client_id_requested_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_client_id_requested_at_idx ATTACH PARTITION platform.outbound_requests_y2027m01_client_id_requested_at_idx;


--
-- Name: outbound_requests_y2027m01_client_id_transaction_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_client_id_transaction_id_idx ATTACH PARTITION platform.outbound_requests_y2027m01_client_id_transaction_id_idx;


--
-- Name: outbound_requests_y2027m01_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_pkey ATTACH PARTITION platform.outbound_requests_y2027m01_pkey;


--
-- Name: outbound_requests_y2027m02_client_id_requested_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_client_id_requested_at_idx ATTACH PARTITION platform.outbound_requests_y2027m02_client_id_requested_at_idx;


--
-- Name: outbound_requests_y2027m02_client_id_transaction_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_client_id_transaction_id_idx ATTACH PARTITION platform.outbound_requests_y2027m02_client_id_transaction_id_idx;


--
-- Name: outbound_requests_y2027m02_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_pkey ATTACH PARTITION platform.outbound_requests_y2027m02_pkey;


--
-- Name: outbound_requests_y2027m03_client_id_requested_at_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_client_id_requested_at_idx ATTACH PARTITION platform.outbound_requests_y2027m03_client_id_requested_at_idx;


--
-- Name: outbound_requests_y2027m03_client_id_transaction_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_client_id_transaction_id_idx ATTACH PARTITION platform.outbound_requests_y2027m03_client_id_transaction_id_idx;


--
-- Name: outbound_requests_y2027m03_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.outbound_requests_pkey ATTACH PARTITION platform.outbound_requests_y2027m03_pkey;


--
-- Name: webhook_delivery_attempts_def_client_id_webhook_delivery_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.webhook_delivery_attempts_delivery_idx ATTACH PARTITION platform.webhook_delivery_attempts_def_client_id_webhook_delivery_id_idx;


--
-- Name: webhook_delivery_attempts_default_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.webhook_delivery_attempts_pkey ATTACH PARTITION platform.webhook_delivery_attempts_default_pkey;


--
-- Name: webhook_delivery_attempts_y2026m12_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.webhook_delivery_attempts_pkey ATTACH PARTITION platform.webhook_delivery_attempts_y2026m12_pkey;


--
-- Name: webhook_delivery_attempts_y2027m01_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.webhook_delivery_attempts_pkey ATTACH PARTITION platform.webhook_delivery_attempts_y2027m01_pkey;


--
-- Name: webhook_delivery_attempts_y2027m02_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.webhook_delivery_attempts_pkey ATTACH PARTITION platform.webhook_delivery_attempts_y2027m02_pkey;


--
-- Name: webhook_delivery_attempts_y2027m03_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.webhook_delivery_attempts_pkey ATTACH PARTITION platform.webhook_delivery_attempts_y2027m03_pkey;


--
-- Name: webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx1; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.webhook_delivery_attempts_delivery_idx ATTACH PARTITION platform.webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx1;


--
-- Name: webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx2; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.webhook_delivery_attempts_delivery_idx ATTACH PARTITION platform.webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx2;


--
-- Name: webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx3; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.webhook_delivery_attempts_delivery_idx ATTACH PARTITION platform.webhook_delivery_attempts_y20_client_id_webhook_delivery_i_idx3;


--
-- Name: webhook_delivery_attempts_y20_client_id_webhook_delivery_id_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.webhook_delivery_attempts_delivery_idx ATTACH PARTITION platform.webhook_delivery_attempts_y20_client_id_webhook_delivery_id_idx;


--
-- Name: api_keys set_updated_at; Type: TRIGGER; Schema: access; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.api_keys FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: clients set_updated_at; Type: TRIGGER; Schema: access; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.clients FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: notes forbid_change; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON crm.notes FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: api_requests forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.api_requests FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: events forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.events FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: inbound_messages forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.inbound_messages FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: outbound_requests forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.outbound_requests FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: webhook_delivery_attempts forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.webhook_delivery_attempts FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: event_consumers set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.event_consumers FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: idempotency_keys set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.idempotency_keys FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: inbound_receipts set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.inbound_receipts FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: webhook_deliveries set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.webhook_deliveries FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: webhook_endpoints set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.webhook_endpoints FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: reason_codes set_updated_at; Type: TRIGGER; Schema: ref; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON ref.reason_codes FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: api_keys api_keys_client_id_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.api_keys
    ADD CONSTRAINT api_keys_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: notes notes_client_id_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.notes
    ADD CONSTRAINT notes_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: idempotency_keys idempotency_keys_client_id_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.idempotency_keys
    ADD CONSTRAINT idempotency_keys_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: inbound_receipts inbound_receipts_client_id_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_receipts
    ADD CONSTRAINT inbound_receipts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: webhook_deliveries webhook_deliveries_endpoint_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_endpoint_fkey FOREIGN KEY (client_id, webhook_endpoint_id) REFERENCES platform.webhook_endpoints(client_id, id);


--
-- Name: webhook_delivery_attempts webhook_delivery_attempts_delivery_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE platform.webhook_delivery_attempts
    ADD CONSTRAINT webhook_delivery_attempts_delivery_fkey FOREIGN KEY (client_id, webhook_delivery_id) REFERENCES platform.webhook_deliveries(client_id, id);


--
-- Name: webhook_endpoints webhook_endpoints_client_id_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.webhook_endpoints
    ADD CONSTRAINT webhook_endpoints_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: api_keys; Type: ROW SECURITY; Schema: access; Owner: -
--

ALTER TABLE access.api_keys ENABLE ROW LEVEL SECURITY;

--
-- Name: api_keys client_isolation; Type: POLICY; Schema: access; Owner: -
--

CREATE POLICY client_isolation ON access.api_keys USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: clients client_isolation; Type: POLICY; Schema: access; Owner: -
--

CREATE POLICY client_isolation ON access.clients USING ((id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: clients; Type: ROW SECURITY; Schema: access; Owner: -
--

ALTER TABLE access.clients ENABLE ROW LEVEL SECURITY;

--
-- Name: notes client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.notes USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: notes; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.notes ENABLE ROW LEVEL SECURITY;

--
-- Name: api_requests; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.api_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: api_requests client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.api_requests USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK (((client_id IS NULL) OR (client_id = ( SELECT platform.current_client_id() AS current_client_id))));


--
-- Name: event_consumers client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.event_consumers USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: events client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.events USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: idempotency_keys client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.idempotency_keys USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: inbound_messages client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.inbound_messages USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK (((client_id IS NULL) OR (client_id = ( SELECT platform.current_client_id() AS current_client_id))));


--
-- Name: inbound_receipts client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.inbound_receipts USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: outbound_requests client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.outbound_requests USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: webhook_deliveries client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.webhook_deliveries USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: webhook_delivery_attempts client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.webhook_delivery_attempts USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: webhook_endpoints client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.webhook_endpoints USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: event_consumers; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.event_consumers ENABLE ROW LEVEL SECURITY;

--
-- Name: events; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.events ENABLE ROW LEVEL SECURITY;

--
-- Name: idempotency_keys; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.idempotency_keys ENABLE ROW LEVEL SECURITY;

--
-- Name: inbound_messages; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.inbound_messages ENABLE ROW LEVEL SECURITY;

--
-- Name: inbound_receipts; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.inbound_receipts ENABLE ROW LEVEL SECURITY;

--
-- Name: outbound_requests; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.outbound_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: inbound_messages unclaimed_read; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY unclaimed_read ON platform.inbound_messages FOR SELECT TO crm_ops_readonly USING ((client_id IS NULL));


--
-- Name: webhook_deliveries; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.webhook_deliveries ENABLE ROW LEVEL SECURITY;

--
-- Name: webhook_delivery_attempts; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.webhook_delivery_attempts ENABLE ROW LEVEL SECURITY;

--
-- Name: webhook_endpoints; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.webhook_endpoints ENABLE ROW LEVEL SECURITY;

--
-- Name: reason_codes client_isolation; Type: POLICY; Schema: ref; Owner: -
--

CREATE POLICY client_isolation ON ref.reason_codes USING (((client_id IS NULL) OR (client_id = ( SELECT platform.current_client_id() AS current_client_id)))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: reason_codes; Type: ROW SECURITY; Schema: ref; Owner: -
--

ALTER TABLE ref.reason_codes ENABLE ROW LEVEL SECURITY;

--
-- PostgreSQL database dump complete
--

\unrestrict dbmate


--
-- Dbmate schema migrations
--

INSERT INTO public.schema_migrations (version) VALUES
    ('20261211090000'),
    ('20261211090100'),
    ('20261211090200'),
    ('20261211090300'),
    ('20261211090400'),
    ('20261211100000'),
    ('20261211100050'),
    ('20261211100100'),
    ('20261211100200'),
    ('20261211100300');
