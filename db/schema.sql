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


--
-- Name: check_refund_cap(); Type: FUNCTION; Schema: sales; Owner: -
--

CREATE FUNCTION sales.check_refund_cap() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  parent record;
  used bigint;
BEGIN
  IF NEW.transaction_type NOT IN ('refund', 'void') THEN
    RETURN NEW;
  END IF;
  SELECT t.amount, t.transaction_type, t.status INTO parent
    FROM sales.transactions t
   WHERE t.client_id = NEW.client_id AND t.id = NEW.parent_transaction_id
     FOR UPDATE;
  IF NOT FOUND OR parent.transaction_type NOT IN ('sale', 'capture') OR parent.status <> 'approved' THEN
    RAISE EXCEPTION 'only an approved sale can be refunded or voided' USING ERRCODE = 'check_violation';
  END IF;
  SELECT coalesce(sum(t.amount), 0) INTO used
    FROM sales.transactions t
   WHERE t.client_id = NEW.client_id AND t.parent_transaction_id = NEW.parent_transaction_id
     AND t.transaction_type IN ('refund', 'void')
     AND t.status NOT IN ('declined', 'failed', 'cancelled');
  IF used + NEW.amount > parent.amount THEN
    RAISE EXCEPTION 'refunds would exceed the sale: % already refunded of %', used, parent.amount
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;


--
-- Name: transactions_forward_only(); Type: FUNCTION; Schema: sales; Owner: -
--

CREATE FUNCTION sales.transactions_forward_only() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  group_b text[] := ARRAY[
    'status', 'failure_source', 'decline_code', 'advice_code', 'raw_response_code', 'raw_response_text',
    'issuer_response_code', 'issuer_response_text', 'raw_response_class', 'merchant_advice_code',
    'provider_txn_id', 'provider_txn_ref_2', 'network_txn_id', 'network_txn_link_id', 'par', 'arn',
    'auth_code', 'eci', 'avs_result_raw', 'cvv_result_raw', 'avs_street', 'avs_postal', 'cvv_check',
    'amount_authorized', 'processed_amount', 'processed_currency', 'provider_data', 'processed_at',
    'resolved_by', 'updated_at'];
  old_row jsonb := to_jsonb(OLD);
  new_row jsonb := to_jsonb(NEW);
  col text;
BEGIN
  IF (old_row - group_b) IS DISTINCT FROM (new_row - group_b) THEN
    RAISE EXCEPTION 'sales.transactions: only result columns may change' USING ERRCODE = 'restrict_violation';
  END IF;
  IF OLD.status IS DISTINCT FROM NEW.status THEN
    IF OLD.status IN ('approved', 'declined', 'failed', 'cancelled')
       OR (OLD.status IN ('processing', 'unknown') AND NEW.status NOT IN ('approved', 'declined', 'failed', 'cancelled'))
       OR (OLD.status = 'requires_action' AND NEW.status NOT IN ('processing', 'approved', 'declined', 'failed', 'cancelled'))
       OR NEW.status = 'pending' THEN
      RAISE EXCEPTION 'sales.transactions: status % cannot move to %', OLD.status, NEW.status
        USING ERRCODE = 'restrict_violation';
    END IF;
  END IF;
  FOREACH col IN ARRAY group_b LOOP
    CONTINUE WHEN col IN ('status', 'provider_data', 'updated_at');
    IF old_row -> col <> 'null'::jsonb AND (new_row -> col) IS DISTINCT FROM (old_row -> col) THEN
      RAISE EXCEPTION 'sales.transactions: % is already set', col USING ERRCODE = 'restrict_violation';
    END IF;
  END LOOP;
  IF OLD.provider_data <> '{}'::jsonb AND NEW.provider_data IS DISTINCT FROM OLD.provider_data THEN
    RAISE EXCEPTION 'sales.transactions: provider_data is already set' USING ERRCODE = 'restrict_violation';
  END IF;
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
-- Name: campaign_mids; Type: TABLE; Schema: catalog; Owner: -
--

CREATE TABLE catalog.campaign_mids (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    campaign_id uuid NOT NULL,
    mid_id uuid NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT campaign_mids_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY catalog.campaign_mids FORCE ROW LEVEL SECURITY;


--
-- Name: campaign_offers; Type: TABLE; Schema: catalog; Owner: -
--

CREATE TABLE catalog.campaign_offers (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    campaign_id uuid NOT NULL,
    offer_id uuid NOT NULL,
    role text NOT NULL,
    "position" integer NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT campaign_offers_position_check CHECK (((role = 'main'::text) = ("position" = 0))),
    CONSTRAINT campaign_offers_role_check CHECK ((role = ANY (ARRAY['main'::text, 'upsell'::text]))),
    CONSTRAINT campaign_offers_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY catalog.campaign_offers FORCE ROW LEVEL SECURITY;


--
-- Name: campaigns; Type: TABLE; Schema: catalog; Owner: -
--

CREATE TABLE catalog.campaigns (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    campaign_no integer NOT NULL,
    name text NOT NULL,
    currency text NOT NULL,
    traffic_tag text,
    status text DEFAULT 'active'::text NOT NULL,
    extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT campaigns_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY catalog.campaigns FORCE ROW LEVEL SECURITY;


--
-- Name: offer_cycles; Type: TABLE; Schema: catalog; Owner: -
--

CREATE TABLE catalog.offer_cycles (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    offer_id uuid NOT NULL,
    cycle_no integer NOT NULL,
    product_id uuid NOT NULL,
    price_amount bigint NOT NULL,
    currency text NOT NULL,
    days_to_next integer,
    is_repeating boolean DEFAULT false NOT NULL,
    is_trial boolean DEFAULT false NOT NULL,
    is_shippable boolean DEFAULT true NOT NULL,
    shipment_count integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT offer_cycles_days_to_next_check CHECK ((days_to_next > 0)),
    CONSTRAINT offer_cycles_price_amount_check CHECK ((price_amount >= 0))
);

ALTER TABLE ONLY catalog.offer_cycles FORCE ROW LEVEL SECURITY;


--
-- Name: offers; Type: TABLE; Schema: catalog; Owner: -
--

CREATE TABLE catalog.offers (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    name text NOT NULL,
    offer_kind text NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT offers_offer_kind_check CHECK ((offer_kind = ANY (ARRAY['one_time'::text, 'trial_then_recurring'::text, 'recurring'::text, 'prepaid'::text]))),
    CONSTRAINT offers_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY catalog.offers FORCE ROW LEVEL SECURITY;


--
-- Name: products; Type: TABLE; Schema: catalog; Owner: -
--

CREATE TABLE catalog.products (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    product_no integer NOT NULL,
    sku text NOT NULL,
    name text NOT NULL,
    default_price_amount bigint NOT NULL,
    currency text NOT NULL,
    is_shippable boolean DEFAULT true NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT products_default_price_amount_check CHECK ((default_price_amount >= 0)),
    CONSTRAINT products_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY catalog.products FORCE ROW LEVEL SECURITY;


--
-- Name: addresses; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.addresses (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    customer_id uuid NOT NULL,
    address_type text NOT NULL,
    line1 text NOT NULL,
    line2 text,
    city text NOT NULL,
    region text,
    postal_code text NOT NULL,
    country_code text NOT NULL,
    is_default boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT addresses_address_type_check CHECK ((address_type = ANY (ARRAY['billing'::text, 'shipping'::text])))
);

ALTER TABLE ONLY crm.addresses FORCE ROW LEVEL SECURITY;


--
-- Name: customers; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.customers (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    customer_no text NOT NULL,
    email text NOT NULL,
    phone text,
    phone_raw text,
    first_name text,
    last_name text,
    status text DEFAULT 'active'::text NOT NULL,
    blocked_at timestamp with time zone,
    block_reason_code_id uuid,
    merged_into_customer_id uuid,
    origin text DEFAULT 'native'::text NOT NULL,
    extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT customers_email_check CHECK ((email ~~ '%_@_%'::text)),
    CONSTRAINT customers_origin_check CHECK ((origin = ANY (ARRAY['native'::text, 'imported'::text]))),
    CONSTRAINT customers_status_check CHECK ((status = ANY (ARRAY['active'::text, 'blocked'::text, 'inactive'::text])))
);

ALTER TABLE ONLY crm.customers FORCE ROW LEVEL SECURITY;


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
-- Name: payment_method_tokens; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.payment_method_tokens (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    payment_method_id uuid NOT NULL,
    token_kind text NOT NULL,
    provider_code text NOT NULL,
    provider_account_id uuid,
    token text NOT NULL,
    token_scope text,
    status text DEFAULT 'active'::text NOT NULL,
    expires_at timestamp with time zone,
    revoked_at timestamp with time zone,
    last_used_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT payment_method_tokens_status_check CHECK ((status = ANY (ARRAY['active'::text, 'suspended'::text, 'revoked'::text, 'expired'::text]))),
    CONSTRAINT payment_method_tokens_token_check CHECK ((token ~~ 'tok\_%'::text)),
    CONSTRAINT payment_method_tokens_token_kind_check CHECK ((token_kind = ANY (ARRAY['vault'::text, 'psp'::text, 'network_token'::text, 'billing_agreement'::text, 'provider_customer'::text, 'bank_mandate'::text])))
);

ALTER TABLE ONLY crm.payment_method_tokens FORCE ROW LEVEL SECURITY;


--
-- Name: payment_methods; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.payment_methods (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    customer_id uuid NOT NULL,
    method_type text NOT NULL,
    method_family text NOT NULL,
    display_label text NOT NULL,
    fingerprint text,
    fingerprint_scope text,
    holder_name text,
    country text,
    bin text,
    last4 text,
    brand text,
    funding text,
    exp_month integer,
    exp_year integer,
    par text,
    issuer_name text,
    issuer_country text,
    details jsonb DEFAULT '{}'::jsonb NOT NULL,
    billing_address_id uuid,
    status text DEFAULT 'active'::text NOT NULL,
    replaced_by_payment_method_id uuid,
    cof_status text DEFAULT 'none'::text NOT NULL,
    cvv_expires_at timestamp with time zone,
    is_account_updater_enrolled boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT payment_methods_bin_check CHECK ((bin ~ '^[0-9]{6,8}$'::text)),
    CONSTRAINT payment_methods_card_fields_check CHECK (((method_family <> 'card'::text) OR ((bin IS NOT NULL) AND (last4 IS NOT NULL) AND (brand IS NOT NULL) AND (exp_month IS NOT NULL) AND (exp_year IS NOT NULL)))),
    CONSTRAINT payment_methods_cof_status_check CHECK ((cof_status = ANY (ARRAY['none'::text, 'established'::text, 'invalid'::text]))),
    CONSTRAINT payment_methods_exp_month_check CHECK (((exp_month >= 1) AND (exp_month <= 12))),
    CONSTRAINT payment_methods_exp_year_check CHECK (((exp_year >= 2000) AND (exp_year <= 2100))),
    CONSTRAINT payment_methods_fingerprint_check CHECK (((fingerprint IS NULL) = (fingerprint_scope IS NULL))),
    CONSTRAINT payment_methods_last4_check CHECK ((last4 ~ '^[0-9]{4}$'::text)),
    CONSTRAINT payment_methods_method_check CHECK (((method_type = 'card'::text) AND (method_family = 'card'::text))),
    CONSTRAINT payment_methods_status_check CHECK ((status = ANY (ARRAY['active'::text, 'expired'::text, 'replaced'::text, 'closed'::text, 'revoked'::text, 'inactive'::text])))
);

ALTER TABLE ONLY crm.payment_methods FORCE ROW LEVEL SECURITY;


--
-- Name: mids; Type: TABLE; Schema: merchant; Owner: -
--

CREATE TABLE merchant.mids (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    provider_account_id uuid NOT NULL,
    mid_kind text DEFAULT 'acquirer_mid'::text NOT NULL,
    gateway_no integer NOT NULL,
    external_ref text,
    name text NOT NULL,
    alias text,
    mid_number text,
    descriptor text NOT NULL,
    descriptor_phone text,
    mcc text,
    acquirer text,
    corp text,
    processor_platform text,
    settlement_currency text NOT NULL,
    presentment_currencies text[] DEFAULT '{}'::text[] NOT NULL,
    accepted_method_types text[] DEFAULT '{card}'::text[] NOT NULL,
    accepted_card_brands text[],
    status text DEFAULT 'active'::text NOT NULL,
    opened_on date,
    closed_on date,
    close_reason text,
    extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT mids_mcc_check CHECK ((mcc ~ '^[0-9]{4}$'::text)),
    CONSTRAINT mids_mid_kind_check CHECK ((mid_kind = ANY (ARRAY['acquirer_mid'::text, 'psp_merchant_account'::text, 'wallet_payee'::text, 'bnpl_merchant'::text, 'bank_creditor'::text, 'crypto_merchant'::text]))),
    CONSTRAINT mids_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text, 'closed'::text])))
);

ALTER TABLE ONLY merchant.mids FORCE ROW LEVEL SECURITY;


--
-- Name: provider_accounts; Type: TABLE; Schema: merchant; Owner: -
--

CREATE TABLE merchant.provider_accounts (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    provider_code text NOT NULL,
    connector_type text NOT NULL,
    name text NOT NULL,
    environment text NOT NULL,
    is_legacy boolean DEFAULT false NOT NULL,
    external_account_id text,
    api_base_url text,
    credentials_secret_ref text,
    webhook_secret_ref text,
    timezone text,
    status text DEFAULT 'active'::text NOT NULL,
    settings jsonb DEFAULT '{}'::jsonb NOT NULL,
    extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT provider_accounts_connector_type_check CHECK ((connector_type = ANY (ARRAY['payment_processor'::text, 'authentication'::text, 'vault'::text, 'fraud'::text, 'payout'::text, 'messaging'::text]))),
    CONSTRAINT provider_accounts_credentials_check CHECK ((is_legacy OR (credentials_secret_ref IS NOT NULL))),
    CONSTRAINT provider_accounts_environment_check CHECK ((environment = ANY (ARRAY['live'::text, 'test'::text]))),
    CONSTRAINT provider_accounts_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY merchant.provider_accounts FORCE ROW LEVEL SECURITY;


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
-- Name: decline_codes; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.decline_codes (
    code text NOT NULL,
    description text NOT NULL,
    category text NOT NULL,
    is_hard boolean DEFAULT false NOT NULL,
    is_retryable boolean DEFAULT true NOT NULL,
    needs_updated_card boolean DEFAULT false NOT NULL,
    beast_decline_group text,
    customer_message text,
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT decline_codes_category_check CHECK ((category = ANY (ARRAY['issuer_never'::text, 'issuer_later'::text, 'data_quality'::text, 'generic'::text, 'gateway_rule'::text, 'fraud'::text, 'system'::text])))
);


--
-- Name: order_types; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.order_types (
    code text NOT NULL,
    name text NOT NULL,
    is_subscription boolean DEFAULT false NOT NULL,
    beast_sales_type text NOT NULL,
    is_active boolean DEFAULT true NOT NULL
);


--
-- Name: providers; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.providers (
    code text NOT NULL,
    name text NOT NULL,
    capabilities text[] DEFAULT '{}'::text[] NOT NULL,
    is_active boolean DEFAULT true NOT NULL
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
-- Name: transaction_types; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.transaction_types (
    code text NOT NULL,
    name text NOT NULL,
    moves_money boolean NOT NULL,
    sign smallint NOT NULL,
    is_attempt boolean NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT transaction_types_sign_check CHECK ((sign = ANY (ARRAY['-1'::integer, 0, 1])))
);


--
-- Name: order_counters; Type: TABLE; Schema: sales; Owner: -
--

CREATE TABLE sales.order_counters (
    client_id bigint NOT NULL,
    next_order_no bigint DEFAULT 100001 NOT NULL
);

ALTER TABLE ONLY sales.order_counters FORCE ROW LEVEL SECURITY;


--
-- Name: order_items; Type: TABLE; Schema: sales; Owner: -
--

CREATE TABLE sales.order_items (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    order_id uuid NOT NULL,
    subscription_id uuid,
    campaign_offer_id uuid,
    offer_id uuid NOT NULL,
    offer_cycle_id uuid,
    product_id uuid NOT NULL,
    role text NOT NULL,
    "position" integer NOT NULL,
    quantity integer DEFAULT 1 NOT NULL,
    unit_price_amount bigint NOT NULL,
    total_amount bigint NOT NULL,
    currency text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT order_items_quantity_check CHECK ((quantity > 0)),
    CONSTRAINT order_items_role_check CHECK ((role = ANY (ARRAY['main'::text, 'upsell'::text]))),
    CONSTRAINT order_items_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'paid'::text, 'failed'::text, 'refunded'::text, 'cancelled'::text]))),
    CONSTRAINT order_items_total_amount_check CHECK ((total_amount = (unit_price_amount * quantity)))
);

ALTER TABLE ONLY sales.order_items FORCE ROW LEVEL SECURITY;


--
-- Name: orders; Type: TABLE; Schema: sales; Owner: -
--

CREATE TABLE sales.orders (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    order_no bigint NOT NULL,
    client_order_ref text,
    order_type text NOT NULL,
    customer_id uuid NOT NULL,
    campaign_id uuid NOT NULL,
    subscription_id uuid,
    cycle_no integer,
    parent_order_id uuid,
    root_order_id uuid NOT NULL,
    lineage_source text DEFAULT 'native'::text NOT NULL,
    affiliate_ref_raw text,
    sub_id_raw text,
    click_id text,
    sub_ids jsonb DEFAULT '{}'::jsonb NOT NULL,
    utm jsonb DEFAULT '{}'::jsonb NOT NULL,
    traffic_tag text,
    funnel_ref text,
    landing_url text,
    ip inet,
    user_agent text,
    billing_address_id uuid,
    shipping_address_id uuid,
    billing_address_snapshot jsonb,
    shipping_address_snapshot jsonb,
    currency text NOT NULL,
    subtotal_amount bigint NOT NULL,
    shipping_amount bigint DEFAULT 0 NOT NULL,
    tax_amount bigint DEFAULT 0 NOT NULL,
    total_amount bigint NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    reject_reason_code_id uuid,
    capture_mode text DEFAULT 'per_charge'::text NOT NULL,
    is_test boolean DEFAULT false NOT NULL,
    is_excluded_from_reporting boolean DEFAULT false NOT NULL,
    is_fraud boolean DEFAULT false NOT NULL,
    created_by_user_id uuid,
    created_by_api_key_id uuid,
    placed_at timestamp with time zone DEFAULT now() NOT NULL,
    origin text DEFAULT 'native'::text NOT NULL,
    extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    CONSTRAINT orders_amounts_check CHECK (((subtotal_amount >= 0) AND (shipping_amount >= 0) AND (tax_amount >= 0) AND (total_amount = ((subtotal_amount + shipping_amount) + tax_amount)))),
    CONSTRAINT orders_capture_mode_check CHECK ((capture_mode = ANY (ARRAY['per_charge'::text, 'combined'::text]))),
    CONSTRAINT orders_lineage_source_check CHECK ((lineage_source = ANY (ARRAY['native'::text, 'source_field'::text, 'inferred'::text]))),
    CONSTRAINT orders_origin_check CHECK ((origin = ANY (ARRAY['native'::text, 'imported'::text]))),
    CONSTRAINT orders_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'approved'::text, 'declined'::text, 'partially_refunded'::text, 'refunded'::text, 'voided'::text, 'cancelled'::text, 'rejected'::text, 'failed'::text])))
);

ALTER TABLE ONLY sales.orders FORCE ROW LEVEL SECURITY;


--
-- Name: transactions; Type: TABLE; Schema: sales; Owner: -
--

CREATE TABLE sales.transactions (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    order_id uuid NOT NULL,
    order_item_id uuid,
    subscription_id uuid,
    transaction_type text NOT NULL,
    charge_role text,
    root_transaction_id uuid NOT NULL,
    retry_of_transaction_id uuid,
    attempt_no integer DEFAULT 1 NOT NULL,
    retry_kind text,
    parent_transaction_id uuid,
    reason_code_id uuid,
    method_type text DEFAULT 'card'::text NOT NULL,
    method_family text DEFAULT 'card'::text NOT NULL,
    payment_method_id uuid,
    payment_method_token_id uuid,
    provider_account_id uuid NOT NULL,
    mid_id uuid NOT NULL,
    routing_decision_ref uuid,
    amount bigint NOT NULL,
    currency text NOT NULL,
    initiated_by text NOT NULL,
    cof_type text DEFAULT 'none'::text NOT NULL,
    initial_provider_txn_id_sent text,
    is_cvv_sent boolean DEFAULT false NOT NULL,
    source text NOT NULL,
    card_bin text,
    card_last4 text,
    card_brand text,
    descriptor_sent text,
    idempotency_key text,
    actor_user_id uuid,
    actor_api_key_id uuid,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    origin text DEFAULT 'native'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    failure_source text,
    decline_code text,
    advice_code text,
    raw_response_code text,
    raw_response_text text,
    issuer_response_code text,
    issuer_response_text text,
    raw_response_class text,
    merchant_advice_code text,
    provider_txn_id text,
    provider_txn_ref_2 text,
    network_txn_id text,
    network_txn_link_id text,
    par text,
    arn text,
    auth_code text,
    eci text,
    avs_result_raw text,
    cvv_result_raw text,
    avs_street text,
    avs_postal text,
    cvv_check text,
    amount_authorized bigint,
    processed_amount bigint,
    processed_currency text,
    provider_data jsonb DEFAULT '{}'::jsonb NOT NULL,
    processed_at timestamp with time zone,
    resolved_by text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT transactions_amount_check CHECK ((amount >= 0)),
    CONSTRAINT transactions_attempt_no_check CHECK ((attempt_no >= 1)),
    CONSTRAINT transactions_card_fields_check CHECK (((method_family <> 'card'::text) OR (transaction_type <> ALL (ARRAY['sale'::text, 'auth'::text, 'verify'::text])) OR ((card_bin IS NOT NULL) AND (card_last4 IS NOT NULL) AND (card_brand IS NOT NULL)))),
    CONSTRAINT transactions_charge_role_check CHECK ((charge_role = ANY (ARRAY['initial'::text, 'upsell'::text, 'rebill'::text]))),
    CONSTRAINT transactions_cof_type_check CHECK ((cof_type = ANY (ARRAY['cit_first_store'::text, 'cit_stored'::text, 'mit_recurring'::text, 'mit_ucof'::text, 'mit_resubmission'::text, 'none'::text]))),
    CONSTRAINT transactions_cvv_check CHECK ((NOT (is_cvv_sent AND (initiated_by = 'merchant'::text)))),
    CONSTRAINT transactions_failure_source_check CHECK (((failure_source = ANY (ARRAY['issuer'::text, 'gateway_rule'::text, 'fraud_screen'::text, 'provider_error'::text, 'timeout'::text, 'not_sent'::text])) AND (status = ANY (ARRAY['declined'::text, 'failed'::text])))),
    CONSTRAINT transactions_initiated_by_check CHECK ((initiated_by = ANY (ARRAY['customer'::text, 'merchant'::text]))),
    CONSTRAINT transactions_method_check CHECK (((method_type = 'card'::text) AND (method_family = 'card'::text))),
    CONSTRAINT transactions_origin_check CHECK ((origin = ANY (ARRAY['native'::text, 'imported'::text]))),
    CONSTRAINT transactions_refund_parent_check CHECK (((transaction_type <> ALL (ARRAY['refund'::text, 'void'::text, 'capture'::text])) OR (parent_transaction_id IS NOT NULL))),
    CONSTRAINT transactions_resolved_by_check CHECK ((resolved_by = ANY (ARRAY['sync'::text, 'reconciliation'::text, 'webhook'::text, 'import'::text]))),
    CONSTRAINT transactions_retry_kind_check CHECK ((retry_kind = ANY (ARRAY['cascade'::text, 'customer_resubmit'::text, 'dunning'::text, 'reprocess'::text, 'manual'::text]))),
    CONSTRAINT transactions_source_check CHECK ((source = ANY (ARRAY['api'::text, 'scheduler'::text, 'webhook'::text, 'agent'::text, 'partner'::text, 'reconciliation'::text, 'import'::text]))),
    CONSTRAINT transactions_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'requires_action'::text, 'processing'::text, 'unknown'::text, 'approved'::text, 'declined'::text, 'failed'::text, 'cancelled'::text])))
);

ALTER TABLE ONLY sales.transactions FORCE ROW LEVEL SECURITY;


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
-- Name: campaign_mids campaign_mids_client_id_campaign_id_mid_id_key; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaign_mids
    ADD CONSTRAINT campaign_mids_client_id_campaign_id_mid_id_key UNIQUE (client_id, campaign_id, mid_id);


--
-- Name: campaign_mids campaign_mids_pkey; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaign_mids
    ADD CONSTRAINT campaign_mids_pkey PRIMARY KEY (client_id, id);


--
-- Name: campaign_offers campaign_offers_client_id_campaign_id_position_key; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaign_offers
    ADD CONSTRAINT campaign_offers_client_id_campaign_id_position_key UNIQUE (client_id, campaign_id, "position");


--
-- Name: campaign_offers campaign_offers_pkey; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaign_offers
    ADD CONSTRAINT campaign_offers_pkey PRIMARY KEY (client_id, id);


--
-- Name: campaigns campaigns_client_id_campaign_no_key; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaigns
    ADD CONSTRAINT campaigns_client_id_campaign_no_key UNIQUE (client_id, campaign_no);


--
-- Name: campaigns campaigns_pkey; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaigns
    ADD CONSTRAINT campaigns_pkey PRIMARY KEY (client_id, id);


--
-- Name: offer_cycles offer_cycles_client_id_offer_id_cycle_no_key; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.offer_cycles
    ADD CONSTRAINT offer_cycles_client_id_offer_id_cycle_no_key UNIQUE (client_id, offer_id, cycle_no);


--
-- Name: offer_cycles offer_cycles_pkey; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.offer_cycles
    ADD CONSTRAINT offer_cycles_pkey PRIMARY KEY (client_id, id);


--
-- Name: offers offers_pkey; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.offers
    ADD CONSTRAINT offers_pkey PRIMARY KEY (client_id, id);


--
-- Name: products products_client_id_product_no_key; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.products
    ADD CONSTRAINT products_client_id_product_no_key UNIQUE (client_id, product_no);


--
-- Name: products products_client_id_sku_key; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.products
    ADD CONSTRAINT products_client_id_sku_key UNIQUE (client_id, sku);


--
-- Name: products products_pkey; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.products
    ADD CONSTRAINT products_pkey PRIMARY KEY (client_id, id);


--
-- Name: addresses addresses_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.addresses
    ADD CONSTRAINT addresses_pkey PRIMARY KEY (client_id, id);


--
-- Name: customers customers_client_id_customer_no_key; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.customers
    ADD CONSTRAINT customers_client_id_customer_no_key UNIQUE (client_id, customer_no);


--
-- Name: customers customers_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.customers
    ADD CONSTRAINT customers_pkey PRIMARY KEY (client_id, id);


--
-- Name: notes notes_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.notes
    ADD CONSTRAINT notes_pkey PRIMARY KEY (client_id, id);


--
-- Name: payment_method_tokens payment_method_tokens_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.payment_method_tokens
    ADD CONSTRAINT payment_method_tokens_pkey PRIMARY KEY (client_id, id);


--
-- Name: payment_method_tokens payment_method_tokens_token_key; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.payment_method_tokens
    ADD CONSTRAINT payment_method_tokens_token_key UNIQUE NULLS NOT DISTINCT (client_id, provider_code, provider_account_id, token);


--
-- Name: payment_methods payment_methods_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.payment_methods
    ADD CONSTRAINT payment_methods_pkey PRIMARY KEY (client_id, id);


--
-- Name: mids mids_client_id_gateway_no_key; Type: CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mids
    ADD CONSTRAINT mids_client_id_gateway_no_key UNIQUE (client_id, gateway_no);


--
-- Name: mids mids_client_id_provider_account_id_external_ref_key; Type: CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mids
    ADD CONSTRAINT mids_client_id_provider_account_id_external_ref_key UNIQUE (client_id, provider_account_id, external_ref);


--
-- Name: mids mids_pkey; Type: CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mids
    ADD CONSTRAINT mids_pkey PRIMARY KEY (client_id, id);


--
-- Name: provider_accounts provider_accounts_pkey; Type: CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.provider_accounts
    ADD CONSTRAINT provider_accounts_pkey PRIMARY KEY (client_id, id);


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
-- Name: decline_codes decline_codes_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.decline_codes
    ADD CONSTRAINT decline_codes_pkey PRIMARY KEY (code);


--
-- Name: order_types order_types_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.order_types
    ADD CONSTRAINT order_types_pkey PRIMARY KEY (code);


--
-- Name: providers providers_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.providers
    ADD CONSTRAINT providers_pkey PRIMARY KEY (code);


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
-- Name: transaction_types transaction_types_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.transaction_types
    ADD CONSTRAINT transaction_types_pkey PRIMARY KEY (code);


--
-- Name: order_counters order_counters_pkey; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.order_counters
    ADD CONSTRAINT order_counters_pkey PRIMARY KEY (client_id);


--
-- Name: order_items order_items_pkey; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.order_items
    ADD CONSTRAINT order_items_pkey PRIMARY KEY (client_id, id);


--
-- Name: orders orders_client_id_order_no_key; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_client_id_order_no_key UNIQUE (client_id, order_no);


--
-- Name: orders orders_pkey; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_pkey PRIMARY KEY (client_id, id);


--
-- Name: transactions transactions_pkey; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_pkey PRIMARY KEY (client_id, id);


--
-- Name: transactions transactions_provider_txn_key; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_provider_txn_key UNIQUE (client_id, provider_account_id, provider_txn_id);


--
-- Name: addresses_client_id_customer_id_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX addresses_client_id_customer_id_idx ON crm.addresses USING btree (client_id, customer_id);


--
-- Name: customers_client_id_email_key; Type: INDEX; Schema: crm; Owner: -
--

CREATE UNIQUE INDEX customers_client_id_email_key ON crm.customers USING btree (client_id, lower(email)) WHERE ((merged_into_customer_id IS NULL) AND (deactivated_at IS NULL));


--
-- Name: customers_client_id_last_name_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX customers_client_id_last_name_idx ON crm.customers USING btree (client_id, lower(last_name));


--
-- Name: customers_client_id_phone_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX customers_client_id_phone_idx ON crm.customers USING btree (client_id, phone);


--
-- Name: notes_client_id_entity_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX notes_client_id_entity_idx ON crm.notes USING btree (client_id, entity_type, entity_id, created_at);


--
-- Name: payment_methods_client_id_customer_id_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX payment_methods_client_id_customer_id_idx ON crm.payment_methods USING btree (client_id, customer_id);


--
-- Name: payment_methods_client_id_last4_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX payment_methods_client_id_last4_idx ON crm.payment_methods USING btree (client_id, last4);


--
-- Name: payment_methods_fingerprint_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX payment_methods_fingerprint_idx ON crm.payment_methods USING btree (client_id, fingerprint_scope, fingerprint);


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
-- Name: order_items_client_id_order_id_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX order_items_client_id_order_id_idx ON sales.order_items USING btree (client_id, order_id);


--
-- Name: orders_client_id_client_order_ref_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX orders_client_id_client_order_ref_idx ON sales.orders USING btree (client_id, client_order_ref);


--
-- Name: orders_client_id_customer_id_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX orders_client_id_customer_id_idx ON sales.orders USING btree (client_id, customer_id);


--
-- Name: orders_client_id_placed_at_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX orders_client_id_placed_at_idx ON sales.orders USING btree (client_id, placed_at);


--
-- Name: orders_client_id_root_order_id_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX orders_client_id_root_order_id_idx ON sales.orders USING btree (client_id, root_order_id);


--
-- Name: transactions_client_id_created_at_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX transactions_client_id_created_at_idx ON sales.transactions USING btree (client_id, created_at);


--
-- Name: transactions_client_id_idempotency_key_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX transactions_client_id_idempotency_key_idx ON sales.transactions USING btree (client_id, idempotency_key) WHERE (idempotency_key IS NOT NULL);


--
-- Name: transactions_client_id_mid_id_created_at_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX transactions_client_id_mid_id_created_at_idx ON sales.transactions USING btree (client_id, mid_id, created_at);


--
-- Name: transactions_client_id_order_id_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX transactions_client_id_order_id_idx ON sales.transactions USING btree (client_id, order_id);


--
-- Name: transactions_client_id_parent_transaction_id_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX transactions_client_id_parent_transaction_id_idx ON sales.transactions USING btree (client_id, parent_transaction_id) WHERE (parent_transaction_id IS NOT NULL);


--
-- Name: transactions_client_id_root_transaction_id_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX transactions_client_id_root_transaction_id_idx ON sales.transactions USING btree (client_id, root_transaction_id);


--
-- Name: transactions_unresolved_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX transactions_unresolved_idx ON sales.transactions USING btree (client_id) WHERE (status = ANY (ARRAY['unknown'::text, 'processing'::text]));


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
-- Name: campaign_mids set_updated_at; Type: TRIGGER; Schema: catalog; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.campaign_mids FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: campaign_offers set_updated_at; Type: TRIGGER; Schema: catalog; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.campaign_offers FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: campaigns set_updated_at; Type: TRIGGER; Schema: catalog; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.campaigns FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: offer_cycles set_updated_at; Type: TRIGGER; Schema: catalog; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.offer_cycles FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: offers set_updated_at; Type: TRIGGER; Schema: catalog; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.offers FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: products set_updated_at; Type: TRIGGER; Schema: catalog; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.products FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: notes forbid_change; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON crm.notes FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: addresses set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.addresses FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: customers set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.customers FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: payment_method_tokens set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.payment_method_tokens FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: payment_methods set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.payment_methods FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: mids set_updated_at; Type: TRIGGER; Schema: merchant; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.mids FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: provider_accounts set_updated_at; Type: TRIGGER; Schema: merchant; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.provider_accounts FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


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
-- Name: transactions check_reason_code; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER check_reason_code BEFORE INSERT ON sales.transactions FOR EACH ROW EXECUTE FUNCTION platform.check_reason_code();


--
-- Name: transactions check_refund_cap; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER check_refund_cap BEFORE INSERT ON sales.transactions FOR EACH ROW EXECUTE FUNCTION sales.check_refund_cap();


--
-- Name: transactions forbid_delete; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER forbid_delete BEFORE DELETE ON sales.transactions FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: transactions forward_only; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER forward_only BEFORE UPDATE ON sales.transactions FOR EACH ROW EXECUTE FUNCTION sales.transactions_forward_only();


--
-- Name: order_items set_updated_at; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON sales.order_items FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: orders set_updated_at; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON sales.orders FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: api_keys api_keys_client_id_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.api_keys
    ADD CONSTRAINT api_keys_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: campaign_mids campaign_mids_campaign_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaign_mids
    ADD CONSTRAINT campaign_mids_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns(client_id, id);


--
-- Name: campaign_mids campaign_mids_mid_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaign_mids
    ADD CONSTRAINT campaign_mids_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: campaign_offers campaign_offers_campaign_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaign_offers
    ADD CONSTRAINT campaign_offers_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns(client_id, id);


--
-- Name: campaign_offers campaign_offers_offer_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaign_offers
    ADD CONSTRAINT campaign_offers_offer_fkey FOREIGN KEY (client_id, offer_id) REFERENCES catalog.offers(client_id, id);


--
-- Name: campaigns campaigns_client_id_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaigns
    ADD CONSTRAINT campaigns_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: campaigns campaigns_currency_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.campaigns
    ADD CONSTRAINT campaigns_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: offer_cycles offer_cycles_currency_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.offer_cycles
    ADD CONSTRAINT offer_cycles_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: offer_cycles offer_cycles_offer_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.offer_cycles
    ADD CONSTRAINT offer_cycles_offer_fkey FOREIGN KEY (client_id, offer_id) REFERENCES catalog.offers(client_id, id);


--
-- Name: offer_cycles offer_cycles_product_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.offer_cycles
    ADD CONSTRAINT offer_cycles_product_fkey FOREIGN KEY (client_id, product_id) REFERENCES catalog.products(client_id, id);


--
-- Name: offers offers_client_id_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.offers
    ADD CONSTRAINT offers_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: products products_client_id_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.products
    ADD CONSTRAINT products_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: products products_currency_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.products
    ADD CONSTRAINT products_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: addresses addresses_country_code_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.addresses
    ADD CONSTRAINT addresses_country_code_fkey FOREIGN KEY (country_code) REFERENCES ref.countries(code);


--
-- Name: addresses addresses_customer_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.addresses
    ADD CONSTRAINT addresses_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers(client_id, id);


--
-- Name: customers customers_client_id_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.customers
    ADD CONSTRAINT customers_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: notes notes_client_id_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.notes
    ADD CONSTRAINT notes_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: payment_method_tokens payment_method_tokens_payment_method_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.payment_method_tokens
    ADD CONSTRAINT payment_method_tokens_payment_method_fkey FOREIGN KEY (client_id, payment_method_id) REFERENCES crm.payment_methods(client_id, id);


--
-- Name: payment_method_tokens payment_method_tokens_provider_account_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.payment_method_tokens
    ADD CONSTRAINT payment_method_tokens_provider_account_fkey FOREIGN KEY (client_id, provider_account_id) REFERENCES merchant.provider_accounts(client_id, id);


--
-- Name: payment_method_tokens payment_method_tokens_provider_code_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.payment_method_tokens
    ADD CONSTRAINT payment_method_tokens_provider_code_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers(code);


--
-- Name: payment_methods payment_methods_billing_address_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.payment_methods
    ADD CONSTRAINT payment_methods_billing_address_fkey FOREIGN KEY (client_id, billing_address_id) REFERENCES crm.addresses(client_id, id);


--
-- Name: payment_methods payment_methods_customer_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.payment_methods
    ADD CONSTRAINT payment_methods_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers(client_id, id);


--
-- Name: mids mids_provider_account_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mids
    ADD CONSTRAINT mids_provider_account_fkey FOREIGN KEY (client_id, provider_account_id) REFERENCES merchant.provider_accounts(client_id, id);


--
-- Name: mids mids_settlement_currency_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mids
    ADD CONSTRAINT mids_settlement_currency_fkey FOREIGN KEY (settlement_currency) REFERENCES ref.currencies(code);


--
-- Name: provider_accounts provider_accounts_client_id_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.provider_accounts
    ADD CONSTRAINT provider_accounts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: provider_accounts provider_accounts_provider_code_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.provider_accounts
    ADD CONSTRAINT provider_accounts_provider_code_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers(code);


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
-- Name: order_counters order_counters_client_id_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.order_counters
    ADD CONSTRAINT order_counters_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: order_items order_items_campaign_offer_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.order_items
    ADD CONSTRAINT order_items_campaign_offer_fkey FOREIGN KEY (client_id, campaign_offer_id) REFERENCES catalog.campaign_offers(client_id, id);


--
-- Name: order_items order_items_offer_cycle_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.order_items
    ADD CONSTRAINT order_items_offer_cycle_fkey FOREIGN KEY (client_id, offer_cycle_id) REFERENCES catalog.offer_cycles(client_id, id);


--
-- Name: order_items order_items_offer_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.order_items
    ADD CONSTRAINT order_items_offer_fkey FOREIGN KEY (client_id, offer_id) REFERENCES catalog.offers(client_id, id);


--
-- Name: order_items order_items_order_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.order_items
    ADD CONSTRAINT order_items_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders(client_id, id);


--
-- Name: order_items order_items_product_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.order_items
    ADD CONSTRAINT order_items_product_fkey FOREIGN KEY (client_id, product_id) REFERENCES catalog.products(client_id, id);


--
-- Name: orders orders_billing_address_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_billing_address_fkey FOREIGN KEY (client_id, billing_address_id) REFERENCES crm.addresses(client_id, id);


--
-- Name: orders orders_campaign_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns(client_id, id);


--
-- Name: orders orders_currency_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: orders orders_customer_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers(client_id, id);


--
-- Name: orders orders_order_type_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_order_type_fkey FOREIGN KEY (order_type) REFERENCES ref.order_types(code);


--
-- Name: orders orders_shipping_address_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_shipping_address_fkey FOREIGN KEY (client_id, shipping_address_id) REFERENCES crm.addresses(client_id, id);


--
-- Name: transactions transactions_currency_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: transactions transactions_decline_code_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_decline_code_fkey FOREIGN KEY (decline_code) REFERENCES ref.decline_codes(code);


--
-- Name: transactions transactions_mid_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: transactions transactions_order_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders(client_id, id);


--
-- Name: transactions transactions_order_item_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_order_item_fkey FOREIGN KEY (client_id, order_item_id) REFERENCES sales.order_items(client_id, id);


--
-- Name: transactions transactions_parent_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_parent_fkey FOREIGN KEY (client_id, parent_transaction_id) REFERENCES sales.transactions(client_id, id);


--
-- Name: transactions transactions_payment_method_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_payment_method_fkey FOREIGN KEY (client_id, payment_method_id) REFERENCES crm.payment_methods(client_id, id);


--
-- Name: transactions transactions_payment_method_token_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_payment_method_token_fkey FOREIGN KEY (client_id, payment_method_token_id) REFERENCES crm.payment_method_tokens(client_id, id);


--
-- Name: transactions transactions_provider_account_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_provider_account_fkey FOREIGN KEY (client_id, provider_account_id) REFERENCES merchant.provider_accounts(client_id, id);


--
-- Name: transactions transactions_retry_of_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_retry_of_fkey FOREIGN KEY (client_id, retry_of_transaction_id) REFERENCES sales.transactions(client_id, id);


--
-- Name: transactions transactions_root_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_root_fkey FOREIGN KEY (client_id, root_transaction_id) REFERENCES sales.transactions(client_id, id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: transactions transactions_transaction_type_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_transaction_type_fkey FOREIGN KEY (transaction_type) REFERENCES ref.transaction_types(code);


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
-- Name: campaign_mids; Type: ROW SECURITY; Schema: catalog; Owner: -
--

ALTER TABLE catalog.campaign_mids ENABLE ROW LEVEL SECURITY;

--
-- Name: campaign_offers; Type: ROW SECURITY; Schema: catalog; Owner: -
--

ALTER TABLE catalog.campaign_offers ENABLE ROW LEVEL SECURITY;

--
-- Name: campaigns; Type: ROW SECURITY; Schema: catalog; Owner: -
--

ALTER TABLE catalog.campaigns ENABLE ROW LEVEL SECURITY;

--
-- Name: campaign_mids client_isolation; Type: POLICY; Schema: catalog; Owner: -
--

CREATE POLICY client_isolation ON catalog.campaign_mids USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: campaign_offers client_isolation; Type: POLICY; Schema: catalog; Owner: -
--

CREATE POLICY client_isolation ON catalog.campaign_offers USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: campaigns client_isolation; Type: POLICY; Schema: catalog; Owner: -
--

CREATE POLICY client_isolation ON catalog.campaigns USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: offer_cycles client_isolation; Type: POLICY; Schema: catalog; Owner: -
--

CREATE POLICY client_isolation ON catalog.offer_cycles USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: offers client_isolation; Type: POLICY; Schema: catalog; Owner: -
--

CREATE POLICY client_isolation ON catalog.offers USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: products client_isolation; Type: POLICY; Schema: catalog; Owner: -
--

CREATE POLICY client_isolation ON catalog.products USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: offer_cycles; Type: ROW SECURITY; Schema: catalog; Owner: -
--

ALTER TABLE catalog.offer_cycles ENABLE ROW LEVEL SECURITY;

--
-- Name: offers; Type: ROW SECURITY; Schema: catalog; Owner: -
--

ALTER TABLE catalog.offers ENABLE ROW LEVEL SECURITY;

--
-- Name: products; Type: ROW SECURITY; Schema: catalog; Owner: -
--

ALTER TABLE catalog.products ENABLE ROW LEVEL SECURITY;

--
-- Name: addresses; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.addresses ENABLE ROW LEVEL SECURITY;

--
-- Name: addresses client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.addresses USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: customers client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.customers USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: notes client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.notes USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: payment_method_tokens client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.payment_method_tokens USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: payment_methods client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.payment_methods USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: customers; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.customers ENABLE ROW LEVEL SECURITY;

--
-- Name: notes; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.notes ENABLE ROW LEVEL SECURITY;

--
-- Name: payment_method_tokens; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.payment_method_tokens ENABLE ROW LEVEL SECURITY;

--
-- Name: payment_methods; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.payment_methods ENABLE ROW LEVEL SECURITY;

--
-- Name: mids client_isolation; Type: POLICY; Schema: merchant; Owner: -
--

CREATE POLICY client_isolation ON merchant.mids USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: provider_accounts client_isolation; Type: POLICY; Schema: merchant; Owner: -
--

CREATE POLICY client_isolation ON merchant.provider_accounts USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: mids; Type: ROW SECURITY; Schema: merchant; Owner: -
--

ALTER TABLE merchant.mids ENABLE ROW LEVEL SECURITY;

--
-- Name: provider_accounts; Type: ROW SECURITY; Schema: merchant; Owner: -
--

ALTER TABLE merchant.provider_accounts ENABLE ROW LEVEL SECURITY;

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
-- Name: order_counters client_isolation; Type: POLICY; Schema: sales; Owner: -
--

CREATE POLICY client_isolation ON sales.order_counters USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: order_items client_isolation; Type: POLICY; Schema: sales; Owner: -
--

CREATE POLICY client_isolation ON sales.order_items USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: orders client_isolation; Type: POLICY; Schema: sales; Owner: -
--

CREATE POLICY client_isolation ON sales.orders USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: transactions client_isolation; Type: POLICY; Schema: sales; Owner: -
--

CREATE POLICY client_isolation ON sales.transactions USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: order_counters; Type: ROW SECURITY; Schema: sales; Owner: -
--

ALTER TABLE sales.order_counters ENABLE ROW LEVEL SECURITY;

--
-- Name: order_items; Type: ROW SECURITY; Schema: sales; Owner: -
--

ALTER TABLE sales.order_items ENABLE ROW LEVEL SECURITY;

--
-- Name: orders; Type: ROW SECURITY; Schema: sales; Owner: -
--

ALTER TABLE sales.orders ENABLE ROW LEVEL SECURITY;

--
-- Name: transactions; Type: ROW SECURITY; Schema: sales; Owner: -
--

ALTER TABLE sales.transactions ENABLE ROW LEVEL SECURITY;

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
    ('20261211100300'),
    ('20261211110000'),
    ('20261211110100'),
    ('20261211110200'),
    ('20261211110300');
