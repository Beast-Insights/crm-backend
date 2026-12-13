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
-- Name: check_funding_terms_overlap(); Type: FUNCTION; Schema: merchant; Owner: -
--

CREATE FUNCTION merchant.check_funding_terms_overlap() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  PERFORM 1 FROM merchant.mid_funding_terms t
   WHERE t.client_id = NEW.client_id AND t.mid_id = NEW.mid_id AND t.id <> NEW.id
     AND daterange(t.effective_on, t.ended_on) && daterange(NEW.effective_on, NEW.ended_on)
   FOR UPDATE;
  IF FOUND THEN
    RAISE EXCEPTION 'merchant.mid_funding_terms: dates overlap another row for this MID'
      USING ERRCODE = 'exclusion_violation';
  END IF;
  RETURN NEW;
END $$;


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
-- Name: check_reason_code_columns(); Type: FUNCTION; Schema: platform; Owner: -
--

CREATE FUNCTION platform.check_reason_code_columns() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
DECLARE
  col text;
  code_id uuid;
  owner_id bigint;
  found_row boolean;
BEGIN
  FOREACH col IN ARRAY TG_ARGV LOOP
    code_id := (to_jsonb(NEW) ->> col)::uuid;
    CONTINUE WHEN code_id IS NULL;
    found_row := NULL;
    SELECT true, r.client_id INTO found_row, owner_id FROM ref.reason_codes r WHERE r.id = code_id;
    IF found_row IS NULL OR (owner_id IS NOT NULL AND owner_id <> NEW.client_id) THEN
      RAISE EXCEPTION 'reason code % (%) is not available to client %', code_id, col, NEW.client_id
        USING ERRCODE = 'foreign_key_violation';
    END IF;
  END LOOP;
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
-- Name: mandates_forward_only(); Type: FUNCTION; Schema: sales; Owner: -
--

CREATE FUNCTION sales.mandates_forward_only() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  -- the only columns that may change after insert
  movable text[] := ARRAY['status', 'inactive_reason', 'signed_at', 'next_prenotify_due_at',
    'last_prenotified_at', 'reminder_due_at', 'reminder_sent_at', 'confirmation_sent_at',
    'revoked_at', 'revoke_source', 'updated_at'];
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'sales.mandates is insert-only: DELETE is not allowed' USING ERRCODE = 'restrict_violation';
  END IF;
  IF (to_jsonb(OLD) - movable) IS DISTINCT FROM (to_jsonb(NEW) - movable) THEN
    RAISE EXCEPTION 'sales.mandates: new terms are a new row' USING ERRCODE = 'restrict_violation';
  END IF;
  IF OLD.status IS DISTINCT FROM NEW.status AND (
       OLD.status = 'revoked'
       OR (OLD.status = 'inactive' AND NEW.status <> 'revoked')
       OR NEW.status = 'pending') THEN
    RAISE EXCEPTION 'sales.mandates: status % cannot move to %', OLD.status, NEW.status
      USING ERRCODE = 'restrict_violation';
  END IF;
  NEW.updated_at := now();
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
    provider_code text,
    CONSTRAINT api_keys_environment_check CHECK ((environment = ANY (ARRAY['sandbox'::text, 'live'::text]))),
    CONSTRAINT api_keys_kind_check CHECK ((kind = ANY (ARRAY['client'::text, 'partner'::text, 'provider'::text, 'internal'::text]))),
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
-- Name: source_accounts; Type: TABLE; Schema: access; Owner: -
--

CREATE TABLE access.source_accounts (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    provider_code text NOT NULL,
    name text NOT NULL,
    external_account_ref text,
    credentials_secret_ref text,
    source_timezone text NOT NULL,
    money_format text NOT NULL,
    attribution_map jsonb DEFAULT '{}'::jsonb NOT NULL,
    mode text NOT NULL,
    is_fed_to_beast boolean DEFAULT false NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    last_synced_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT source_accounts_mode_check CHECK ((mode = ANY (ARRAY['historical'::text, 'live_sync'::text, 'cutover_parallel'::text]))),
    CONSTRAINT source_accounts_money_format_check CHECK ((money_format = ANY (ARRAY['decimal_string'::text, 'minor_units'::text]))),
    CONSTRAINT source_accounts_status_check CHECK ((status = ANY (ARRAY['active'::text, 'paused'::text, 'inactive'::text])))
);

ALTER TABLE ONLY access.source_accounts FORCE ROW LEVEL SECURITY;


--
-- Name: user_invites; Type: TABLE; Schema: access; Owner: -
--

CREATE TABLE access.user_invites (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    user_id uuid NOT NULL,
    token_hash text NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    accepted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY access.user_invites FORCE ROW LEVEL SECURITY;


--
-- Name: user_mfa_methods; Type: TABLE; Schema: access; Owner: -
--

CREATE TABLE access.user_mfa_methods (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    user_id uuid NOT NULL,
    method text NOT NULL,
    secret_ref text,
    destination_masked text,
    is_default boolean DEFAULT false NOT NULL,
    verified_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT user_mfa_methods_method_check CHECK ((method = ANY (ARRAY['authenticator'::text, 'sms'::text, 'email'::text])))
);

ALTER TABLE ONLY access.user_mfa_methods FORCE ROW LEVEL SECURITY;


--
-- Name: user_sessions; Type: TABLE; Schema: access; Owner: -
--

CREATE TABLE access.user_sessions (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    user_id uuid NOT NULL,
    token_hash text NOT NULL,
    auth_source text NOT NULL,
    mfa_verified_at timestamp with time zone,
    ip inet,
    user_agent text,
    last_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    revoked_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT user_sessions_auth_source_check CHECK ((auth_source = ANY (ARRAY['password'::text, 'beast_cookie'::text])))
);

ALTER TABLE ONLY access.user_sessions FORCE ROW LEVEL SECURITY;


--
-- Name: users; Type: TABLE; Schema: access; Owner: -
--

CREATE TABLE access.users (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    email text NOT NULL,
    full_name text NOT NULL,
    role text NOT NULL,
    status text DEFAULT 'invited'::text NOT NULL,
    auth_subject text,
    beast_user_id text,
    password_hash text,
    last_login_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT users_role_check CHECK ((role = ANY (ARRAY['owner'::text, 'admin'::text, 'agent'::text, 'viewer'::text]))),
    CONSTRAINT users_status_check CHECK ((status = ANY (ARRAY['invited'::text, 'active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY access.users FORCE ROW LEVEL SECURITY;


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
    duplicate_order_window_seconds integer DEFAULT 1200 NOT NULL,
    CONSTRAINT campaigns_duplicate_order_window_check CHECK (((duplicate_order_window_seconds >= 0) AND (duplicate_order_window_seconds <= 86400))),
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
    fulfillment_sku text,
    weight_grams integer,
    CONSTRAINT products_default_price_amount_check CHECK ((default_price_amount >= 0)),
    CONSTRAINT products_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY catalog.products FORCE ROW LEVEL SECURITY;


--
-- Name: site_domains; Type: TABLE; Schema: catalog; Owner: -
--

CREATE TABLE catalog.site_domains (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    site_id uuid NOT NULL,
    hostname text NOT NULL,
    is_primary boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT site_domains_hostname_check CHECK ((hostname = lower(hostname)))
);

ALTER TABLE ONLY catalog.site_domains FORCE ROW LEVEL SECURITY;


--
-- Name: site_mids; Type: TABLE; Schema: catalog; Owner: -
--

CREATE TABLE catalog.site_mids (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    site_id uuid NOT NULL,
    mid_id uuid NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT site_mids_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY catalog.site_mids FORCE ROW LEVEL SECURITY;


--
-- Name: sites; Type: TABLE; Schema: catalog; Owner: -
--

CREATE TABLE catalog.sites (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    site_no integer NOT NULL,
    name text NOT NULL,
    brand_name text,
    default_campaign_id uuid NOT NULL,
    traffic_tag text,
    support_email text,
    support_phone text,
    terms_url text,
    cancel_url text,
    network_offer_ref text,
    status text DEFAULT 'active'::text NOT NULL,
    extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT sites_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY catalog.sites FORCE ROW LEVEL SECURITY;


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
-- Name: affiliate_sites; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.affiliate_sites (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    affiliate_id uuid NOT NULL,
    site_id uuid NOT NULL,
    is_exclusive boolean DEFAULT false NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT affiliate_sites_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY crm.affiliate_sites FORCE ROW LEVEL SECURITY;


--
-- Name: affiliate_subs; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.affiliate_subs (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    affiliate_id uuid NOT NULL,
    sub_code text NOT NULL,
    name text,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT affiliate_subs_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY crm.affiliate_subs FORCE ROW LEVEL SECURITY;


--
-- Name: affiliates; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.affiliates (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    external_ref text NOT NULL,
    name text NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    cpa_amount bigint,
    currency text,
    network_code text,
    network_affiliate_ref text,
    extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT affiliates_cpa_check CHECK (((cpa_amount IS NULL) OR ((cpa_amount >= 0) AND (currency IS NOT NULL)))),
    CONSTRAINT affiliates_status_check CHECK ((status = ANY (ARRAY['active'::text, 'paused'::text, 'inactive'::text])))
);

ALTER TABLE ONLY crm.affiliates FORCE ROW LEVEL SECURITY;


--
-- Name: blocklist_entries; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.blocklist_entries (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    match_type text NOT NULL,
    value_normalized text,
    ip_range cidr,
    bin_from text,
    bin_to text,
    fingerprint_scope text,
    customer_id uuid,
    scope_type text DEFAULT 'all'::text NOT NULL,
    scope_id uuid,
    applies_to text[] DEFAULT '{initial,upsell,straight_sale,rebill,retry}'::text[] NOT NULL,
    action text DEFAULT 'block'::text NOT NULL,
    is_cancel_subscriptions boolean DEFAULT false NOT NULL,
    reason_code_id uuid NOT NULL,
    source text NOT NULL,
    source_dispute_id uuid,
    source_alert_id uuid,
    source_order_id uuid,
    created_by_user_id uuid,
    created_by_api_key_id uuid,
    deactivate_reason text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT blocklist_entries_action_check CHECK ((action = ANY (ARRAY['block'::text, 'review'::text]))),
    CONSTRAINT blocklist_entries_match_type_check CHECK ((match_type = ANY (ARRAY['email'::text, 'email_domain'::text, 'phone'::text, 'ip'::text, 'ip_range'::text, 'card_fingerprint'::text, 'card_bin'::text, 'card_bin_range'::text, 'card_bin_last4'::text, 'address_hash'::text, 'device_id'::text, 'customer'::text]))),
    CONSTRAINT blocklist_entries_scope_check CHECK ((((scope_type = 'all'::text) = (scope_id IS NULL)) AND (scope_type = ANY (ARRAY['all'::text, 'campaign'::text, 'product'::text, 'site'::text])))),
    CONSTRAINT blocklist_entries_source_check CHECK ((source = ANY (ARRAY['agent'::text, 'api'::text, 'dispute_rule'::text, 'alert_rule'::text, 'import'::text, 'provider'::text]))),
    CONSTRAINT blocklist_entries_value_check CHECK (
CASE match_type
    WHEN 'ip_range'::text THEN (ip_range IS NOT NULL)
    WHEN 'card_bin_range'::text THEN ((bin_from IS NOT NULL) AND (bin_to IS NOT NULL))
    WHEN 'customer'::text THEN (customer_id IS NOT NULL)
    WHEN 'card_fingerprint'::text THEN ((value_normalized IS NOT NULL) AND (fingerprint_scope IS NOT NULL))
    ELSE (value_normalized IS NOT NULL)
END)
);

ALTER TABLE ONLY crm.blocklist_entries FORCE ROW LEVEL SECURITY;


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
    source_account_id uuid,
    import_record_id uuid,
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
    network_token_requestor_ref text,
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
-- Name: postback_configs; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.postback_configs (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    affiliate_id uuid,
    campaign_id uuid,
    site_id uuid,
    offer_id uuid,
    event_type text NOT NULL,
    method text DEFAULT 'GET'::text NOT NULL,
    url_template text NOT NULL,
    body_template text,
    secret_ref text,
    adv_event_ref text,
    is_fire_on_prepaid boolean DEFAULT false NOT NULL,
    is_fire_on_retry_approval boolean DEFAULT true NOT NULL,
    delay interval,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT postback_configs_event_type_check CHECK ((event_type = ANY (ARRAY['lead'::text, 'initial_approved'::text, 'upsell_approved'::text, 'rebill_approved'::text, 'refund'::text, 'chargeback'::text, 'cancel'::text]))),
    CONSTRAINT postback_configs_method_check CHECK ((method = ANY (ARRAY['GET'::text, 'POST'::text]))),
    CONSTRAINT postback_configs_status_check CHECK ((status = ANY (ARRAY['active'::text, 'paused'::text, 'inactive'::text]))),
    CONSTRAINT postback_configs_url_check CHECK ((url_template ~ '^https?://'::text))
);

ALTER TABLE ONLY crm.postback_configs FORCE ROW LEVEL SECURITY;


--
-- Name: prospects; Type: TABLE; Schema: crm; Owner: -
--

CREATE TABLE crm.prospects (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    campaign_id uuid NOT NULL,
    site_id uuid,
    email text,
    phone text,
    first_name text,
    last_name text,
    address jsonb DEFAULT '{}'::jsonb NOT NULL,
    affiliate_id uuid,
    affiliate_sub_id uuid,
    click_id text,
    sub_ids jsonb DEFAULT '{}'::jsonb NOT NULL,
    utm jsonb DEFAULT '{}'::jsonb NOT NULL,
    ip inet,
    user_agent text,
    landing_url text,
    status text DEFAULT 'open'::text NOT NULL,
    converted_at timestamp with time zone,
    extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    CONSTRAINT prospects_converted_check CHECK (((status = 'converted'::text) = (converted_at IS NOT NULL))),
    CONSTRAINT prospects_status_check CHECK ((status = ANY (ARRAY['open'::text, 'converted'::text, 'abandoned'::text])))
);

ALTER TABLE ONLY crm.prospects FORCE ROW LEVEL SECURITY;


--
-- Name: alerts; Type: TABLE; Schema: disputes; Owner: -
--

CREATE TABLE disputes.alerts (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    provider_code text NOT NULL,
    provider_alert_id text NOT NULL,
    network_alert_id text,
    alert_source text NOT NULL,
    alert_type text NOT NULL,
    case_type text,
    reason_code text,
    amount bigint NOT NULL,
    currency text NOT NULL,
    alert_on date NOT NULL,
    received_at timestamp with time zone NOT NULL,
    respond_by timestamp with time zone,
    is_action_required boolean DEFAULT true NOT NULL,
    is_refunded_by_network boolean DEFAULT false NOT NULL,
    status text DEFAULT 'new'::text NOT NULL,
    outcome text,
    outcome_raw text,
    outcome_at timestamp with time zone,
    refund_transaction_id uuid,
    is_subscription_cancelled boolean DEFAULT false NOT NULL,
    became_dispute_id uuid,
    arn text,
    auth_code text,
    rrn text,
    card_bin text,
    card_last4 text,
    card_last4_dynamic text,
    par text,
    descriptor text,
    mid_number_raw text,
    txn_on date,
    txn_amount bigint,
    provider_txn_ref text,
    transaction_id uuid,
    order_id uuid,
    customer_id uuid,
    subscription_id uuid,
    mid_id uuid,
    match_method text,
    match_status text DEFAULT 'unmatched'::text NOT NULL,
    matched_at timestamp with time zone,
    raw_payload jsonb NOT NULL,
    origin text DEFAULT 'native'::text NOT NULL,
    source_account_id uuid,
    import_record_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    CONSTRAINT alerts_alert_source_check CHECK ((alert_source = ANY (ARRAY['ethoca'::text, 'cdrn'::text, 'rdr'::text, 'tc40'::text, 'safe'::text]))),
    CONSTRAINT alerts_alert_type_check CHECK ((alert_type = ANY (ARRAY['fraud'::text, 'dispute'::text, 'fraud_report'::text]))),
    CONSTRAINT alerts_match_method_check CHECK ((match_method = ANY (ARRAY['provider_ref'::text, 'arn'::text, 'par'::text, 'auth_amount_date'::text, 'bin_last4_amount_date'::text, 'descriptor'::text]))),
    CONSTRAINT alerts_match_status_check CHECK ((match_status = ANY (ARRAY['matched'::text, 'unmatched'::text, 'review'::text]))),
    CONSTRAINT alerts_origin_check CHECK ((origin = ANY (ARRAY['native'::text, 'imported'::text]))),
    CONSTRAINT alerts_rdr_refund_check CHECK ((NOT (is_refunded_by_network AND (refund_transaction_id IS NOT NULL)))),
    CONSTRAINT alerts_status_check CHECK ((status = ANY (ARRAY['new'::text, 'in_progress'::text, 'responded'::text, 'expired'::text, 'closed'::text])))
);

ALTER TABLE ONLY disputes.alerts FORCE ROW LEVEL SECURITY;


--
-- Name: dispute_updates; Type: TABLE; Schema: disputes; Owner: -
--

CREATE TABLE disputes.dispute_updates (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    dispute_id uuid NOT NULL,
    provider_code text NOT NULL,
    provider_event_id text NOT NULL,
    event_type_raw text NOT NULL,
    stage_to text,
    status_to text,
    amount bigint,
    reason_code text,
    due_at timestamp with time zone,
    occurred_at timestamp with time zone NOT NULL,
    raw_payload jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY disputes.dispute_updates FORCE ROW LEVEL SECURITY;


--
-- Name: disputes; Type: TABLE; Schema: disputes; Owner: -
--

CREATE TABLE disputes.disputes (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    provider_code text NOT NULL,
    provider_case_id text NOT NULL,
    network text NOT NULL,
    network_case_id text,
    method_type text DEFAULT 'card'::text NOT NULL,
    case_type text NOT NULL,
    reason_code text NOT NULL,
    reason_description text,
    reason_normalized text NOT NULL,
    is_fraud boolean DEFAULT false NOT NULL,
    is_contestable boolean DEFAULT true NOT NULL,
    amount bigint NOT NULL,
    currency text NOT NULL,
    chargeback_on date NOT NULL,
    received_at timestamp with time zone NOT NULL,
    response_due_at timestamp with time zone,
    status text DEFAULT 'open'::text NOT NULL,
    outcome_at timestamp with time zone,
    source_tier text NOT NULL,
    source_alert_id uuid,
    arn text,
    auth_code text,
    rrn text,
    card_bin text,
    card_last4 text,
    card_last4_dynamic text,
    par text,
    descriptor text,
    mid_number_raw text,
    txn_on date,
    txn_amount bigint,
    provider_txn_ref text,
    transaction_id uuid,
    order_id uuid,
    customer_id uuid,
    subscription_id uuid,
    mid_id uuid,
    match_method text,
    match_status text DEFAULT 'unmatched'::text NOT NULL,
    matched_at timestamp with time zone,
    raw_payload jsonb NOT NULL,
    origin text DEFAULT 'native'::text NOT NULL,
    source_account_id uuid,
    import_record_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    CONSTRAINT disputes_amount_check CHECK ((amount >= 0)),
    CONSTRAINT disputes_case_type_check CHECK ((case_type = ANY (ARRAY['inquiry'::text, 'chargeback'::text, 'pre_arbitration'::text, 'arbitration'::text]))),
    CONSTRAINT disputes_match_method_check CHECK ((match_method = ANY (ARRAY['provider_ref'::text, 'arn'::text, 'par'::text, 'auth_amount_date'::text, 'bin_last4_amount_date'::text, 'descriptor'::text]))),
    CONSTRAINT disputes_match_status_check CHECK ((match_status = ANY (ARRAY['matched'::text, 'unmatched'::text, 'review'::text]))),
    CONSTRAINT disputes_origin_check CHECK ((origin = ANY (ARRAY['native'::text, 'imported'::text]))),
    CONSTRAINT disputes_reason_normalized_check CHECK ((reason_normalized = ANY (ARRAY['fraud'::text, 'not_received'::text, 'cancelled_recurring'::text, 'not_as_described'::text, 'credit_not_processed'::text, 'duplicate'::text, 'authorization'::text, 'processing'::text, 'unauthorized_debit'::text]))),
    CONSTRAINT disputes_source_tier_check CHECK ((source_tier = ANY (ARRAY['processor'::text, 'provider'::text]))),
    CONSTRAINT disputes_status_check CHECK ((status = ANY (ARRAY['open'::text, 'won'::text, 'lost'::text, 'accepted'::text, 'expired'::text])))
);

ALTER TABLE ONLY disputes.disputes FORCE ROW LEVEL SECURITY;


--
-- Name: bank_accounts; Type: TABLE; Schema: merchant; Owner: -
--

CREATE TABLE merchant.bank_accounts (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    bank_name text NOT NULL,
    account_last4 text NOT NULL,
    currency text NOT NULL,
    feed_provider_code text,
    feed_secret_ref text,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT bank_accounts_last4_check CHECK ((account_last4 ~ '^[0-9]{4}$'::text)),
    CONSTRAINT bank_accounts_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY merchant.bank_accounts FORCE ROW LEVEL SECURITY;


--
-- Name: mid_external_ids; Type: TABLE; Schema: merchant; Owner: -
--

CREATE TABLE merchant.mid_external_ids (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    mid_id uuid NOT NULL,
    provider_code text NOT NULL,
    id_kind text NOT NULL,
    value text NOT NULL,
    effective_on date NOT NULL,
    ended_on date,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT mid_external_ids_id_kind_check CHECK ((id_kind = ANY (ARRAY['merchant_number'::text, 'terminal_id'::text, 'processor_mid'::text, 'descriptor'::text, 'ach_company_id'::text, 'bank_memo_pattern'::text])))
);

ALTER TABLE ONLY merchant.mid_external_ids FORCE ROW LEVEL SECURITY;


--
-- Name: mid_funding_terms; Type: TABLE; Schema: merchant; Owner: -
--

CREATE TABLE merchant.mid_funding_terms (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    mid_id uuid NOT NULL,
    processor_account_id uuid NOT NULL,
    bank_account_id uuid NOT NULL,
    funding_delay_days smallint NOT NULL,
    business_day_calendar text DEFAULT 'us_ach'::text NOT NULL,
    grace_days smallint DEFAULT 2 NOT NULL,
    fee_settlement text NOT NULL,
    reserve_type text DEFAULT 'none'::text NOT NULL,
    reserve_rate_bps integer,
    reserve_hold_days smallint,
    reserve_cap_amount bigint,
    currency text NOT NULL,
    tolerance_amount bigint DEFAULT 0 NOT NULL,
    effective_on date NOT NULL,
    ended_on date,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    CONSTRAINT mid_funding_terms_dates_check CHECK (((ended_on IS NULL) OR (ended_on > effective_on))),
    CONSTRAINT mid_funding_terms_days_check CHECK (((funding_delay_days >= 0) AND (grace_days >= 0))),
    CONSTRAINT mid_funding_terms_fee_settlement_check CHECK ((fee_settlement = ANY (ARRAY['daily_net'::text, 'monthly_debit'::text, 'mixed'::text]))),
    CONSTRAINT mid_funding_terms_reserve_type_check CHECK ((reserve_type = ANY (ARRAY['none'::text, 'rolling'::text, 'fixed'::text, 'capped'::text, 'upfront'::text])))
);

ALTER TABLE ONLY merchant.mid_funding_terms FORCE ROW LEVEL SECURITY;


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
    portal_access_status text,
    portal_access_checked_at timestamp with time zone,
    CONSTRAINT mids_mcc_check CHECK ((mcc ~ '^[0-9]{4}$'::text)),
    CONSTRAINT mids_mid_kind_check CHECK ((mid_kind = ANY (ARRAY['acquirer_mid'::text, 'psp_merchant_account'::text, 'wallet_payee'::text, 'bnpl_merchant'::text, 'bank_creditor'::text, 'crypto_merchant'::text]))),
    CONSTRAINT mids_portal_access_status_check CHECK ((portal_access_status = ANY (ARRAY['valid'::text, 'invalid'::text, 'unknown'::text]))),
    CONSTRAINT mids_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text, 'closed'::text])))
);

ALTER TABLE ONLY merchant.mids FORCE ROW LEVEL SECURITY;


--
-- Name: processor_accounts; Type: TABLE; Schema: merchant; Owner: -
--

CREATE TABLE merchant.processor_accounts (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    provider_code text NOT NULL,
    name text NOT NULL,
    external_account_ref text,
    ingest_method text NOT NULL,
    credentials_secret_ref text,
    portal_timezone text,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT processor_accounts_ingest_method_check CHECK ((ingest_method = ANY (ARRAY['api'::text, 'sftp'::text, 'portal_export'::text, 'email'::text, 'manual_upload'::text]))),
    CONSTRAINT processor_accounts_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY merchant.processor_accounts FORCE ROW LEVEL SECURITY;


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
    webhook_token text,
    enabled_method_types text[] DEFAULT '{card}'::text[] NOT NULL,
    adapter_version text,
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
-- Name: blocklist_hits; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.blocklist_hits (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    blocklist_entry_id uuid NOT NULL,
    stage text NOT NULL,
    order_id uuid,
    prospect_id uuid,
    subscription_id uuid,
    customer_id uuid,
    outcome text NOT NULL,
    override_user_id uuid,
    CONSTRAINT blocklist_hits_outcome_check CHECK ((outcome = ANY (ARRAY['blocked'::text, 'flagged'::text, 'overridden'::text]))),
    CONSTRAINT blocklist_hits_stage_check CHECK ((stage = ANY (ARRAY['prospect'::text, 'checkout'::text, 'upsell'::text, 'rebill'::text, 'retry'::text, 'manual_check'::text])))
);

ALTER TABLE ONLY platform.blocklist_hits FORCE ROW LEVEL SECURITY;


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
-- Name: external_refs; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.external_refs (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    external_type text NOT NULL,
    external_id text NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    first_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    last_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    last_payload_sha256 text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY platform.external_refs FORCE ROW LEVEL SECURITY;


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
-- Name: identity_links; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.identity_links (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    namespace text NOT NULL,
    external_value text NOT NULL,
    customer_id uuid,
    prospect_id uuid,
    order_id uuid,
    affiliate_id uuid,
    first_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    last_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    source text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT identity_links_namespace_check CHECK ((namespace ~ '^[a-z][a-z0-9_]*$'::text)),
    CONSTRAINT identity_links_source_check CHECK ((source = ANY (ARRAY['checkout'::text, 'api'::text, 'import'::text])))
);

ALTER TABLE ONLY platform.identity_links FORCE ROW LEVEL SECURITY;


--
-- Name: import_batches; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.import_batches (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    kind text NOT NULL,
    window_from timestamp with time zone,
    window_to timestamp with time zone,
    status text DEFAULT 'running'::text NOT NULL,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    finished_at timestamp with time zone,
    counts jsonb DEFAULT '{}'::jsonb NOT NULL,
    error text,
    created_by_user_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT import_batches_kind_check CHECK ((kind = ANY (ARRAY['backfill'::text, 'incremental'::text, 'file_upload'::text, 'webhook'::text]))),
    CONSTRAINT import_batches_status_check CHECK ((status = ANY (ARRAY['running'::text, 'done'::text, 'failed'::text, 'cancelled'::text])))
);

ALTER TABLE ONLY platform.import_batches FORCE ROW LEVEL SECURITY;


--
-- Name: import_mappings; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.import_mappings (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    map_type text NOT NULL,
    source_value text NOT NULL,
    target jsonb NOT NULL,
    status text DEFAULT 'proposed'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    CONSTRAINT import_mappings_map_type_check CHECK ((map_type = ANY (ARRAY['campaign'::text, 'order_type'::text, 'status'::text, 'decline_text'::text, 'gateway'::text, 'product'::text, 'tracking_slot'::text, 'cancel_reason'::text]))),
    CONSTRAINT import_mappings_status_check CHECK ((status = ANY (ARRAY['proposed'::text, 'approved'::text, 'inactive'::text])))
);

ALTER TABLE ONLY platform.import_mappings FORCE ROW LEVEL SECURITY;


--
-- Name: import_records; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.import_records (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    import_batch_id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    external_type text NOT NULL,
    external_id text NOT NULL,
    payload jsonb NOT NULL,
    payload_sha256 text NOT NULL,
    outcome text NOT NULL,
    error text,
    mapped_entities jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT import_records_outcome_check CHECK ((outcome = ANY (ARRAY['applied'::text, 'skipped_dup'::text, 'rejected'::text, 'error'::text])))
)
PARTITION BY RANGE (received_at);

ALTER TABLE ONLY platform.import_records FORCE ROW LEVEL SECURITY;


--
-- Name: import_records_default; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.import_records_default (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    import_batch_id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    external_type text NOT NULL,
    external_id text NOT NULL,
    payload jsonb NOT NULL,
    payload_sha256 text NOT NULL,
    outcome text NOT NULL,
    error text,
    mapped_entities jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT import_records_outcome_check CHECK ((outcome = ANY (ARRAY['applied'::text, 'skipped_dup'::text, 'rejected'::text, 'error'::text])))
);


--
-- Name: import_records_y2026m12; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.import_records_y2026m12 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    import_batch_id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    external_type text NOT NULL,
    external_id text NOT NULL,
    payload jsonb NOT NULL,
    payload_sha256 text NOT NULL,
    outcome text NOT NULL,
    error text,
    mapped_entities jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT import_records_outcome_check CHECK ((outcome = ANY (ARRAY['applied'::text, 'skipped_dup'::text, 'rejected'::text, 'error'::text])))
);


--
-- Name: import_records_y2027m01; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.import_records_y2027m01 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    import_batch_id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    external_type text NOT NULL,
    external_id text NOT NULL,
    payload jsonb NOT NULL,
    payload_sha256 text NOT NULL,
    outcome text NOT NULL,
    error text,
    mapped_entities jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT import_records_outcome_check CHECK ((outcome = ANY (ARRAY['applied'::text, 'skipped_dup'::text, 'rejected'::text, 'error'::text])))
);


--
-- Name: import_records_y2027m02; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.import_records_y2027m02 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    import_batch_id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    external_type text NOT NULL,
    external_id text NOT NULL,
    payload jsonb NOT NULL,
    payload_sha256 text NOT NULL,
    outcome text NOT NULL,
    error text,
    mapped_entities jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT import_records_outcome_check CHECK ((outcome = ANY (ARRAY['applied'::text, 'skipped_dup'::text, 'rejected'::text, 'error'::text])))
);


--
-- Name: import_records_y2027m03; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.import_records_y2027m03 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    import_batch_id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    external_type text NOT NULL,
    external_id text NOT NULL,
    payload jsonb NOT NULL,
    payload_sha256 text NOT NULL,
    outcome text NOT NULL,
    error text,
    mapped_entities jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT import_records_outcome_check CHECK ((outcome = ANY (ARRAY['applied'::text, 'skipped_dup'::text, 'rejected'::text, 'error'::text])))
);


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
-- Name: postback_attempts; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.postback_attempts (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    postback_job_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb DEFAULT '{}'::jsonb NOT NULL,
    request_body text,
    http_status integer,
    response_headers jsonb,
    response_body text,
    latency_ms integer,
    error text
)
PARTITION BY RANGE (attempted_at);

ALTER TABLE ONLY platform.postback_attempts FORCE ROW LEVEL SECURITY;


--
-- Name: postback_attempts_default; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.postback_attempts_default (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    postback_job_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb DEFAULT '{}'::jsonb NOT NULL,
    request_body text,
    http_status integer,
    response_headers jsonb,
    response_body text,
    latency_ms integer,
    error text
);


--
-- Name: postback_attempts_y2026m12; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.postback_attempts_y2026m12 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    postback_job_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb DEFAULT '{}'::jsonb NOT NULL,
    request_body text,
    http_status integer,
    response_headers jsonb,
    response_body text,
    latency_ms integer,
    error text
);


--
-- Name: postback_attempts_y2027m01; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.postback_attempts_y2027m01 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    postback_job_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb DEFAULT '{}'::jsonb NOT NULL,
    request_body text,
    http_status integer,
    response_headers jsonb,
    response_body text,
    latency_ms integer,
    error text
);


--
-- Name: postback_attempts_y2027m02; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.postback_attempts_y2027m02 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    postback_job_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb DEFAULT '{}'::jsonb NOT NULL,
    request_body text,
    http_status integer,
    response_headers jsonb,
    response_body text,
    latency_ms integer,
    error text
);


--
-- Name: postback_attempts_y2027m03; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.postback_attempts_y2027m03 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    attempted_at timestamp with time zone DEFAULT now() NOT NULL,
    postback_job_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    method text NOT NULL,
    url text NOT NULL,
    request_headers jsonb DEFAULT '{}'::jsonb NOT NULL,
    request_body text,
    http_status integer,
    response_headers jsonb,
    response_body text,
    latency_ms integer,
    error text
);


--
-- Name: postback_jobs; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.postback_jobs (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    postback_config_id uuid NOT NULL,
    event_id uuid NOT NULL,
    event_occurred_at timestamp with time zone NOT NULL,
    order_id uuid,
    prospect_id uuid,
    dedupe_key text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    suppress_reason text,
    next_attempt_at timestamp with time zone,
    attempt_count integer DEFAULT 0 NOT NULL,
    rendered_url_redacted text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT postback_jobs_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'sent'::text, 'failed'::text, 'suppressed'::text]))),
    CONSTRAINT postback_jobs_suppress_check CHECK ((((status = 'suppressed'::text) = (suppress_reason IS NOT NULL)) AND ((suppress_reason IS NULL) OR (suppress_reason = ANY (ARRAY['test'::text, 'imported'::text, 'duplicate'::text, 'prepaid'::text])))))
);

ALTER TABLE ONLY platform.postback_jobs FORCE ROW LEVEL SECURITY;


--
-- Name: signal_keys; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.signal_keys (
    id uuid NOT NULL,
    client_id bigint,
    key text NOT NULL,
    value_type text NOT NULL,
    unit text,
    description text NOT NULL,
    source_provider text,
    is_pii boolean DEFAULT false NOT NULL,
    is_feed_promoted boolean DEFAULT false NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT signal_keys_key_check CHECK ((key ~ '^[a-z][a-z0-9_]*$'::text)),
    CONSTRAINT signal_keys_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text]))),
    CONSTRAINT signal_keys_value_type_check CHECK ((value_type = ANY (ARRAY['number'::text, 'text'::text, 'bool'::text, 'json'::text])))
);

ALTER TABLE ONLY platform.signal_keys FORCE ROW LEVEL SECURITY;


--
-- Name: signals; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.signals (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    observed_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    signal_key_id uuid NOT NULL,
    subject_type text NOT NULL,
    subject_id uuid,
    identity_namespace text,
    identity_value text,
    value_num numeric,
    value_text text,
    value_bool boolean,
    value_json jsonb,
    client_signal_id text,
    api_key_id uuid,
    CONSTRAINT signals_one_value_check CHECK ((num_nonnulls(value_num, value_text, value_bool, value_json) = 1)),
    CONSTRAINT signals_subject_check CHECK (((subject_id IS NOT NULL) OR ((identity_namespace IS NOT NULL) AND (identity_value IS NOT NULL)))),
    CONSTRAINT signals_subject_type_check CHECK ((subject_type = ANY (ARRAY['customer'::text, 'prospect'::text, 'order'::text, 'transaction'::text, 'affiliate'::text, 'identity'::text])))
)
PARTITION BY RANGE (observed_at);

ALTER TABLE ONLY platform.signals FORCE ROW LEVEL SECURITY;


--
-- Name: signals_default; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.signals_default (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    observed_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    signal_key_id uuid NOT NULL,
    subject_type text NOT NULL,
    subject_id uuid,
    identity_namespace text,
    identity_value text,
    value_num numeric,
    value_text text,
    value_bool boolean,
    value_json jsonb,
    client_signal_id text,
    api_key_id uuid,
    CONSTRAINT signals_one_value_check CHECK ((num_nonnulls(value_num, value_text, value_bool, value_json) = 1)),
    CONSTRAINT signals_subject_check CHECK (((subject_id IS NOT NULL) OR ((identity_namespace IS NOT NULL) AND (identity_value IS NOT NULL)))),
    CONSTRAINT signals_subject_type_check CHECK ((subject_type = ANY (ARRAY['customer'::text, 'prospect'::text, 'order'::text, 'transaction'::text, 'affiliate'::text, 'identity'::text])))
);


--
-- Name: signals_y2026m12; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.signals_y2026m12 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    observed_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    signal_key_id uuid NOT NULL,
    subject_type text NOT NULL,
    subject_id uuid,
    identity_namespace text,
    identity_value text,
    value_num numeric,
    value_text text,
    value_bool boolean,
    value_json jsonb,
    client_signal_id text,
    api_key_id uuid,
    CONSTRAINT signals_one_value_check CHECK ((num_nonnulls(value_num, value_text, value_bool, value_json) = 1)),
    CONSTRAINT signals_subject_check CHECK (((subject_id IS NOT NULL) OR ((identity_namespace IS NOT NULL) AND (identity_value IS NOT NULL)))),
    CONSTRAINT signals_subject_type_check CHECK ((subject_type = ANY (ARRAY['customer'::text, 'prospect'::text, 'order'::text, 'transaction'::text, 'affiliate'::text, 'identity'::text])))
);


--
-- Name: signals_y2027m01; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.signals_y2027m01 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    observed_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    signal_key_id uuid NOT NULL,
    subject_type text NOT NULL,
    subject_id uuid,
    identity_namespace text,
    identity_value text,
    value_num numeric,
    value_text text,
    value_bool boolean,
    value_json jsonb,
    client_signal_id text,
    api_key_id uuid,
    CONSTRAINT signals_one_value_check CHECK ((num_nonnulls(value_num, value_text, value_bool, value_json) = 1)),
    CONSTRAINT signals_subject_check CHECK (((subject_id IS NOT NULL) OR ((identity_namespace IS NOT NULL) AND (identity_value IS NOT NULL)))),
    CONSTRAINT signals_subject_type_check CHECK ((subject_type = ANY (ARRAY['customer'::text, 'prospect'::text, 'order'::text, 'transaction'::text, 'affiliate'::text, 'identity'::text])))
);


--
-- Name: signals_y2027m02; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.signals_y2027m02 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    observed_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    signal_key_id uuid NOT NULL,
    subject_type text NOT NULL,
    subject_id uuid,
    identity_namespace text,
    identity_value text,
    value_num numeric,
    value_text text,
    value_bool boolean,
    value_json jsonb,
    client_signal_id text,
    api_key_id uuid,
    CONSTRAINT signals_one_value_check CHECK ((num_nonnulls(value_num, value_text, value_bool, value_json) = 1)),
    CONSTRAINT signals_subject_check CHECK (((subject_id IS NOT NULL) OR ((identity_namespace IS NOT NULL) AND (identity_value IS NOT NULL)))),
    CONSTRAINT signals_subject_type_check CHECK ((subject_type = ANY (ARRAY['customer'::text, 'prospect'::text, 'order'::text, 'transaction'::text, 'affiliate'::text, 'identity'::text])))
);


--
-- Name: signals_y2027m03; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.signals_y2027m03 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    observed_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    signal_key_id uuid NOT NULL,
    subject_type text NOT NULL,
    subject_id uuid,
    identity_namespace text,
    identity_value text,
    value_num numeric,
    value_text text,
    value_bool boolean,
    value_json jsonb,
    client_signal_id text,
    api_key_id uuid,
    CONSTRAINT signals_one_value_check CHECK ((num_nonnulls(value_num, value_text, value_bool, value_json) = 1)),
    CONSTRAINT signals_subject_check CHECK (((subject_id IS NOT NULL) OR ((identity_namespace IS NOT NULL) AND (identity_value IS NOT NULL)))),
    CONSTRAINT signals_subject_type_check CHECK ((subject_type = ANY (ARRAY['customer'::text, 'prospect'::text, 'order'::text, 'transaction'::text, 'affiliate'::text, 'identity'::text])))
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
-- Name: workflow_runs; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.workflow_runs (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    workflow_type text NOT NULL,
    workflow_version integer DEFAULT 1 NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    dedupe_key text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    run_at timestamp with time zone DEFAULT now() NOT NULL,
    current_step text,
    input jsonb DEFAULT '{}'::jsonb NOT NULL,
    locked_by text,
    locked_until timestamp with time zone,
    error text,
    finished_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT workflow_runs_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'running'::text, 'waiting'::text, 'done'::text, 'failed'::text, 'cancelled'::text])))
);

ALTER TABLE ONLY platform.workflow_runs FORCE ROW LEVEL SECURITY;


--
-- Name: workflow_steps; Type: TABLE; Schema: platform; Owner: -
--

CREATE TABLE platform.workflow_steps (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    workflow_run_id uuid NOT NULL,
    step_name text NOT NULL,
    step_no integer NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    attempt_count integer DEFAULT 0 NOT NULL,
    is_money_step boolean DEFAULT false NOT NULL,
    transaction_id uuid,
    output jsonb,
    error text,
    started_at timestamp with time zone,
    finished_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT workflow_steps_money_attempts_check CHECK (((NOT is_money_step) OR (attempt_count <= 1))),
    CONSTRAINT workflow_steps_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'running'::text, 'done'::text, 'failed'::text, 'unknown'::text, 'skipped'::text])))
);

ALTER TABLE ONLY platform.workflow_steps FORCE ROW LEVEL SECURITY;


--
-- Name: provider_record_actions; Type: TABLE; Schema: provider; Owner: -
--

CREATE TABLE provider.provider_record_actions (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    action_at timestamp with time zone NOT NULL,
    provider_record_id uuid NOT NULL,
    action_type text NOT NULL,
    amount bigint NOT NULL,
    success boolean NOT NULL,
    raw_response_code text,
    raw_response_text text,
    issuer_response_code text,
    issuer_response_text text,
    batch_ref text,
    settlement_amount bigint,
    settlement_currency text,
    fee_amount bigint,
    net_amount bigint,
    fx_rate numeric(20,10),
    fx_rate_source text,
    action_at_raw text NOT NULL,
    source text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT provider_record_actions_type_check CHECK ((action_type = ANY (ARRAY['sale'::text, 'auth'::text, 'capture'::text, 'void'::text, 'settle'::text, 'refund'::text, 'credit'::text, 'return'::text, 'chargeback'::text])))
)
PARTITION BY RANGE (action_at);

ALTER TABLE ONLY provider.provider_record_actions FORCE ROW LEVEL SECURITY;


--
-- Name: provider_record_actions_default; Type: TABLE; Schema: provider; Owner: -
--

CREATE TABLE provider.provider_record_actions_default (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    action_at timestamp with time zone NOT NULL,
    provider_record_id uuid NOT NULL,
    action_type text NOT NULL,
    amount bigint NOT NULL,
    success boolean NOT NULL,
    raw_response_code text,
    raw_response_text text,
    issuer_response_code text,
    issuer_response_text text,
    batch_ref text,
    settlement_amount bigint,
    settlement_currency text,
    fee_amount bigint,
    net_amount bigint,
    fx_rate numeric(20,10),
    fx_rate_source text,
    action_at_raw text NOT NULL,
    source text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT provider_record_actions_type_check CHECK ((action_type = ANY (ARRAY['sale'::text, 'auth'::text, 'capture'::text, 'void'::text, 'settle'::text, 'refund'::text, 'credit'::text, 'return'::text, 'chargeback'::text])))
);


--
-- Name: provider_record_actions_y2026m12; Type: TABLE; Schema: provider; Owner: -
--

CREATE TABLE provider.provider_record_actions_y2026m12 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    action_at timestamp with time zone NOT NULL,
    provider_record_id uuid NOT NULL,
    action_type text NOT NULL,
    amount bigint NOT NULL,
    success boolean NOT NULL,
    raw_response_code text,
    raw_response_text text,
    issuer_response_code text,
    issuer_response_text text,
    batch_ref text,
    settlement_amount bigint,
    settlement_currency text,
    fee_amount bigint,
    net_amount bigint,
    fx_rate numeric(20,10),
    fx_rate_source text,
    action_at_raw text NOT NULL,
    source text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT provider_record_actions_type_check CHECK ((action_type = ANY (ARRAY['sale'::text, 'auth'::text, 'capture'::text, 'void'::text, 'settle'::text, 'refund'::text, 'credit'::text, 'return'::text, 'chargeback'::text])))
);


--
-- Name: provider_record_actions_y2027m01; Type: TABLE; Schema: provider; Owner: -
--

CREATE TABLE provider.provider_record_actions_y2027m01 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    action_at timestamp with time zone NOT NULL,
    provider_record_id uuid NOT NULL,
    action_type text NOT NULL,
    amount bigint NOT NULL,
    success boolean NOT NULL,
    raw_response_code text,
    raw_response_text text,
    issuer_response_code text,
    issuer_response_text text,
    batch_ref text,
    settlement_amount bigint,
    settlement_currency text,
    fee_amount bigint,
    net_amount bigint,
    fx_rate numeric(20,10),
    fx_rate_source text,
    action_at_raw text NOT NULL,
    source text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT provider_record_actions_type_check CHECK ((action_type = ANY (ARRAY['sale'::text, 'auth'::text, 'capture'::text, 'void'::text, 'settle'::text, 'refund'::text, 'credit'::text, 'return'::text, 'chargeback'::text])))
);


--
-- Name: provider_record_actions_y2027m02; Type: TABLE; Schema: provider; Owner: -
--

CREATE TABLE provider.provider_record_actions_y2027m02 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    action_at timestamp with time zone NOT NULL,
    provider_record_id uuid NOT NULL,
    action_type text NOT NULL,
    amount bigint NOT NULL,
    success boolean NOT NULL,
    raw_response_code text,
    raw_response_text text,
    issuer_response_code text,
    issuer_response_text text,
    batch_ref text,
    settlement_amount bigint,
    settlement_currency text,
    fee_amount bigint,
    net_amount bigint,
    fx_rate numeric(20,10),
    fx_rate_source text,
    action_at_raw text NOT NULL,
    source text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT provider_record_actions_type_check CHECK ((action_type = ANY (ARRAY['sale'::text, 'auth'::text, 'capture'::text, 'void'::text, 'settle'::text, 'refund'::text, 'credit'::text, 'return'::text, 'chargeback'::text])))
);


--
-- Name: provider_record_actions_y2027m03; Type: TABLE; Schema: provider; Owner: -
--

CREATE TABLE provider.provider_record_actions_y2027m03 (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    action_at timestamp with time zone NOT NULL,
    provider_record_id uuid NOT NULL,
    action_type text NOT NULL,
    amount bigint NOT NULL,
    success boolean NOT NULL,
    raw_response_code text,
    raw_response_text text,
    issuer_response_code text,
    issuer_response_text text,
    batch_ref text,
    settlement_amount bigint,
    settlement_currency text,
    fee_amount bigint,
    net_amount bigint,
    fx_rate numeric(20,10),
    fx_rate_source text,
    action_at_raw text NOT NULL,
    source text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT provider_record_actions_type_check CHECK ((action_type = ANY (ARRAY['sale'::text, 'auth'::text, 'capture'::text, 'void'::text, 'settle'::text, 'refund'::text, 'credit'::text, 'return'::text, 'chargeback'::text])))
);


--
-- Name: provider_records; Type: TABLE; Schema: provider; Owner: -
--

CREATE TABLE provider.provider_records (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    provider_account_id uuid NOT NULL,
    provider_txn_id text NOT NULL,
    transaction_id uuid,
    our_ref_sent text,
    status_raw text NOT NULL,
    mid_ref_raw text,
    mid_id uuid,
    txn_type_raw text NOT NULL,
    amount bigint NOT NULL,
    currency text NOT NULL,
    card_bin text,
    card_last4 text,
    auth_code text,
    match_status text DEFAULT 'unmatched'::text NOT NULL,
    last_modified_at timestamp with time zone NOT NULL,
    last_modified_at_raw text NOT NULL,
    first_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT provider_records_match_status_check CHECK ((match_status = ANY (ARRAY['matched'::text, 'unmatched'::text, 'mismatch'::text, 'ignored'::text])))
);

ALTER TABLE ONLY provider.provider_records FORCE ROW LEVEL SECURITY;


--
-- Name: settlement_batches; Type: TABLE; Schema: provider; Owner: -
--

CREATE TABLE provider.settlement_batches (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    provider_account_id uuid NOT NULL,
    provider_code text NOT NULL,
    batch_ref text NOT NULL,
    mid_ref_raw text,
    mid_id uuid,
    capture_mode text NOT NULL,
    settled_on date NOT NULL,
    txn_count integer NOT NULL,
    gross_amount bigint NOT NULL,
    refund_amount bigint NOT NULL,
    net_amount bigint NOT NULL,
    currency text NOT NULL,
    settlement_amount bigint,
    settlement_currency text,
    by_card_type jsonb DEFAULT '{}'::jsonb NOT NULL,
    source_file_id uuid,
    inbound_message_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    match_status text DEFAULT 'unchecked'::text NOT NULL,
    our_net_amount bigint,
    problems jsonb DEFAULT '[]'::jsonb NOT NULL,
    checked_at timestamp with time zone,
    CONSTRAINT settlement_batches_capture_mode_check CHECK ((capture_mode = ANY (ARRAY['terminal'::text, 'host'::text]))),
    CONSTRAINT settlement_batches_match_status_check CHECK ((match_status = ANY (ARRAY['unchecked'::text, 'matched'::text, 'mismatch'::text])))
);

ALTER TABLE ONLY provider.settlement_batches FORCE ROW LEVEL SECURITY;


--
-- Name: sync_cursors; Type: TABLE; Schema: provider; Owner: -
--

CREATE TABLE provider.sync_cursors (
    client_id bigint NOT NULL,
    provider_account_id uuid NOT NULL,
    last_modified_until timestamp with time zone NOT NULL,
    overlap interval DEFAULT '00:15:00'::interval NOT NULL,
    last_run_at timestamp with time zone,
    last_status text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT sync_cursors_last_status_check CHECK ((last_status = ANY (ARRAY['ok'::text, 'failed'::text, 'partial'::text])))
);

ALTER TABLE ONLY provider.sync_cursors FORCE ROW LEVEL SECURITY;


--
-- Name: schema_migrations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schema_migrations (
    version character varying NOT NULL
);


--
-- Name: advice_codes; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.advice_codes (
    code text NOT NULL,
    description text NOT NULL,
    blocks_retry boolean DEFAULT false NOT NULL,
    min_wait interval,
    is_active boolean DEFAULT true NOT NULL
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
-- Name: decline_code_map; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.decline_code_map (
    id uuid NOT NULL,
    provider_code text NOT NULL,
    flow text NOT NULL,
    code_type text NOT NULL,
    raw_code text NOT NULL,
    raw_text text,
    decline_code text,
    advice_code text,
    failure_source text,
    decision text,
    step_up_possible boolean DEFAULT false NOT NULL,
    normalized_value text,
    network_category smallint,
    min_wait interval,
    effective_on date DEFAULT '2026-01-01'::date NOT NULL,
    ended_on date,
    source_url text,
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT decline_code_map_code_type_check CHECK ((code_type = ANY (ARRAY['gateway_code'::text, 'issuer_response'::text, 'mac'::text, 'ach_return'::text, 'sepa_reason'::text, 'avs'::text, 'cvv'::text]))),
    CONSTRAINT decline_code_map_dates_check CHECK (((ended_on IS NULL) OR (ended_on > effective_on))),
    CONSTRAINT decline_code_map_decision_check CHECK ((decision = ANY (ARRAY['retry'::text, 'do_not_retry'::text, 'retry_with_3ds'::text, 'update_method'::text]))),
    CONSTRAINT decline_code_map_failure_source_check CHECK ((failure_source = ANY (ARRAY['issuer'::text, 'gateway_rule'::text, 'fraud_screen'::text, 'provider_error'::text, 'timeout'::text, 'not_sent'::text]))),
    CONSTRAINT decline_code_map_flow_check CHECK ((flow = ANY (ARRAY['auth'::text, 'capture'::text, 'refund'::text, 'debit_return'::text]))),
    CONSTRAINT decline_code_map_normalized_value_check CHECK ((normalized_value = ANY (ARRAY['match'::text, 'no_match'::text, 'partial'::text, 'unavailable'::text, 'not_checked'::text, 'not_provided'::text])))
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
    stops_mandate boolean DEFAULT false NOT NULL,
    default_min_wait interval,
    CONSTRAINT decline_codes_category_check CHECK ((category = ANY (ARRAY['issuer_never'::text, 'issuer_later'::text, 'data_quality'::text, 'generic'::text, 'gateway_rule'::text, 'fraud'::text, 'system'::text])))
);


--
-- Name: event_types; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.event_types (
    code text NOT NULL,
    entity_type text NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    description text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT event_types_code_check CHECK ((code ~ '^[a-z_]+\.[a-z_]+$'::text))
);


--
-- Name: money_line_type_map; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.money_line_type_map (
    id uuid NOT NULL,
    client_id bigint,
    provider_code text NOT NULL,
    raw_type text NOT NULL,
    raw_subtype text,
    raw_description_pattern text,
    money_line_type text NOT NULL,
    sign_multiplier smallint DEFAULT 1 NOT NULL,
    effective_on date NOT NULL,
    ended_on date,
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT money_line_type_map_sign_check CHECK ((sign_multiplier = ANY (ARRAY['-1'::integer, 1])))
);


--
-- Name: money_line_types; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.money_line_types (
    code text NOT NULL,
    name text NOT NULL,
    expected_sign smallint NOT NULL,
    balance_effect text NOT NULL,
    links_to text NOT NULL,
    beast_account_type text NOT NULL,
    beast_category text,
    beast_account_name text,
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT money_line_types_balance_effect_check CHECK ((balance_effect = ANY (ARRAY['payable'::text, 'reserve'::text, 'risk_hold'::text, 'none'::text]))),
    CONSTRAINT money_line_types_links_to_check CHECK ((links_to = ANY (ARRAY['transaction'::text, 'dispute'::text, 'alert'::text, 'none'::text]))),
    CONSTRAINT money_line_types_sign_check CHECK ((expected_sign = ANY (ARRAY['-1'::integer, 0, 1])))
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
-- Name: payment_method_families; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.payment_method_families (
    code text NOT NULL,
    name text NOT NULL,
    is_active boolean DEFAULT true NOT NULL
);


--
-- Name: payment_method_types; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.payment_method_types (
    code text NOT NULL,
    family text NOT NULL,
    name text NOT NULL,
    details_schema jsonb DEFAULT '{}'::jsonb NOT NULL,
    is_reusable boolean DEFAULT true NOT NULL,
    is_async boolean DEFAULT false NOT NULL,
    needs_mandate boolean DEFAULT false NOT NULL,
    supports_manual_capture boolean DEFAULT false NOT NULL,
    supports_partial_capture boolean DEFAULT false NOT NULL,
    supports_partial_refund boolean DEFAULT true NOT NULL,
    has_disputes boolean DEFAULT true NOT NULL,
    disputes_contestable boolean DEFAULT true NOT NULL,
    refund_window interval,
    return_window interval,
    default_retry_policy jsonb,
    beast_payment_type text,
    is_active boolean DEFAULT true NOT NULL
);


--
-- Name: provider_currency_rules; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.provider_currency_rules (
    provider_code text NOT NULL,
    currency text NOT NULL,
    api_exponent smallint NOT NULL,
    rounding_rule text,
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
-- Name: retry_limits; Type: TABLE; Schema: ref; Owner: -
--

CREATE TABLE ref.retry_limits (
    id uuid NOT NULL,
    network text NOT NULL,
    scope text NOT NULL,
    applies_to_category text,
    "window" interval NOT NULL,
    max_count smallint NOT NULL,
    counts text NOT NULL,
    effective_on date NOT NULL,
    ended_on date,
    source_url text,
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT retry_limits_counts_check CHECK ((counts = ANY (ARRAY['attempts'::text, 'declines'::text]))),
    CONSTRAINT retry_limits_max_count_check CHECK ((max_count > 0))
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
-- Name: mandates; Type: TABLE; Schema: sales; Owner: -
--

CREATE TABLE sales.mandates (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    subscription_id uuid,
    payment_method_id uuid NOT NULL,
    scheme text NOT NULL,
    mandate_type text NOT NULL,
    provider_account_id uuid,
    provider_mandate_id text,
    mandate_reference text,
    creditor_id text,
    sequence_type text,
    status text DEFAULT 'pending'::text NOT NULL,
    inactive_reason text,
    amount_type text NOT NULL,
    consent_text_version text NOT NULL,
    consent_text_sha256 text NOT NULL,
    consent_captured_at timestamp with time zone NOT NULL,
    signed_at timestamp with time zone,
    consent_ip inet,
    consent_user_agent text,
    consent_channel text NOT NULL,
    amount bigint NOT NULL,
    currency text NOT NULL,
    interval_days integer NOT NULL,
    trial_days integer,
    trial_amount bigint,
    first_full_charge_at timestamp with time zone,
    cancel_url text,
    descriptor text,
    prenotify_days smallint,
    next_prenotify_due_at timestamp with time zone,
    last_prenotified_at timestamp with time zone,
    reminder_due_at timestamp with time zone,
    reminder_sent_at timestamp with time zone,
    confirmation_sent_at timestamp with time zone,
    revoked_at timestamp with time zone,
    revoke_source text,
    is_stop_all_charges boolean DEFAULT false NOT NULL,
    stop_reason_code text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT mandates_amount_check CHECK (((amount >= 0) AND (interval_days > 0))),
    CONSTRAINT mandates_amount_type_check CHECK ((amount_type = ANY (ARRAY['fixed'::text, 'maximum'::text, 'variable'::text]))),
    CONSTRAINT mandates_consent_channel_check CHECK ((consent_channel = ANY (ARRAY['web'::text, 'phone'::text, 'api'::text]))),
    CONSTRAINT mandates_inactive_reason_check CHECK ((inactive_reason = ANY (ARRAY['disputed'::text, 'revoked_by_customer'::text, 'revoked_at_bank'::text, 'account_closed'::text]))),
    CONSTRAINT mandates_mandate_type_check CHECK ((mandate_type = ANY (ARRAY['recurring'::text, 'installment'::text, 'ucof'::text]))),
    CONSTRAINT mandates_scheme_check CHECK ((scheme = ANY (ARRAY['card_network'::text, 'ach'::text, 'sepa_core'::text, 'bacs'::text, 'becs'::text, 'paypal_billing_agreement'::text, 'bnpl'::text]))),
    CONSTRAINT mandates_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'active'::text, 'inactive'::text, 'revoked'::text])))
);

ALTER TABLE ONLY sales.mandates FORCE ROW LEVEL SECURITY;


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
    site_id uuid,
    prospect_id uuid,
    affiliate_id uuid,
    affiliate_sub_id uuid,
    device_id text,
    source_account_id uuid,
    import_record_id uuid,
    CONSTRAINT orders_amounts_check CHECK (((subtotal_amount >= 0) AND (shipping_amount >= 0) AND (tax_amount >= 0) AND (total_amount = ((subtotal_amount + shipping_amount) + tax_amount)))),
    CONSTRAINT orders_capture_mode_check CHECK ((capture_mode = ANY (ARRAY['per_charge'::text, 'combined'::text]))),
    CONSTRAINT orders_lineage_source_check CHECK ((lineage_source = ANY (ARRAY['native'::text, 'source_field'::text, 'inferred'::text]))),
    CONSTRAINT orders_origin_check CHECK ((origin = ANY (ARRAY['native'::text, 'imported'::text]))),
    CONSTRAINT orders_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'approved'::text, 'declined'::text, 'partially_refunded'::text, 'refunded'::text, 'voided'::text, 'cancelled'::text, 'rejected'::text, 'failed'::text])))
);

ALTER TABLE ONLY sales.orders FORCE ROW LEVEL SECURITY;


--
-- Name: payment_method_cof_anchors; Type: TABLE; Schema: sales; Owner: -
--

CREATE TABLE sales.payment_method_cof_anchors (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    payment_method_id uuid NOT NULL,
    provider_account_id uuid NOT NULL,
    initial_transaction_id uuid NOT NULL,
    initial_provider_txn_id text NOT NULL,
    initial_mid_id uuid NOT NULL,
    initial_amount bigint NOT NULL,
    network_txn_id text,
    anchor_type text NOT NULL,
    established_at timestamp with time zone NOT NULL,
    superseded_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT cof_anchors_anchor_type_check CHECK ((anchor_type = ANY (ARRAY['cit_sale'::text, 'zero_auth_verify'::text, 'migrated'::text])))
);

ALTER TABLE ONLY sales.payment_method_cof_anchors FORCE ROW LEVEL SECURITY;


--
-- Name: retry_schedules; Type: TABLE; Schema: sales; Owner: -
--

CREATE TABLE sales.retry_schedules (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    order_id uuid NOT NULL,
    root_transaction_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    run_at timestamp with time zone NOT NULL,
    trigger text NOT NULL,
    reason_code_id uuid,
    status text DEFAULT 'pending'::text NOT NULL,
    decided_by text NOT NULL,
    agent_decision_ref text,
    skip_reason text,
    result_transaction_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    CONSTRAINT retry_schedules_attempt_check CHECK ((attempt_no > 1)),
    CONSTRAINT retry_schedules_decided_by_check CHECK ((decided_by = ANY (ARRAY['agent'::text, 'policy'::text, 'user'::text]))),
    CONSTRAINT retry_schedules_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'running'::text, 'done'::text, 'cancelled'::text, 'skipped'::text]))),
    CONSTRAINT retry_schedules_trigger_check CHECK ((trigger = ANY (ARRAY['scheduler'::text, 'webhook'::text, 'manual'::text])))
);

ALTER TABLE ONLY sales.retry_schedules FORCE ROW LEVEL SECURITY;


--
-- Name: subscriptions; Type: TABLE; Schema: sales; Owner: -
--

CREATE TABLE sales.subscriptions (
    client_id bigint NOT NULL,
    id uuid NOT NULL,
    customer_id uuid NOT NULL,
    campaign_id uuid NOT NULL,
    offer_id uuid NOT NULL,
    site_id uuid,
    origin_order_id uuid NOT NULL,
    origin_order_item_id uuid NOT NULL,
    quantity integer DEFAULT 1 NOT NULL,
    payment_method_id uuid NOT NULL,
    mandate_id uuid,
    status text DEFAULT 'active'::text NOT NULL,
    current_cycle_no integer DEFAULT 0 NOT NULL,
    next_bill_at timestamp with time zone,
    next_amount bigint,
    currency text NOT NULL,
    original_next_bill_at timestamp with time zone,
    offer_snapshot jsonb NOT NULL,
    last_mid_id uuid,
    paused_at timestamp with time zone,
    paused_until timestamp with time zone,
    pause_reason_code_id uuid,
    cancelled_at timestamp with time zone,
    cancel_reason_code_id uuid,
    cancelled_by text,
    failed_at timestamp with time zone,
    adopted_at timestamp with time zone,
    origin text DEFAULT 'native'::text NOT NULL,
    source_account_id uuid,
    import_record_id uuid,
    extras jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    CONSTRAINT subscriptions_cancel_check CHECK (((status = 'cancelled'::text) = (cancelled_at IS NOT NULL))),
    CONSTRAINT subscriptions_cancelled_by_check CHECK ((cancelled_by = ANY (ARRAY['customer'::text, 'agent'::text, 'system'::text, 'alert'::text, 'dispute'::text, 'blocklist'::text]))),
    CONSTRAINT subscriptions_next_bill_check CHECK (((status = 'active'::text) OR (next_bill_at IS NULL) OR (status = 'paused'::text))),
    CONSTRAINT subscriptions_origin_check CHECK ((origin = ANY (ARRAY['native'::text, 'imported'::text]))),
    CONSTRAINT subscriptions_quantity_check CHECK ((quantity > 0)),
    CONSTRAINT subscriptions_status_check CHECK ((status = ANY (ARRAY['active'::text, 'paused'::text, 'cancelled'::text, 'failed'::text, 'completed'::text])))
);

ALTER TABLE ONLY sales.subscriptions FORCE ROW LEVEL SECURITY;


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
    retry_schedule_id uuid,
    capture_seq smallint,
    cof_anchor_id uuid,
    mandate_id uuid,
    network_txn_id_sent text,
    partner_ref text,
    wallet_type text,
    is_network_token boolean DEFAULT false NOT NULL,
    card_last4_dynamic text,
    card_fingerprint text,
    method_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    source_account_id uuid,
    import_record_id uuid,
    corrects_transaction_id uuid,
    CONSTRAINT transactions_amount_check CHECK ((amount >= 0)),
    CONSTRAINT transactions_attempt_no_check CHECK ((attempt_no >= 1)),
    CONSTRAINT transactions_card_fields_check CHECK (((method_family <> 'card'::text) OR (transaction_type <> ALL (ARRAY['sale'::text, 'auth'::text, 'verify'::text])) OR ((card_bin IS NOT NULL) AND (card_last4 IS NOT NULL) AND (card_brand IS NOT NULL)))),
    CONSTRAINT transactions_charge_role_check CHECK ((charge_role = ANY (ARRAY['initial'::text, 'upsell'::text, 'rebill'::text]))),
    CONSTRAINT transactions_cof_type_check CHECK ((cof_type = ANY (ARRAY['cit_first_store'::text, 'cit_stored'::text, 'mit_recurring'::text, 'mit_ucof'::text, 'mit_resubmission'::text, 'none'::text]))),
    CONSTRAINT transactions_cvv_check CHECK ((NOT (is_cvv_sent AND (initiated_by = 'merchant'::text)))),
    CONSTRAINT transactions_failure_source_check CHECK (((failure_source IS NULL) OR ((failure_source = ANY (ARRAY['issuer'::text, 'gateway_rule'::text, 'fraud_screen'::text, 'provider_error'::text, 'timeout'::text, 'not_sent'::text])) AND (status = ANY (ARRAY['declined'::text, 'failed'::text]))))),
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
-- Name: import_records_default; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records ATTACH PARTITION platform.import_records_default DEFAULT;


--
-- Name: import_records_y2026m12; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records ATTACH PARTITION platform.import_records_y2026m12 FOR VALUES FROM ('2026-12-01 05:30:00+05:30') TO ('2027-01-01 05:30:00+05:30');


--
-- Name: import_records_y2027m01; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records ATTACH PARTITION platform.import_records_y2027m01 FOR VALUES FROM ('2027-01-01 05:30:00+05:30') TO ('2027-02-01 05:30:00+05:30');


--
-- Name: import_records_y2027m02; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records ATTACH PARTITION platform.import_records_y2027m02 FOR VALUES FROM ('2027-02-01 05:30:00+05:30') TO ('2027-03-01 05:30:00+05:30');


--
-- Name: import_records_y2027m03; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records ATTACH PARTITION platform.import_records_y2027m03 FOR VALUES FROM ('2027-03-01 05:30:00+05:30') TO ('2027-04-01 05:30:00+05:30');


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
-- Name: postback_attempts_default; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts ATTACH PARTITION platform.postback_attempts_default DEFAULT;


--
-- Name: postback_attempts_y2026m12; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts ATTACH PARTITION platform.postback_attempts_y2026m12 FOR VALUES FROM ('2026-12-01 05:30:00+05:30') TO ('2027-01-01 05:30:00+05:30');


--
-- Name: postback_attempts_y2027m01; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts ATTACH PARTITION platform.postback_attempts_y2027m01 FOR VALUES FROM ('2027-01-01 05:30:00+05:30') TO ('2027-02-01 05:30:00+05:30');


--
-- Name: postback_attempts_y2027m02; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts ATTACH PARTITION platform.postback_attempts_y2027m02 FOR VALUES FROM ('2027-02-01 05:30:00+05:30') TO ('2027-03-01 05:30:00+05:30');


--
-- Name: postback_attempts_y2027m03; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts ATTACH PARTITION platform.postback_attempts_y2027m03 FOR VALUES FROM ('2027-03-01 05:30:00+05:30') TO ('2027-04-01 05:30:00+05:30');


--
-- Name: signals_default; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals ATTACH PARTITION platform.signals_default DEFAULT;


--
-- Name: signals_y2026m12; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals ATTACH PARTITION platform.signals_y2026m12 FOR VALUES FROM ('2026-12-01 05:30:00+05:30') TO ('2027-01-01 05:30:00+05:30');


--
-- Name: signals_y2027m01; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals ATTACH PARTITION platform.signals_y2027m01 FOR VALUES FROM ('2027-01-01 05:30:00+05:30') TO ('2027-02-01 05:30:00+05:30');


--
-- Name: signals_y2027m02; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals ATTACH PARTITION platform.signals_y2027m02 FOR VALUES FROM ('2027-02-01 05:30:00+05:30') TO ('2027-03-01 05:30:00+05:30');


--
-- Name: signals_y2027m03; Type: TABLE ATTACH; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals ATTACH PARTITION platform.signals_y2027m03 FOR VALUES FROM ('2027-03-01 05:30:00+05:30') TO ('2027-04-01 05:30:00+05:30');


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
-- Name: provider_record_actions_default; Type: TABLE ATTACH; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions ATTACH PARTITION provider.provider_record_actions_default DEFAULT;


--
-- Name: provider_record_actions_y2026m12; Type: TABLE ATTACH; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions ATTACH PARTITION provider.provider_record_actions_y2026m12 FOR VALUES FROM ('2026-12-01 05:30:00+05:30') TO ('2027-01-01 05:30:00+05:30');


--
-- Name: provider_record_actions_y2027m01; Type: TABLE ATTACH; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions ATTACH PARTITION provider.provider_record_actions_y2027m01 FOR VALUES FROM ('2027-01-01 05:30:00+05:30') TO ('2027-02-01 05:30:00+05:30');


--
-- Name: provider_record_actions_y2027m02; Type: TABLE ATTACH; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions ATTACH PARTITION provider.provider_record_actions_y2027m02 FOR VALUES FROM ('2027-02-01 05:30:00+05:30') TO ('2027-03-01 05:30:00+05:30');


--
-- Name: provider_record_actions_y2027m03; Type: TABLE ATTACH; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions ATTACH PARTITION provider.provider_record_actions_y2027m03 FOR VALUES FROM ('2027-03-01 05:30:00+05:30') TO ('2027-04-01 05:30:00+05:30');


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
-- Name: source_accounts source_accounts_pkey; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.source_accounts
    ADD CONSTRAINT source_accounts_pkey PRIMARY KEY (client_id, id);


--
-- Name: user_invites user_invites_pkey; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.user_invites
    ADD CONSTRAINT user_invites_pkey PRIMARY KEY (client_id, id);


--
-- Name: user_invites user_invites_token_hash_key; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.user_invites
    ADD CONSTRAINT user_invites_token_hash_key UNIQUE (token_hash);


--
-- Name: user_mfa_methods user_mfa_methods_pkey; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.user_mfa_methods
    ADD CONSTRAINT user_mfa_methods_pkey PRIMARY KEY (client_id, id);


--
-- Name: user_sessions user_sessions_pkey; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.user_sessions
    ADD CONSTRAINT user_sessions_pkey PRIMARY KEY (client_id, id);


--
-- Name: user_sessions user_sessions_token_hash_key; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.user_sessions
    ADD CONSTRAINT user_sessions_token_hash_key UNIQUE (token_hash);


--
-- Name: users users_auth_subject_key; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.users
    ADD CONSTRAINT users_auth_subject_key UNIQUE (client_id, auth_subject);


--
-- Name: users users_pkey; Type: CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (client_id, id);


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
-- Name: site_domains site_domains_hostname_key; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.site_domains
    ADD CONSTRAINT site_domains_hostname_key UNIQUE (client_id, hostname);


--
-- Name: site_domains site_domains_pkey; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.site_domains
    ADD CONSTRAINT site_domains_pkey PRIMARY KEY (client_id, id);


--
-- Name: site_mids site_mids_key; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.site_mids
    ADD CONSTRAINT site_mids_key UNIQUE (client_id, site_id, mid_id);


--
-- Name: site_mids site_mids_pkey; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.site_mids
    ADD CONSTRAINT site_mids_pkey PRIMARY KEY (client_id, id);


--
-- Name: sites sites_pkey; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.sites
    ADD CONSTRAINT sites_pkey PRIMARY KEY (client_id, id);


--
-- Name: sites sites_site_no_key; Type: CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.sites
    ADD CONSTRAINT sites_site_no_key UNIQUE (client_id, site_no);


--
-- Name: addresses addresses_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.addresses
    ADD CONSTRAINT addresses_pkey PRIMARY KEY (client_id, id);


--
-- Name: affiliate_sites affiliate_sites_key; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliate_sites
    ADD CONSTRAINT affiliate_sites_key UNIQUE (client_id, affiliate_id, site_id);


--
-- Name: affiliate_sites affiliate_sites_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliate_sites
    ADD CONSTRAINT affiliate_sites_pkey PRIMARY KEY (client_id, id);


--
-- Name: affiliate_subs affiliate_subs_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliate_subs
    ADD CONSTRAINT affiliate_subs_pkey PRIMARY KEY (client_id, id);


--
-- Name: affiliate_subs affiliate_subs_sub_code_key; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliate_subs
    ADD CONSTRAINT affiliate_subs_sub_code_key UNIQUE (client_id, affiliate_id, sub_code);


--
-- Name: affiliates affiliates_external_ref_key; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliates
    ADD CONSTRAINT affiliates_external_ref_key UNIQUE (client_id, external_ref);


--
-- Name: affiliates affiliates_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliates
    ADD CONSTRAINT affiliates_pkey PRIMARY KEY (client_id, id);


--
-- Name: blocklist_entries blocklist_entries_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.blocklist_entries
    ADD CONSTRAINT blocklist_entries_pkey PRIMARY KEY (client_id, id);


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
    ADD CONSTRAINT payment_method_tokens_token_key UNIQUE NULLS NOT DISTINCT (client_id, payment_method_id, provider_code, provider_account_id, token);


--
-- Name: payment_methods payment_methods_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.payment_methods
    ADD CONSTRAINT payment_methods_pkey PRIMARY KEY (client_id, id);


--
-- Name: postback_configs postback_configs_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.postback_configs
    ADD CONSTRAINT postback_configs_pkey PRIMARY KEY (client_id, id);


--
-- Name: prospects prospects_pkey; Type: CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.prospects
    ADD CONSTRAINT prospects_pkey PRIMARY KEY (client_id, id);


--
-- Name: alerts alerts_pkey; Type: CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_pkey PRIMARY KEY (client_id, id);


--
-- Name: alerts alerts_provider_alert_key; Type: CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_provider_alert_key UNIQUE (client_id, provider_code, provider_alert_id);


--
-- Name: dispute_updates dispute_updates_event_key; Type: CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.dispute_updates
    ADD CONSTRAINT dispute_updates_event_key UNIQUE (client_id, provider_code, provider_event_id);


--
-- Name: dispute_updates dispute_updates_pkey; Type: CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.dispute_updates
    ADD CONSTRAINT dispute_updates_pkey PRIMARY KEY (client_id, id);


--
-- Name: disputes disputes_case_key; Type: CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_case_key UNIQUE (client_id, provider_code, provider_case_id);


--
-- Name: disputes disputes_pkey; Type: CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_pkey PRIMARY KEY (client_id, id);


--
-- Name: bank_accounts bank_accounts_pkey; Type: CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.bank_accounts
    ADD CONSTRAINT bank_accounts_pkey PRIMARY KEY (client_id, id);


--
-- Name: mid_external_ids mid_external_ids_key; Type: CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mid_external_ids
    ADD CONSTRAINT mid_external_ids_key UNIQUE (client_id, provider_code, id_kind, value, effective_on);


--
-- Name: mid_external_ids mid_external_ids_pkey; Type: CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mid_external_ids
    ADD CONSTRAINT mid_external_ids_pkey PRIMARY KEY (client_id, id);


--
-- Name: mid_funding_terms mid_funding_terms_mid_effective_key; Type: CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mid_funding_terms
    ADD CONSTRAINT mid_funding_terms_mid_effective_key UNIQUE (client_id, mid_id, effective_on);


--
-- Name: mid_funding_terms mid_funding_terms_pkey; Type: CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mid_funding_terms
    ADD CONSTRAINT mid_funding_terms_pkey PRIMARY KEY (client_id, id);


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
-- Name: processor_accounts processor_accounts_pkey; Type: CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.processor_accounts
    ADD CONSTRAINT processor_accounts_pkey PRIMARY KEY (client_id, id);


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
-- Name: blocklist_hits blocklist_hits_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.blocklist_hits
    ADD CONSTRAINT blocklist_hits_pkey PRIMARY KEY (client_id, id);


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
-- Name: external_refs external_refs_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.external_refs
    ADD CONSTRAINT external_refs_key UNIQUE (client_id, source_account_id, external_type, external_id, entity_type);


--
-- Name: external_refs external_refs_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.external_refs
    ADD CONSTRAINT external_refs_pkey PRIMARY KEY (client_id, id);


--
-- Name: idempotency_keys idempotency_keys_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.idempotency_keys
    ADD CONSTRAINT idempotency_keys_pkey PRIMARY KEY (client_id, idempotency_key);


--
-- Name: identity_links identity_links_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.identity_links
    ADD CONSTRAINT identity_links_key UNIQUE (client_id, namespace, external_value);


--
-- Name: identity_links identity_links_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.identity_links
    ADD CONSTRAINT identity_links_pkey PRIMARY KEY (client_id, id);


--
-- Name: import_batches import_batches_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_batches
    ADD CONSTRAINT import_batches_pkey PRIMARY KEY (client_id, id);


--
-- Name: import_mappings import_mappings_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_mappings
    ADD CONSTRAINT import_mappings_key UNIQUE (client_id, source_account_id, map_type, source_value);


--
-- Name: import_mappings import_mappings_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_mappings
    ADD CONSTRAINT import_mappings_pkey PRIMARY KEY (client_id, id);


--
-- Name: import_records import_records_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records
    ADD CONSTRAINT import_records_pkey PRIMARY KEY (client_id, id, received_at);


--
-- Name: import_records_default import_records_default_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records_default
    ADD CONSTRAINT import_records_default_pkey PRIMARY KEY (client_id, id, received_at);


--
-- Name: import_records_y2026m12 import_records_y2026m12_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records_y2026m12
    ADD CONSTRAINT import_records_y2026m12_pkey PRIMARY KEY (client_id, id, received_at);


--
-- Name: import_records_y2027m01 import_records_y2027m01_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records_y2027m01
    ADD CONSTRAINT import_records_y2027m01_pkey PRIMARY KEY (client_id, id, received_at);


--
-- Name: import_records_y2027m02 import_records_y2027m02_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records_y2027m02
    ADD CONSTRAINT import_records_y2027m02_pkey PRIMARY KEY (client_id, id, received_at);


--
-- Name: import_records_y2027m03 import_records_y2027m03_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_records_y2027m03
    ADD CONSTRAINT import_records_y2027m03_pkey PRIMARY KEY (client_id, id, received_at);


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
-- Name: postback_attempts postback_attempts_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts
    ADD CONSTRAINT postback_attempts_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: postback_attempts_default postback_attempts_default_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts_default
    ADD CONSTRAINT postback_attempts_default_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: postback_attempts_y2026m12 postback_attempts_y2026m12_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts_y2026m12
    ADD CONSTRAINT postback_attempts_y2026m12_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: postback_attempts_y2027m01 postback_attempts_y2027m01_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts_y2027m01
    ADD CONSTRAINT postback_attempts_y2027m01_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: postback_attempts_y2027m02 postback_attempts_y2027m02_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts_y2027m02
    ADD CONSTRAINT postback_attempts_y2027m02_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: postback_attempts_y2027m03 postback_attempts_y2027m03_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_attempts_y2027m03
    ADD CONSTRAINT postback_attempts_y2027m03_pkey PRIMARY KEY (client_id, id, attempted_at);


--
-- Name: postback_jobs postback_jobs_dedupe_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_jobs
    ADD CONSTRAINT postback_jobs_dedupe_key UNIQUE (client_id, dedupe_key);


--
-- Name: postback_jobs postback_jobs_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_jobs
    ADD CONSTRAINT postback_jobs_pkey PRIMARY KEY (client_id, id);


--
-- Name: signal_keys signal_keys_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signal_keys
    ADD CONSTRAINT signal_keys_key UNIQUE NULLS NOT DISTINCT (client_id, key);


--
-- Name: signal_keys signal_keys_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signal_keys
    ADD CONSTRAINT signal_keys_pkey PRIMARY KEY (id);


--
-- Name: signals signals_client_signal_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals
    ADD CONSTRAINT signals_client_signal_key UNIQUE (client_id, api_key_id, client_signal_id, observed_at);


--
-- Name: signals_default signals_default_client_id_api_key_id_client_signal_id_obser_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals_default
    ADD CONSTRAINT signals_default_client_id_api_key_id_client_signal_id_obser_key UNIQUE (client_id, api_key_id, client_signal_id, observed_at);


--
-- Name: signals signals_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals
    ADD CONSTRAINT signals_pkey PRIMARY KEY (client_id, id, observed_at);


--
-- Name: signals_default signals_default_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals_default
    ADD CONSTRAINT signals_default_pkey PRIMARY KEY (client_id, id, observed_at);


--
-- Name: signals_y2026m12 signals_y2026m12_client_id_api_key_id_client_signal_id_obse_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals_y2026m12
    ADD CONSTRAINT signals_y2026m12_client_id_api_key_id_client_signal_id_obse_key UNIQUE (client_id, api_key_id, client_signal_id, observed_at);


--
-- Name: signals_y2026m12 signals_y2026m12_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals_y2026m12
    ADD CONSTRAINT signals_y2026m12_pkey PRIMARY KEY (client_id, id, observed_at);


--
-- Name: signals_y2027m01 signals_y2027m01_client_id_api_key_id_client_signal_id_obse_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals_y2027m01
    ADD CONSTRAINT signals_y2027m01_client_id_api_key_id_client_signal_id_obse_key UNIQUE (client_id, api_key_id, client_signal_id, observed_at);


--
-- Name: signals_y2027m01 signals_y2027m01_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals_y2027m01
    ADD CONSTRAINT signals_y2027m01_pkey PRIMARY KEY (client_id, id, observed_at);


--
-- Name: signals_y2027m02 signals_y2027m02_client_id_api_key_id_client_signal_id_obse_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals_y2027m02
    ADD CONSTRAINT signals_y2027m02_client_id_api_key_id_client_signal_id_obse_key UNIQUE (client_id, api_key_id, client_signal_id, observed_at);


--
-- Name: signals_y2027m02 signals_y2027m02_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals_y2027m02
    ADD CONSTRAINT signals_y2027m02_pkey PRIMARY KEY (client_id, id, observed_at);


--
-- Name: signals_y2027m03 signals_y2027m03_client_id_api_key_id_client_signal_id_obse_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals_y2027m03
    ADD CONSTRAINT signals_y2027m03_client_id_api_key_id_client_signal_id_obse_key UNIQUE (client_id, api_key_id, client_signal_id, observed_at);


--
-- Name: signals_y2027m03 signals_y2027m03_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signals_y2027m03
    ADD CONSTRAINT signals_y2027m03_pkey PRIMARY KEY (client_id, id, observed_at);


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
-- Name: workflow_runs workflow_runs_dedupe_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.workflow_runs
    ADD CONSTRAINT workflow_runs_dedupe_key UNIQUE (client_id, dedupe_key);


--
-- Name: workflow_runs workflow_runs_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.workflow_runs
    ADD CONSTRAINT workflow_runs_pkey PRIMARY KEY (client_id, id);


--
-- Name: workflow_steps workflow_steps_pkey; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.workflow_steps
    ADD CONSTRAINT workflow_steps_pkey PRIMARY KEY (client_id, id);


--
-- Name: workflow_steps workflow_steps_step_no_key; Type: CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.workflow_steps
    ADD CONSTRAINT workflow_steps_step_no_key UNIQUE (client_id, workflow_run_id, step_no);


--
-- Name: provider_record_actions provider_record_actions_key; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions
    ADD CONSTRAINT provider_record_actions_key UNIQUE (client_id, provider_record_id, action_type, action_at, amount);


--
-- Name: provider_record_actions_default provider_record_actions_defau_client_id_provider_record_id__key; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions_default
    ADD CONSTRAINT provider_record_actions_defau_client_id_provider_record_id__key UNIQUE (client_id, provider_record_id, action_type, action_at, amount);


--
-- Name: provider_record_actions provider_record_actions_pkey; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions
    ADD CONSTRAINT provider_record_actions_pkey PRIMARY KEY (client_id, id, action_at);


--
-- Name: provider_record_actions_default provider_record_actions_default_pkey; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions_default
    ADD CONSTRAINT provider_record_actions_default_pkey PRIMARY KEY (client_id, id, action_at);


--
-- Name: provider_record_actions_y2026m12 provider_record_actions_y2026_client_id_provider_record_id__key; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions_y2026m12
    ADD CONSTRAINT provider_record_actions_y2026_client_id_provider_record_id__key UNIQUE (client_id, provider_record_id, action_type, action_at, amount);


--
-- Name: provider_record_actions_y2026m12 provider_record_actions_y2026m12_pkey; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions_y2026m12
    ADD CONSTRAINT provider_record_actions_y2026m12_pkey PRIMARY KEY (client_id, id, action_at);


--
-- Name: provider_record_actions_y2027m01 provider_record_actions_y2027_client_id_provider_record_id__key; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions_y2027m01
    ADD CONSTRAINT provider_record_actions_y2027_client_id_provider_record_id__key UNIQUE (client_id, provider_record_id, action_type, action_at, amount);


--
-- Name: provider_record_actions_y2027m02 provider_record_actions_y2027_client_id_provider_record_id_key1; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions_y2027m02
    ADD CONSTRAINT provider_record_actions_y2027_client_id_provider_record_id_key1 UNIQUE (client_id, provider_record_id, action_type, action_at, amount);


--
-- Name: provider_record_actions_y2027m03 provider_record_actions_y2027_client_id_provider_record_id_key2; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions_y2027m03
    ADD CONSTRAINT provider_record_actions_y2027_client_id_provider_record_id_key2 UNIQUE (client_id, provider_record_id, action_type, action_at, amount);


--
-- Name: provider_record_actions_y2027m01 provider_record_actions_y2027m01_pkey; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions_y2027m01
    ADD CONSTRAINT provider_record_actions_y2027m01_pkey PRIMARY KEY (client_id, id, action_at);


--
-- Name: provider_record_actions_y2027m02 provider_record_actions_y2027m02_pkey; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions_y2027m02
    ADD CONSTRAINT provider_record_actions_y2027m02_pkey PRIMARY KEY (client_id, id, action_at);


--
-- Name: provider_record_actions_y2027m03 provider_record_actions_y2027m03_pkey; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_record_actions_y2027m03
    ADD CONSTRAINT provider_record_actions_y2027m03_pkey PRIMARY KEY (client_id, id, action_at);


--
-- Name: provider_records provider_records_pkey; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_records
    ADD CONSTRAINT provider_records_pkey PRIMARY KEY (client_id, id);


--
-- Name: provider_records provider_records_txn_key; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_records
    ADD CONSTRAINT provider_records_txn_key UNIQUE (client_id, provider_account_id, provider_txn_id);


--
-- Name: settlement_batches settlement_batches_batch_key; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.settlement_batches
    ADD CONSTRAINT settlement_batches_batch_key UNIQUE (client_id, provider_account_id, batch_ref);


--
-- Name: settlement_batches settlement_batches_pkey; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.settlement_batches
    ADD CONSTRAINT settlement_batches_pkey PRIMARY KEY (client_id, id);


--
-- Name: sync_cursors sync_cursors_pkey; Type: CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.sync_cursors
    ADD CONSTRAINT sync_cursors_pkey PRIMARY KEY (client_id, provider_account_id);


--
-- Name: schema_migrations schema_migrations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schema_migrations
    ADD CONSTRAINT schema_migrations_pkey PRIMARY KEY (version);


--
-- Name: advice_codes advice_codes_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.advice_codes
    ADD CONSTRAINT advice_codes_pkey PRIMARY KEY (code);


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
-- Name: decline_code_map decline_code_map_key; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.decline_code_map
    ADD CONSTRAINT decline_code_map_key UNIQUE (provider_code, flow, code_type, raw_code, effective_on);


--
-- Name: decline_code_map decline_code_map_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.decline_code_map
    ADD CONSTRAINT decline_code_map_pkey PRIMARY KEY (id);


--
-- Name: decline_codes decline_codes_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.decline_codes
    ADD CONSTRAINT decline_codes_pkey PRIMARY KEY (code);


--
-- Name: event_types event_types_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.event_types
    ADD CONSTRAINT event_types_pkey PRIMARY KEY (code);


--
-- Name: money_line_type_map money_line_type_map_key; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.money_line_type_map
    ADD CONSTRAINT money_line_type_map_key UNIQUE NULLS NOT DISTINCT (client_id, provider_code, raw_type, raw_subtype, raw_description_pattern, effective_on);


--
-- Name: money_line_type_map money_line_type_map_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.money_line_type_map
    ADD CONSTRAINT money_line_type_map_pkey PRIMARY KEY (id);


--
-- Name: money_line_types money_line_types_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.money_line_types
    ADD CONSTRAINT money_line_types_pkey PRIMARY KEY (code);


--
-- Name: order_types order_types_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.order_types
    ADD CONSTRAINT order_types_pkey PRIMARY KEY (code);


--
-- Name: payment_method_families payment_method_families_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.payment_method_families
    ADD CONSTRAINT payment_method_families_pkey PRIMARY KEY (code);


--
-- Name: payment_method_types payment_method_types_code_family_key; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.payment_method_types
    ADD CONSTRAINT payment_method_types_code_family_key UNIQUE (code, family);


--
-- Name: payment_method_types payment_method_types_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.payment_method_types
    ADD CONSTRAINT payment_method_types_pkey PRIMARY KEY (code);


--
-- Name: provider_currency_rules provider_currency_rules_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.provider_currency_rules
    ADD CONSTRAINT provider_currency_rules_pkey PRIMARY KEY (provider_code, currency);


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
-- Name: retry_limits retry_limits_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.retry_limits
    ADD CONSTRAINT retry_limits_pkey PRIMARY KEY (id);


--
-- Name: transaction_types transaction_types_pkey; Type: CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.transaction_types
    ADD CONSTRAINT transaction_types_pkey PRIMARY KEY (code);


--
-- Name: mandates mandates_pkey; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.mandates
    ADD CONSTRAINT mandates_pkey PRIMARY KEY (client_id, id);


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
-- Name: payment_method_cof_anchors payment_method_cof_anchors_pkey; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.payment_method_cof_anchors
    ADD CONSTRAINT payment_method_cof_anchors_pkey PRIMARY KEY (client_id, id);


--
-- Name: retry_schedules retry_schedules_pkey; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.retry_schedules
    ADD CONSTRAINT retry_schedules_pkey PRIMARY KEY (client_id, id);


--
-- Name: subscriptions subscriptions_origin_item_key; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_origin_item_key UNIQUE (client_id, origin_order_item_id);


--
-- Name: subscriptions subscriptions_pkey; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_pkey PRIMARY KEY (client_id, id);


--
-- Name: transactions transactions_pkey; Type: CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_pkey PRIMARY KEY (client_id, id);


--
-- Name: user_mfa_methods_user_idx; Type: INDEX; Schema: access; Owner: -
--

CREATE INDEX user_mfa_methods_user_idx ON access.user_mfa_methods USING btree (client_id, user_id);


--
-- Name: user_sessions_user_idx; Type: INDEX; Schema: access; Owner: -
--

CREATE INDEX user_sessions_user_idx ON access.user_sessions USING btree (client_id, user_id);


--
-- Name: users_client_id_lower_email_key; Type: INDEX; Schema: access; Owner: -
--

CREATE UNIQUE INDEX users_client_id_lower_email_key ON access.users USING btree (client_id, lower(email));


--
-- Name: addresses_client_id_customer_id_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX addresses_client_id_customer_id_idx ON crm.addresses USING btree (client_id, customer_id);


--
-- Name: blocklist_entries_active_key; Type: INDEX; Schema: crm; Owner: -
--

CREATE UNIQUE INDEX blocklist_entries_active_key ON crm.blocklist_entries USING btree (client_id, match_type, value_normalized, scope_type, scope_id) NULLS NOT DISTINCT WHERE (deactivated_at IS NULL);


--
-- Name: blocklist_entries_ip_range_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX blocklist_entries_ip_range_idx ON crm.blocklist_entries USING gist (ip_range inet_ops) WHERE (ip_range IS NOT NULL);


--
-- Name: blocklist_entries_lookup_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX blocklist_entries_lookup_idx ON crm.blocklist_entries USING btree (client_id, match_type, value_normalized);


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
-- Name: payment_method_tokens_token_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX payment_method_tokens_token_idx ON crm.payment_method_tokens USING btree (client_id, provider_code, token);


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
-- Name: prospects_created_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX prospects_created_idx ON crm.prospects USING btree (client_id, created_at);


--
-- Name: prospects_email_idx; Type: INDEX; Schema: crm; Owner: -
--

CREATE INDEX prospects_email_idx ON crm.prospects USING btree (client_id, lower(email));


--
-- Name: alerts_network_alert_key; Type: INDEX; Schema: disputes; Owner: -
--

CREATE UNIQUE INDEX alerts_network_alert_key ON disputes.alerts USING btree (client_id, alert_source, network_alert_id) WHERE (network_alert_id IS NOT NULL);


--
-- Name: alerts_open_idx; Type: INDEX; Schema: disputes; Owner: -
--

CREATE INDEX alerts_open_idx ON disputes.alerts USING btree (client_id, respond_by) WHERE (status = ANY (ARRAY['new'::text, 'in_progress'::text]));


--
-- Name: alerts_order_idx; Type: INDEX; Schema: disputes; Owner: -
--

CREATE INDEX alerts_order_idx ON disputes.alerts USING btree (client_id, order_id);


--
-- Name: dispute_updates_dispute_idx; Type: INDEX; Schema: disputes; Owner: -
--

CREATE INDEX dispute_updates_dispute_idx ON disputes.dispute_updates USING btree (client_id, dispute_id, occurred_at);


--
-- Name: disputes_chargeback_on_idx; Type: INDEX; Schema: disputes; Owner: -
--

CREATE INDEX disputes_chargeback_on_idx ON disputes.disputes USING btree (client_id, chargeback_on);


--
-- Name: disputes_network_case_key; Type: INDEX; Schema: disputes; Owner: -
--

CREATE UNIQUE INDEX disputes_network_case_key ON disputes.disputes USING btree (client_id, network, network_case_id) WHERE (network_case_id IS NOT NULL);


--
-- Name: disputes_order_idx; Type: INDEX; Schema: disputes; Owner: -
--

CREATE INDEX disputes_order_idx ON disputes.disputes USING btree (client_id, order_id);


--
-- Name: disputes_unmatched_idx; Type: INDEX; Schema: disputes; Owner: -
--

CREATE INDEX disputes_unmatched_idx ON disputes.disputes USING btree (client_id, card_bin, card_last4, txn_amount) WHERE (match_status <> 'matched'::text);


--
-- Name: provider_accounts_webhook_token_key; Type: INDEX; Schema: merchant; Owner: -
--

CREATE UNIQUE INDEX provider_accounts_webhook_token_key ON merchant.provider_accounts USING btree (webhook_token) WHERE (webhook_token IS NOT NULL);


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
-- Name: blocklist_hits_entry_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX blocklist_hits_entry_idx ON platform.blocklist_hits USING btree (client_id, blocklist_entry_id, created_at);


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
-- Name: external_refs_entity_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX external_refs_entity_idx ON platform.external_refs USING btree (client_id, entity_type, entity_id);


--
-- Name: external_refs_external_id_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX external_refs_external_id_idx ON platform.external_refs USING btree (client_id, external_id);


--
-- Name: import_records_external_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX import_records_external_idx ON ONLY platform.import_records USING btree (client_id, source_account_id, external_type, external_id);


--
-- Name: import_records_default_client_id_source_account_id_external_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX import_records_default_client_id_source_account_id_external_idx ON platform.import_records_default USING btree (client_id, source_account_id, external_type, external_id);


--
-- Name: import_records_y2026m12_client_id_source_account_id_externa_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX import_records_y2026m12_client_id_source_account_id_externa_idx ON platform.import_records_y2026m12 USING btree (client_id, source_account_id, external_type, external_id);


--
-- Name: import_records_y2027m01_client_id_source_account_id_externa_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX import_records_y2027m01_client_id_source_account_id_externa_idx ON platform.import_records_y2027m01 USING btree (client_id, source_account_id, external_type, external_id);


--
-- Name: import_records_y2027m02_client_id_source_account_id_externa_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX import_records_y2027m02_client_id_source_account_id_externa_idx ON platform.import_records_y2027m02 USING btree (client_id, source_account_id, external_type, external_id);


--
-- Name: import_records_y2027m03_client_id_source_account_id_externa_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX import_records_y2027m03_client_id_source_account_id_externa_idx ON platform.import_records_y2027m03 USING btree (client_id, source_account_id, external_type, external_id);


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
-- Name: postback_jobs_due_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX postback_jobs_due_idx ON platform.postback_jobs USING btree (client_id, next_attempt_at) WHERE (status = 'pending'::text);


--
-- Name: signals_subject_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX signals_subject_idx ON ONLY platform.signals USING btree (client_id, subject_type, subject_id, observed_at);


--
-- Name: signals_default_client_id_subject_type_subject_id_observed__idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX signals_default_client_id_subject_type_subject_id_observed__idx ON platform.signals_default USING btree (client_id, subject_type, subject_id, observed_at);


--
-- Name: signals_y2026m12_client_id_subject_type_subject_id_observed_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX signals_y2026m12_client_id_subject_type_subject_id_observed_idx ON platform.signals_y2026m12 USING btree (client_id, subject_type, subject_id, observed_at);


--
-- Name: signals_y2027m01_client_id_subject_type_subject_id_observed_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX signals_y2027m01_client_id_subject_type_subject_id_observed_idx ON platform.signals_y2027m01 USING btree (client_id, subject_type, subject_id, observed_at);


--
-- Name: signals_y2027m02_client_id_subject_type_subject_id_observed_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX signals_y2027m02_client_id_subject_type_subject_id_observed_idx ON platform.signals_y2027m02 USING btree (client_id, subject_type, subject_id, observed_at);


--
-- Name: signals_y2027m03_client_id_subject_type_subject_id_observed_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX signals_y2027m03_client_id_subject_type_subject_id_observed_idx ON platform.signals_y2027m03 USING btree (client_id, subject_type, subject_id, observed_at);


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
-- Name: workflow_runs_due_idx; Type: INDEX; Schema: platform; Owner: -
--

CREATE INDEX workflow_runs_due_idx ON platform.workflow_runs USING btree (client_id, status, run_at);


--
-- Name: provider_record_actions_batch_idx; Type: INDEX; Schema: provider; Owner: -
--

CREATE INDEX provider_record_actions_batch_idx ON ONLY provider.provider_record_actions USING btree (client_id, batch_ref) WHERE (batch_ref IS NOT NULL);


--
-- Name: provider_record_actions_default_client_id_batch_ref_idx; Type: INDEX; Schema: provider; Owner: -
--

CREATE INDEX provider_record_actions_default_client_id_batch_ref_idx ON provider.provider_record_actions_default USING btree (client_id, batch_ref) WHERE (batch_ref IS NOT NULL);


--
-- Name: provider_record_actions_y2026m12_client_id_batch_ref_idx; Type: INDEX; Schema: provider; Owner: -
--

CREATE INDEX provider_record_actions_y2026m12_client_id_batch_ref_idx ON provider.provider_record_actions_y2026m12 USING btree (client_id, batch_ref) WHERE (batch_ref IS NOT NULL);


--
-- Name: provider_record_actions_y2027m01_client_id_batch_ref_idx; Type: INDEX; Schema: provider; Owner: -
--

CREATE INDEX provider_record_actions_y2027m01_client_id_batch_ref_idx ON provider.provider_record_actions_y2027m01 USING btree (client_id, batch_ref) WHERE (batch_ref IS NOT NULL);


--
-- Name: provider_record_actions_y2027m02_client_id_batch_ref_idx; Type: INDEX; Schema: provider; Owner: -
--

CREATE INDEX provider_record_actions_y2027m02_client_id_batch_ref_idx ON provider.provider_record_actions_y2027m02 USING btree (client_id, batch_ref) WHERE (batch_ref IS NOT NULL);


--
-- Name: provider_record_actions_y2027m03_client_id_batch_ref_idx; Type: INDEX; Schema: provider; Owner: -
--

CREATE INDEX provider_record_actions_y2027m03_client_id_batch_ref_idx ON provider.provider_record_actions_y2027m03 USING btree (client_id, batch_ref) WHERE (batch_ref IS NOT NULL);


--
-- Name: provider_records_our_ref_idx; Type: INDEX; Schema: provider; Owner: -
--

CREATE INDEX provider_records_our_ref_idx ON provider.provider_records USING btree (client_id, our_ref_sent);


--
-- Name: provider_records_transaction_idx; Type: INDEX; Schema: provider; Owner: -
--

CREATE INDEX provider_records_transaction_idx ON provider.provider_records USING btree (client_id, transaction_id);


--
-- Name: settlement_batches_settled_on_idx; Type: INDEX; Schema: provider; Owner: -
--

CREATE INDEX settlement_batches_settled_on_idx ON provider.settlement_batches USING btree (client_id, settled_on DESC);


--
-- Name: cof_anchors_current_key; Type: INDEX; Schema: sales; Owner: -
--

CREATE UNIQUE INDEX cof_anchors_current_key ON sales.payment_method_cof_anchors USING btree (client_id, payment_method_id, provider_account_id) WHERE (superseded_at IS NULL);


--
-- Name: mandates_subscription_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX mandates_subscription_idx ON sales.mandates USING btree (client_id, subscription_id);


--
-- Name: order_items_client_id_order_id_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX order_items_client_id_order_id_idx ON sales.order_items USING btree (client_id, order_id);


--
-- Name: orders_affiliate_placed_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX orders_affiliate_placed_idx ON sales.orders USING btree (client_id, affiliate_id, placed_at);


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
-- Name: orders_site_placed_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX orders_site_placed_idx ON sales.orders USING btree (client_id, site_id, placed_at);


--
-- Name: orders_subscription_cycle_key; Type: INDEX; Schema: sales; Owner: -
--

CREATE UNIQUE INDEX orders_subscription_cycle_key ON sales.orders USING btree (client_id, subscription_id, cycle_no) WHERE (subscription_id IS NOT NULL);


--
-- Name: retry_schedules_due_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX retry_schedules_due_idx ON sales.retry_schedules USING btree (client_id, status, run_at) WHERE (status = 'pending'::text);


--
-- Name: subscriptions_customer_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX subscriptions_customer_idx ON sales.subscriptions USING btree (client_id, customer_id);


--
-- Name: subscriptions_due_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX subscriptions_due_idx ON sales.subscriptions USING btree (client_id, status, next_bill_at);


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
-- Name: transactions_corrects_key; Type: INDEX; Schema: sales; Owner: -
--

CREATE UNIQUE INDEX transactions_corrects_key ON sales.transactions USING btree (client_id, corrects_transaction_id) WHERE (corrects_transaction_id IS NOT NULL);


--
-- Name: transactions_fingerprint_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX transactions_fingerprint_idx ON sales.transactions USING btree (client_id, card_fingerprint, created_at) WHERE (card_fingerprint IS NOT NULL);


--
-- Name: transactions_provider_txn_approved_key; Type: INDEX; Schema: sales; Owner: -
--

CREATE UNIQUE INDEX transactions_provider_txn_approved_key ON sales.transactions USING btree (client_id, provider_account_id, provider_txn_id, transaction_type) WHERE ((status = 'approved'::text) AND (provider_txn_id IS NOT NULL));


--
-- Name: transactions_provider_txn_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX transactions_provider_txn_idx ON sales.transactions USING btree (client_id, provider_account_id, provider_txn_id) WHERE (provider_txn_id IS NOT NULL);


--
-- Name: transactions_subscription_idx; Type: INDEX; Schema: sales; Owner: -
--

CREATE INDEX transactions_subscription_idx ON sales.transactions USING btree (client_id, subscription_id) WHERE (subscription_id IS NOT NULL);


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
-- Name: import_records_default_client_id_source_account_id_external_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.import_records_external_idx ATTACH PARTITION platform.import_records_default_client_id_source_account_id_external_idx;


--
-- Name: import_records_default_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.import_records_pkey ATTACH PARTITION platform.import_records_default_pkey;


--
-- Name: import_records_y2026m12_client_id_source_account_id_externa_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.import_records_external_idx ATTACH PARTITION platform.import_records_y2026m12_client_id_source_account_id_externa_idx;


--
-- Name: import_records_y2026m12_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.import_records_pkey ATTACH PARTITION platform.import_records_y2026m12_pkey;


--
-- Name: import_records_y2027m01_client_id_source_account_id_externa_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.import_records_external_idx ATTACH PARTITION platform.import_records_y2027m01_client_id_source_account_id_externa_idx;


--
-- Name: import_records_y2027m01_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.import_records_pkey ATTACH PARTITION platform.import_records_y2027m01_pkey;


--
-- Name: import_records_y2027m02_client_id_source_account_id_externa_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.import_records_external_idx ATTACH PARTITION platform.import_records_y2027m02_client_id_source_account_id_externa_idx;


--
-- Name: import_records_y2027m02_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.import_records_pkey ATTACH PARTITION platform.import_records_y2027m02_pkey;


--
-- Name: import_records_y2027m03_client_id_source_account_id_externa_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.import_records_external_idx ATTACH PARTITION platform.import_records_y2027m03_client_id_source_account_id_externa_idx;


--
-- Name: import_records_y2027m03_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.import_records_pkey ATTACH PARTITION platform.import_records_y2027m03_pkey;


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
-- Name: postback_attempts_default_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.postback_attempts_pkey ATTACH PARTITION platform.postback_attempts_default_pkey;


--
-- Name: postback_attempts_y2026m12_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.postback_attempts_pkey ATTACH PARTITION platform.postback_attempts_y2026m12_pkey;


--
-- Name: postback_attempts_y2027m01_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.postback_attempts_pkey ATTACH PARTITION platform.postback_attempts_y2027m01_pkey;


--
-- Name: postback_attempts_y2027m02_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.postback_attempts_pkey ATTACH PARTITION platform.postback_attempts_y2027m02_pkey;


--
-- Name: postback_attempts_y2027m03_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.postback_attempts_pkey ATTACH PARTITION platform.postback_attempts_y2027m03_pkey;


--
-- Name: signals_default_client_id_api_key_id_client_signal_id_obser_key; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_client_signal_key ATTACH PARTITION platform.signals_default_client_id_api_key_id_client_signal_id_obser_key;


--
-- Name: signals_default_client_id_subject_type_subject_id_observed__idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_subject_idx ATTACH PARTITION platform.signals_default_client_id_subject_type_subject_id_observed__idx;


--
-- Name: signals_default_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_pkey ATTACH PARTITION platform.signals_default_pkey;


--
-- Name: signals_y2026m12_client_id_api_key_id_client_signal_id_obse_key; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_client_signal_key ATTACH PARTITION platform.signals_y2026m12_client_id_api_key_id_client_signal_id_obse_key;


--
-- Name: signals_y2026m12_client_id_subject_type_subject_id_observed_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_subject_idx ATTACH PARTITION platform.signals_y2026m12_client_id_subject_type_subject_id_observed_idx;


--
-- Name: signals_y2026m12_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_pkey ATTACH PARTITION platform.signals_y2026m12_pkey;


--
-- Name: signals_y2027m01_client_id_api_key_id_client_signal_id_obse_key; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_client_signal_key ATTACH PARTITION platform.signals_y2027m01_client_id_api_key_id_client_signal_id_obse_key;


--
-- Name: signals_y2027m01_client_id_subject_type_subject_id_observed_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_subject_idx ATTACH PARTITION platform.signals_y2027m01_client_id_subject_type_subject_id_observed_idx;


--
-- Name: signals_y2027m01_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_pkey ATTACH PARTITION platform.signals_y2027m01_pkey;


--
-- Name: signals_y2027m02_client_id_api_key_id_client_signal_id_obse_key; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_client_signal_key ATTACH PARTITION platform.signals_y2027m02_client_id_api_key_id_client_signal_id_obse_key;


--
-- Name: signals_y2027m02_client_id_subject_type_subject_id_observed_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_subject_idx ATTACH PARTITION platform.signals_y2027m02_client_id_subject_type_subject_id_observed_idx;


--
-- Name: signals_y2027m02_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_pkey ATTACH PARTITION platform.signals_y2027m02_pkey;


--
-- Name: signals_y2027m03_client_id_api_key_id_client_signal_id_obse_key; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_client_signal_key ATTACH PARTITION platform.signals_y2027m03_client_id_api_key_id_client_signal_id_obse_key;


--
-- Name: signals_y2027m03_client_id_subject_type_subject_id_observed_idx; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_subject_idx ATTACH PARTITION platform.signals_y2027m03_client_id_subject_type_subject_id_observed_idx;


--
-- Name: signals_y2027m03_pkey; Type: INDEX ATTACH; Schema: platform; Owner: -
--

ALTER INDEX platform.signals_pkey ATTACH PARTITION platform.signals_y2027m03_pkey;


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
-- Name: provider_record_actions_defau_client_id_provider_record_id__key; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_key ATTACH PARTITION provider.provider_record_actions_defau_client_id_provider_record_id__key;


--
-- Name: provider_record_actions_default_client_id_batch_ref_idx; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_batch_idx ATTACH PARTITION provider.provider_record_actions_default_client_id_batch_ref_idx;


--
-- Name: provider_record_actions_default_pkey; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_pkey ATTACH PARTITION provider.provider_record_actions_default_pkey;


--
-- Name: provider_record_actions_y2026_client_id_provider_record_id__key; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_key ATTACH PARTITION provider.provider_record_actions_y2026_client_id_provider_record_id__key;


--
-- Name: provider_record_actions_y2026m12_client_id_batch_ref_idx; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_batch_idx ATTACH PARTITION provider.provider_record_actions_y2026m12_client_id_batch_ref_idx;


--
-- Name: provider_record_actions_y2026m12_pkey; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_pkey ATTACH PARTITION provider.provider_record_actions_y2026m12_pkey;


--
-- Name: provider_record_actions_y2027_client_id_provider_record_id__key; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_key ATTACH PARTITION provider.provider_record_actions_y2027_client_id_provider_record_id__key;


--
-- Name: provider_record_actions_y2027_client_id_provider_record_id_key1; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_key ATTACH PARTITION provider.provider_record_actions_y2027_client_id_provider_record_id_key1;


--
-- Name: provider_record_actions_y2027_client_id_provider_record_id_key2; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_key ATTACH PARTITION provider.provider_record_actions_y2027_client_id_provider_record_id_key2;


--
-- Name: provider_record_actions_y2027m01_client_id_batch_ref_idx; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_batch_idx ATTACH PARTITION provider.provider_record_actions_y2027m01_client_id_batch_ref_idx;


--
-- Name: provider_record_actions_y2027m01_pkey; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_pkey ATTACH PARTITION provider.provider_record_actions_y2027m01_pkey;


--
-- Name: provider_record_actions_y2027m02_client_id_batch_ref_idx; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_batch_idx ATTACH PARTITION provider.provider_record_actions_y2027m02_client_id_batch_ref_idx;


--
-- Name: provider_record_actions_y2027m02_pkey; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_pkey ATTACH PARTITION provider.provider_record_actions_y2027m02_pkey;


--
-- Name: provider_record_actions_y2027m03_client_id_batch_ref_idx; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_batch_idx ATTACH PARTITION provider.provider_record_actions_y2027m03_client_id_batch_ref_idx;


--
-- Name: provider_record_actions_y2027m03_pkey; Type: INDEX ATTACH; Schema: provider; Owner: -
--

ALTER INDEX provider.provider_record_actions_pkey ATTACH PARTITION provider.provider_record_actions_y2027m03_pkey;


--
-- Name: api_keys set_updated_at; Type: TRIGGER; Schema: access; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.api_keys FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: clients set_updated_at; Type: TRIGGER; Schema: access; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.clients FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: source_accounts set_updated_at; Type: TRIGGER; Schema: access; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.source_accounts FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: user_invites set_updated_at; Type: TRIGGER; Schema: access; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.user_invites FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: user_mfa_methods set_updated_at; Type: TRIGGER; Schema: access; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.user_mfa_methods FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: user_sessions set_updated_at; Type: TRIGGER; Schema: access; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.user_sessions FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: users set_updated_at; Type: TRIGGER; Schema: access; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.users FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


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
-- Name: site_domains set_updated_at; Type: TRIGGER; Schema: catalog; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.site_domains FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: site_mids set_updated_at; Type: TRIGGER; Schema: catalog; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.site_mids FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: sites set_updated_at; Type: TRIGGER; Schema: catalog; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.sites FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: blocklist_entries check_reason_code; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER check_reason_code BEFORE INSERT OR UPDATE ON crm.blocklist_entries FOR EACH ROW EXECUTE FUNCTION platform.check_reason_code();


--
-- Name: notes forbid_change; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON crm.notes FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: addresses set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.addresses FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: affiliate_sites set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.affiliate_sites FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: affiliate_subs set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.affiliate_subs FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: affiliates set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.affiliates FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: blocklist_entries set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.blocklist_entries FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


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
-- Name: postback_configs set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.postback_configs FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: prospects set_updated_at; Type: TRIGGER; Schema: crm; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.prospects FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: dispute_updates forbid_change; Type: TRIGGER; Schema: disputes; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON disputes.dispute_updates FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: alerts set_updated_at; Type: TRIGGER; Schema: disputes; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON disputes.alerts FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: disputes set_updated_at; Type: TRIGGER; Schema: disputes; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON disputes.disputes FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: mid_funding_terms check_overlap; Type: TRIGGER; Schema: merchant; Owner: -
--

CREATE TRIGGER check_overlap BEFORE INSERT OR UPDATE ON merchant.mid_funding_terms FOR EACH ROW EXECUTE FUNCTION merchant.check_funding_terms_overlap();


--
-- Name: bank_accounts set_updated_at; Type: TRIGGER; Schema: merchant; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.bank_accounts FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: mid_external_ids set_updated_at; Type: TRIGGER; Schema: merchant; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.mid_external_ids FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: mid_funding_terms set_updated_at; Type: TRIGGER; Schema: merchant; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.mid_funding_terms FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: mids set_updated_at; Type: TRIGGER; Schema: merchant; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.mids FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: processor_accounts set_updated_at; Type: TRIGGER; Schema: merchant; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.processor_accounts FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: provider_accounts set_updated_at; Type: TRIGGER; Schema: merchant; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.provider_accounts FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: api_requests forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.api_requests FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: blocklist_hits forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.blocklist_hits FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: events forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.events FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: import_records forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.import_records FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: inbound_messages forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.inbound_messages FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: outbound_requests forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.outbound_requests FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: postback_attempts forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.postback_attempts FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: signals forbid_change; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON platform.signals FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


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
-- Name: identity_links set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.identity_links FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: import_batches set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.import_batches FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: import_mappings set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.import_mappings FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: inbound_receipts set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.inbound_receipts FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: postback_jobs set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.postback_jobs FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: signal_keys set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.signal_keys FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: webhook_deliveries set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.webhook_deliveries FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: webhook_endpoints set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.webhook_endpoints FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: workflow_runs set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.workflow_runs FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: workflow_steps set_updated_at; Type: TRIGGER; Schema: platform; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.workflow_steps FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: provider_record_actions forbid_change; Type: TRIGGER; Schema: provider; Owner: -
--

CREATE TRIGGER forbid_change BEFORE DELETE OR UPDATE ON provider.provider_record_actions FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();


--
-- Name: provider_records set_updated_at; Type: TRIGGER; Schema: provider; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON provider.provider_records FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: settlement_batches set_updated_at; Type: TRIGGER; Schema: provider; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON provider.settlement_batches FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: sync_cursors set_updated_at; Type: TRIGGER; Schema: provider; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON provider.sync_cursors FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: reason_codes set_updated_at; Type: TRIGGER; Schema: ref; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON ref.reason_codes FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: retry_schedules check_reason_code; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER check_reason_code BEFORE INSERT OR UPDATE ON sales.retry_schedules FOR EACH ROW EXECUTE FUNCTION platform.check_reason_code();


--
-- Name: subscriptions check_reason_code; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER check_reason_code BEFORE INSERT OR UPDATE ON sales.subscriptions FOR EACH ROW EXECUTE FUNCTION platform.check_reason_code_columns('pause_reason_code_id', 'cancel_reason_code_id');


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
-- Name: mandates forward_only; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER forward_only BEFORE DELETE OR UPDATE ON sales.mandates FOR EACH ROW EXECUTE FUNCTION sales.mandates_forward_only();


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
-- Name: payment_method_cof_anchors set_updated_at; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON sales.payment_method_cof_anchors FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: retry_schedules set_updated_at; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON sales.retry_schedules FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: subscriptions set_updated_at; Type: TRIGGER; Schema: sales; Owner: -
--

CREATE TRIGGER set_updated_at BEFORE UPDATE ON sales.subscriptions FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();


--
-- Name: api_keys api_keys_client_id_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.api_keys
    ADD CONSTRAINT api_keys_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: api_keys api_keys_created_by_user_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.api_keys
    ADD CONSTRAINT api_keys_created_by_user_fkey FOREIGN KEY (client_id, created_by_user_id) REFERENCES access.users(client_id, id);


--
-- Name: api_keys api_keys_provider_code_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.api_keys
    ADD CONSTRAINT api_keys_provider_code_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers(code);


--
-- Name: source_accounts source_accounts_client_id_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.source_accounts
    ADD CONSTRAINT source_accounts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: source_accounts source_accounts_provider_code_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.source_accounts
    ADD CONSTRAINT source_accounts_provider_code_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers(code);


--
-- Name: user_invites user_invites_user_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.user_invites
    ADD CONSTRAINT user_invites_user_fkey FOREIGN KEY (client_id, user_id) REFERENCES access.users(client_id, id);


--
-- Name: user_mfa_methods user_mfa_methods_user_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.user_mfa_methods
    ADD CONSTRAINT user_mfa_methods_user_fkey FOREIGN KEY (client_id, user_id) REFERENCES access.users(client_id, id);


--
-- Name: user_sessions user_sessions_user_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.user_sessions
    ADD CONSTRAINT user_sessions_user_fkey FOREIGN KEY (client_id, user_id) REFERENCES access.users(client_id, id);


--
-- Name: users users_client_id_fkey; Type: FK CONSTRAINT; Schema: access; Owner: -
--

ALTER TABLE ONLY access.users
    ADD CONSTRAINT users_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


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
-- Name: site_domains site_domains_site_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.site_domains
    ADD CONSTRAINT site_domains_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites(client_id, id);


--
-- Name: site_mids site_mids_mid_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.site_mids
    ADD CONSTRAINT site_mids_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: site_mids site_mids_site_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.site_mids
    ADD CONSTRAINT site_mids_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites(client_id, id);


--
-- Name: sites sites_client_id_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.sites
    ADD CONSTRAINT sites_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: sites sites_default_campaign_fkey; Type: FK CONSTRAINT; Schema: catalog; Owner: -
--

ALTER TABLE ONLY catalog.sites
    ADD CONSTRAINT sites_default_campaign_fkey FOREIGN KEY (client_id, default_campaign_id) REFERENCES catalog.campaigns(client_id, id);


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
-- Name: affiliate_sites affiliate_sites_affiliate_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliate_sites
    ADD CONSTRAINT affiliate_sites_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates(client_id, id);


--
-- Name: affiliate_sites affiliate_sites_site_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliate_sites
    ADD CONSTRAINT affiliate_sites_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites(client_id, id);


--
-- Name: affiliate_subs affiliate_subs_affiliate_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliate_subs
    ADD CONSTRAINT affiliate_subs_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates(client_id, id);


--
-- Name: affiliates affiliates_client_id_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliates
    ADD CONSTRAINT affiliates_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: affiliates affiliates_currency_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliates
    ADD CONSTRAINT affiliates_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: affiliates affiliates_network_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.affiliates
    ADD CONSTRAINT affiliates_network_fkey FOREIGN KEY (network_code) REFERENCES ref.providers(code);


--
-- Name: blocklist_entries blocklist_entries_client_id_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.blocklist_entries
    ADD CONSTRAINT blocklist_entries_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: blocklist_entries blocklist_entries_created_by_user_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.blocklist_entries
    ADD CONSTRAINT blocklist_entries_created_by_user_fkey FOREIGN KEY (client_id, created_by_user_id) REFERENCES access.users(client_id, id);


--
-- Name: blocklist_entries blocklist_entries_customer_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.blocklist_entries
    ADD CONSTRAINT blocklist_entries_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers(client_id, id);


--
-- Name: blocklist_entries blocklist_entries_reason_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.blocklist_entries
    ADD CONSTRAINT blocklist_entries_reason_fkey FOREIGN KEY (reason_code_id) REFERENCES ref.reason_codes(id);


--
-- Name: customers customers_client_id_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.customers
    ADD CONSTRAINT customers_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: customers customers_source_account_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.customers
    ADD CONSTRAINT customers_source_account_fkey FOREIGN KEY (client_id, source_account_id) REFERENCES access.source_accounts(client_id, id);


--
-- Name: notes notes_author_user_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.notes
    ADD CONSTRAINT notes_author_user_fkey FOREIGN KEY (client_id, author_user_id) REFERENCES access.users(client_id, id);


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
-- Name: payment_methods payment_methods_method_type_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.payment_methods
    ADD CONSTRAINT payment_methods_method_type_fkey FOREIGN KEY (method_type, method_family) REFERENCES ref.payment_method_types(code, family);


--
-- Name: postback_configs postback_configs_affiliate_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.postback_configs
    ADD CONSTRAINT postback_configs_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates(client_id, id);


--
-- Name: postback_configs postback_configs_campaign_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.postback_configs
    ADD CONSTRAINT postback_configs_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns(client_id, id);


--
-- Name: postback_configs postback_configs_client_id_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.postback_configs
    ADD CONSTRAINT postback_configs_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: postback_configs postback_configs_offer_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.postback_configs
    ADD CONSTRAINT postback_configs_offer_fkey FOREIGN KEY (client_id, offer_id) REFERENCES catalog.offers(client_id, id);


--
-- Name: postback_configs postback_configs_site_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.postback_configs
    ADD CONSTRAINT postback_configs_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites(client_id, id);


--
-- Name: prospects prospects_affiliate_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.prospects
    ADD CONSTRAINT prospects_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates(client_id, id);


--
-- Name: prospects prospects_affiliate_sub_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.prospects
    ADD CONSTRAINT prospects_affiliate_sub_fkey FOREIGN KEY (client_id, affiliate_sub_id) REFERENCES crm.affiliate_subs(client_id, id);


--
-- Name: prospects prospects_campaign_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.prospects
    ADD CONSTRAINT prospects_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns(client_id, id);


--
-- Name: prospects prospects_site_fkey; Type: FK CONSTRAINT; Schema: crm; Owner: -
--

ALTER TABLE ONLY crm.prospects
    ADD CONSTRAINT prospects_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites(client_id, id);


--
-- Name: alerts alerts_became_dispute_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_became_dispute_fkey FOREIGN KEY (client_id, became_dispute_id) REFERENCES disputes.disputes(client_id, id);


--
-- Name: alerts alerts_client_id_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: alerts alerts_currency_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: alerts alerts_customer_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers(client_id, id);


--
-- Name: alerts alerts_mid_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: alerts alerts_order_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders(client_id, id);


--
-- Name: alerts alerts_provider_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_provider_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers(code);


--
-- Name: alerts alerts_refund_transaction_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_refund_transaction_fkey FOREIGN KEY (client_id, refund_transaction_id) REFERENCES sales.transactions(client_id, id);


--
-- Name: alerts alerts_source_account_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_source_account_fkey FOREIGN KEY (client_id, source_account_id) REFERENCES access.source_accounts(client_id, id);


--
-- Name: alerts alerts_subscription_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_subscription_fkey FOREIGN KEY (client_id, subscription_id) REFERENCES sales.subscriptions(client_id, id);


--
-- Name: alerts alerts_transaction_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.alerts
    ADD CONSTRAINT alerts_transaction_fkey FOREIGN KEY (client_id, transaction_id) REFERENCES sales.transactions(client_id, id);


--
-- Name: dispute_updates dispute_updates_dispute_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.dispute_updates
    ADD CONSTRAINT dispute_updates_dispute_fkey FOREIGN KEY (client_id, dispute_id) REFERENCES disputes.disputes(client_id, id);


--
-- Name: disputes disputes_client_id_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: disputes disputes_currency_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: disputes disputes_customer_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers(client_id, id);


--
-- Name: disputes disputes_method_type_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_method_type_fkey FOREIGN KEY (method_type) REFERENCES ref.payment_method_types(code);


--
-- Name: disputes disputes_mid_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: disputes disputes_order_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders(client_id, id);


--
-- Name: disputes disputes_provider_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_provider_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers(code);


--
-- Name: disputes disputes_source_account_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_source_account_fkey FOREIGN KEY (client_id, source_account_id) REFERENCES access.source_accounts(client_id, id);


--
-- Name: disputes disputes_source_alert_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_source_alert_fkey FOREIGN KEY (client_id, source_alert_id) REFERENCES disputes.alerts(client_id, id);


--
-- Name: disputes disputes_subscription_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_subscription_fkey FOREIGN KEY (client_id, subscription_id) REFERENCES sales.subscriptions(client_id, id);


--
-- Name: disputes disputes_transaction_fkey; Type: FK CONSTRAINT; Schema: disputes; Owner: -
--

ALTER TABLE ONLY disputes.disputes
    ADD CONSTRAINT disputes_transaction_fkey FOREIGN KEY (client_id, transaction_id) REFERENCES sales.transactions(client_id, id);


--
-- Name: bank_accounts bank_accounts_client_id_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.bank_accounts
    ADD CONSTRAINT bank_accounts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: bank_accounts bank_accounts_currency_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.bank_accounts
    ADD CONSTRAINT bank_accounts_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: bank_accounts bank_accounts_feed_provider_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.bank_accounts
    ADD CONSTRAINT bank_accounts_feed_provider_fkey FOREIGN KEY (feed_provider_code) REFERENCES ref.providers(code);


--
-- Name: mid_external_ids mid_external_ids_mid_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mid_external_ids
    ADD CONSTRAINT mid_external_ids_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: mid_external_ids mid_external_ids_provider_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mid_external_ids
    ADD CONSTRAINT mid_external_ids_provider_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers(code);


--
-- Name: mid_funding_terms mid_funding_terms_bank_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mid_funding_terms
    ADD CONSTRAINT mid_funding_terms_bank_fkey FOREIGN KEY (client_id, bank_account_id) REFERENCES merchant.bank_accounts(client_id, id);


--
-- Name: mid_funding_terms mid_funding_terms_currency_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mid_funding_terms
    ADD CONSTRAINT mid_funding_terms_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: mid_funding_terms mid_funding_terms_mid_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mid_funding_terms
    ADD CONSTRAINT mid_funding_terms_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: mid_funding_terms mid_funding_terms_processor_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.mid_funding_terms
    ADD CONSTRAINT mid_funding_terms_processor_fkey FOREIGN KEY (client_id, processor_account_id) REFERENCES merchant.processor_accounts(client_id, id);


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
-- Name: processor_accounts processor_accounts_client_id_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.processor_accounts
    ADD CONSTRAINT processor_accounts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: processor_accounts processor_accounts_provider_code_fkey; Type: FK CONSTRAINT; Schema: merchant; Owner: -
--

ALTER TABLE ONLY merchant.processor_accounts
    ADD CONSTRAINT processor_accounts_provider_code_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers(code);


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
-- Name: blocklist_hits blocklist_hits_customer_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.blocklist_hits
    ADD CONSTRAINT blocklist_hits_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers(client_id, id);


--
-- Name: blocklist_hits blocklist_hits_entry_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.blocklist_hits
    ADD CONSTRAINT blocklist_hits_entry_fkey FOREIGN KEY (client_id, blocklist_entry_id) REFERENCES crm.blocklist_entries(client_id, id);


--
-- Name: blocklist_hits blocklist_hits_order_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.blocklist_hits
    ADD CONSTRAINT blocklist_hits_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders(client_id, id);


--
-- Name: blocklist_hits blocklist_hits_override_user_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.blocklist_hits
    ADD CONSTRAINT blocklist_hits_override_user_fkey FOREIGN KEY (client_id, override_user_id) REFERENCES access.users(client_id, id);


--
-- Name: blocklist_hits blocklist_hits_prospect_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.blocklist_hits
    ADD CONSTRAINT blocklist_hits_prospect_fkey FOREIGN KEY (client_id, prospect_id) REFERENCES crm.prospects(client_id, id);


--
-- Name: blocklist_hits blocklist_hits_subscription_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.blocklist_hits
    ADD CONSTRAINT blocklist_hits_subscription_fkey FOREIGN KEY (client_id, subscription_id) REFERENCES sales.subscriptions(client_id, id);


--
-- Name: external_refs external_refs_source_account_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.external_refs
    ADD CONSTRAINT external_refs_source_account_fkey FOREIGN KEY (client_id, source_account_id) REFERENCES access.source_accounts(client_id, id);


--
-- Name: idempotency_keys idempotency_keys_client_id_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.idempotency_keys
    ADD CONSTRAINT idempotency_keys_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: identity_links identity_links_affiliate_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.identity_links
    ADD CONSTRAINT identity_links_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates(client_id, id);


--
-- Name: identity_links identity_links_customer_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.identity_links
    ADD CONSTRAINT identity_links_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers(client_id, id);


--
-- Name: identity_links identity_links_order_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.identity_links
    ADD CONSTRAINT identity_links_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders(client_id, id);


--
-- Name: identity_links identity_links_prospect_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.identity_links
    ADD CONSTRAINT identity_links_prospect_fkey FOREIGN KEY (client_id, prospect_id) REFERENCES crm.prospects(client_id, id);


--
-- Name: import_batches import_batches_created_by_user_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_batches
    ADD CONSTRAINT import_batches_created_by_user_fkey FOREIGN KEY (client_id, created_by_user_id) REFERENCES access.users(client_id, id);


--
-- Name: import_batches import_batches_source_account_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_batches
    ADD CONSTRAINT import_batches_source_account_fkey FOREIGN KEY (client_id, source_account_id) REFERENCES access.source_accounts(client_id, id);


--
-- Name: import_mappings import_mappings_source_account_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.import_mappings
    ADD CONSTRAINT import_mappings_source_account_fkey FOREIGN KEY (client_id, source_account_id) REFERENCES access.source_accounts(client_id, id);


--
-- Name: import_records import_records_batch_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE platform.import_records
    ADD CONSTRAINT import_records_batch_fkey FOREIGN KEY (client_id, import_batch_id) REFERENCES platform.import_batches(client_id, id);


--
-- Name: inbound_receipts inbound_receipts_client_id_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.inbound_receipts
    ADD CONSTRAINT inbound_receipts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: postback_attempts postback_attempts_job_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE platform.postback_attempts
    ADD CONSTRAINT postback_attempts_job_fkey FOREIGN KEY (client_id, postback_job_id) REFERENCES platform.postback_jobs(client_id, id);


--
-- Name: postback_jobs postback_jobs_config_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_jobs
    ADD CONSTRAINT postback_jobs_config_fkey FOREIGN KEY (client_id, postback_config_id) REFERENCES crm.postback_configs(client_id, id);


--
-- Name: postback_jobs postback_jobs_order_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_jobs
    ADD CONSTRAINT postback_jobs_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders(client_id, id);


--
-- Name: postback_jobs postback_jobs_prospect_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.postback_jobs
    ADD CONSTRAINT postback_jobs_prospect_fkey FOREIGN KEY (client_id, prospect_id) REFERENCES crm.prospects(client_id, id);


--
-- Name: signal_keys signal_keys_client_id_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.signal_keys
    ADD CONSTRAINT signal_keys_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients(id);


--
-- Name: signals signals_key_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE platform.signals
    ADD CONSTRAINT signals_key_fkey FOREIGN KEY (signal_key_id) REFERENCES platform.signal_keys(id);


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
-- Name: workflow_steps workflow_steps_run_fkey; Type: FK CONSTRAINT; Schema: platform; Owner: -
--

ALTER TABLE ONLY platform.workflow_steps
    ADD CONSTRAINT workflow_steps_run_fkey FOREIGN KEY (client_id, workflow_run_id) REFERENCES platform.workflow_runs(client_id, id);


--
-- Name: provider_record_actions provider_record_actions_record_fkey; Type: FK CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE provider.provider_record_actions
    ADD CONSTRAINT provider_record_actions_record_fkey FOREIGN KEY (client_id, provider_record_id) REFERENCES provider.provider_records(client_id, id);


--
-- Name: provider_records provider_records_account_fkey; Type: FK CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_records
    ADD CONSTRAINT provider_records_account_fkey FOREIGN KEY (client_id, provider_account_id) REFERENCES merchant.provider_accounts(client_id, id);


--
-- Name: provider_records provider_records_mid_fkey; Type: FK CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_records
    ADD CONSTRAINT provider_records_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: provider_records provider_records_transaction_fkey; Type: FK CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.provider_records
    ADD CONSTRAINT provider_records_transaction_fkey FOREIGN KEY (client_id, transaction_id) REFERENCES sales.transactions(client_id, id);


--
-- Name: settlement_batches settlement_batches_account_fkey; Type: FK CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.settlement_batches
    ADD CONSTRAINT settlement_batches_account_fkey FOREIGN KEY (client_id, provider_account_id) REFERENCES merchant.provider_accounts(client_id, id);


--
-- Name: settlement_batches settlement_batches_mid_fkey; Type: FK CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.settlement_batches
    ADD CONSTRAINT settlement_batches_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: settlement_batches settlement_batches_provider_fkey; Type: FK CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.settlement_batches
    ADD CONSTRAINT settlement_batches_provider_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers(code);


--
-- Name: sync_cursors sync_cursors_account_fkey; Type: FK CONSTRAINT; Schema: provider; Owner: -
--

ALTER TABLE ONLY provider.sync_cursors
    ADD CONSTRAINT sync_cursors_account_fkey FOREIGN KEY (client_id, provider_account_id) REFERENCES merchant.provider_accounts(client_id, id);


--
-- Name: decline_code_map decline_code_map_advice_code_fkey; Type: FK CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.decline_code_map
    ADD CONSTRAINT decline_code_map_advice_code_fkey FOREIGN KEY (advice_code) REFERENCES ref.advice_codes(code);


--
-- Name: decline_code_map decline_code_map_decline_code_fkey; Type: FK CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.decline_code_map
    ADD CONSTRAINT decline_code_map_decline_code_fkey FOREIGN KEY (decline_code) REFERENCES ref.decline_codes(code);


--
-- Name: money_line_type_map money_line_type_map_type_fkey; Type: FK CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.money_line_type_map
    ADD CONSTRAINT money_line_type_map_type_fkey FOREIGN KEY (money_line_type) REFERENCES ref.money_line_types(code);


--
-- Name: payment_method_types payment_method_types_family_fkey; Type: FK CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.payment_method_types
    ADD CONSTRAINT payment_method_types_family_fkey FOREIGN KEY (family) REFERENCES ref.payment_method_families(code);


--
-- Name: provider_currency_rules provider_currency_rules_currency_fkey; Type: FK CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.provider_currency_rules
    ADD CONSTRAINT provider_currency_rules_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: provider_currency_rules provider_currency_rules_provider_fkey; Type: FK CONSTRAINT; Schema: ref; Owner: -
--

ALTER TABLE ONLY ref.provider_currency_rules
    ADD CONSTRAINT provider_currency_rules_provider_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers(code);


--
-- Name: payment_method_cof_anchors cof_anchors_mid_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.payment_method_cof_anchors
    ADD CONSTRAINT cof_anchors_mid_fkey FOREIGN KEY (client_id, initial_mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: payment_method_cof_anchors cof_anchors_payment_method_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.payment_method_cof_anchors
    ADD CONSTRAINT cof_anchors_payment_method_fkey FOREIGN KEY (client_id, payment_method_id) REFERENCES crm.payment_methods(client_id, id);


--
-- Name: payment_method_cof_anchors cof_anchors_provider_account_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.payment_method_cof_anchors
    ADD CONSTRAINT cof_anchors_provider_account_fkey FOREIGN KEY (client_id, provider_account_id) REFERENCES merchant.provider_accounts(client_id, id);


--
-- Name: payment_method_cof_anchors cof_anchors_transaction_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.payment_method_cof_anchors
    ADD CONSTRAINT cof_anchors_transaction_fkey FOREIGN KEY (client_id, initial_transaction_id) REFERENCES sales.transactions(client_id, id);


--
-- Name: mandates mandates_currency_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.mandates
    ADD CONSTRAINT mandates_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: mandates mandates_payment_method_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.mandates
    ADD CONSTRAINT mandates_payment_method_fkey FOREIGN KEY (client_id, payment_method_id) REFERENCES crm.payment_methods(client_id, id);


--
-- Name: mandates mandates_provider_account_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.mandates
    ADD CONSTRAINT mandates_provider_account_fkey FOREIGN KEY (client_id, provider_account_id) REFERENCES merchant.provider_accounts(client_id, id);


--
-- Name: mandates mandates_subscription_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.mandates
    ADD CONSTRAINT mandates_subscription_fkey FOREIGN KEY (client_id, subscription_id) REFERENCES sales.subscriptions(client_id, id) DEFERRABLE INITIALLY DEFERRED;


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
-- Name: order_items order_items_subscription_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.order_items
    ADD CONSTRAINT order_items_subscription_fkey FOREIGN KEY (client_id, subscription_id) REFERENCES sales.subscriptions(client_id, id);


--
-- Name: orders orders_affiliate_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates(client_id, id);


--
-- Name: orders orders_affiliate_sub_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_affiliate_sub_fkey FOREIGN KEY (client_id, affiliate_sub_id) REFERENCES crm.affiliate_subs(client_id, id);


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
-- Name: orders orders_created_by_user_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_created_by_user_fkey FOREIGN KEY (client_id, created_by_user_id) REFERENCES access.users(client_id, id);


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
-- Name: orders orders_prospect_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_prospect_fkey FOREIGN KEY (client_id, prospect_id) REFERENCES crm.prospects(client_id, id);


--
-- Name: orders orders_shipping_address_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_shipping_address_fkey FOREIGN KEY (client_id, shipping_address_id) REFERENCES crm.addresses(client_id, id);


--
-- Name: orders orders_site_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites(client_id, id);


--
-- Name: orders orders_source_account_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_source_account_fkey FOREIGN KEY (client_id, source_account_id) REFERENCES access.source_accounts(client_id, id);


--
-- Name: orders orders_subscription_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.orders
    ADD CONSTRAINT orders_subscription_fkey FOREIGN KEY (client_id, subscription_id) REFERENCES sales.subscriptions(client_id, id);


--
-- Name: retry_schedules retry_schedules_order_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.retry_schedules
    ADD CONSTRAINT retry_schedules_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders(client_id, id);


--
-- Name: retry_schedules retry_schedules_reason_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.retry_schedules
    ADD CONSTRAINT retry_schedules_reason_fkey FOREIGN KEY (reason_code_id) REFERENCES ref.reason_codes(id);


--
-- Name: retry_schedules retry_schedules_result_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.retry_schedules
    ADD CONSTRAINT retry_schedules_result_fkey FOREIGN KEY (client_id, result_transaction_id) REFERENCES sales.transactions(client_id, id);


--
-- Name: retry_schedules retry_schedules_root_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.retry_schedules
    ADD CONSTRAINT retry_schedules_root_fkey FOREIGN KEY (client_id, root_transaction_id) REFERENCES sales.transactions(client_id, id);


--
-- Name: subscriptions subscriptions_campaign_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns(client_id, id);


--
-- Name: subscriptions subscriptions_cancel_reason_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_cancel_reason_fkey FOREIGN KEY (cancel_reason_code_id) REFERENCES ref.reason_codes(id);


--
-- Name: subscriptions subscriptions_currency_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies(code);


--
-- Name: subscriptions subscriptions_customer_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers(client_id, id);


--
-- Name: subscriptions subscriptions_last_mid_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_last_mid_fkey FOREIGN KEY (client_id, last_mid_id) REFERENCES merchant.mids(client_id, id);


--
-- Name: subscriptions subscriptions_mandate_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_mandate_fkey FOREIGN KEY (client_id, mandate_id) REFERENCES sales.mandates(client_id, id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: subscriptions subscriptions_offer_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_offer_fkey FOREIGN KEY (client_id, offer_id) REFERENCES catalog.offers(client_id, id);


--
-- Name: subscriptions subscriptions_origin_item_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_origin_item_fkey FOREIGN KEY (client_id, origin_order_item_id) REFERENCES sales.order_items(client_id, id);


--
-- Name: subscriptions subscriptions_origin_order_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_origin_order_fkey FOREIGN KEY (client_id, origin_order_id) REFERENCES sales.orders(client_id, id);


--
-- Name: subscriptions subscriptions_pause_reason_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_pause_reason_fkey FOREIGN KEY (pause_reason_code_id) REFERENCES ref.reason_codes(id);


--
-- Name: subscriptions subscriptions_payment_method_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_payment_method_fkey FOREIGN KEY (client_id, payment_method_id) REFERENCES crm.payment_methods(client_id, id);


--
-- Name: subscriptions subscriptions_site_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites(client_id, id);


--
-- Name: subscriptions subscriptions_source_account_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.subscriptions
    ADD CONSTRAINT subscriptions_source_account_fkey FOREIGN KEY (client_id, source_account_id) REFERENCES access.source_accounts(client_id, id);


--
-- Name: transactions transactions_actor_user_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_actor_user_fkey FOREIGN KEY (client_id, actor_user_id) REFERENCES access.users(client_id, id);


--
-- Name: transactions transactions_cof_anchor_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_cof_anchor_fkey FOREIGN KEY (client_id, cof_anchor_id) REFERENCES sales.payment_method_cof_anchors(client_id, id);


--
-- Name: transactions transactions_corrects_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_corrects_fkey FOREIGN KEY (client_id, corrects_transaction_id) REFERENCES sales.transactions(client_id, id);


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
-- Name: transactions transactions_mandate_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_mandate_fkey FOREIGN KEY (client_id, mandate_id) REFERENCES sales.mandates(client_id, id);


--
-- Name: transactions transactions_method_type_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_method_type_fkey FOREIGN KEY (method_type, method_family) REFERENCES ref.payment_method_types(code, family);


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
-- Name: transactions transactions_retry_schedule_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_retry_schedule_fkey FOREIGN KEY (client_id, retry_schedule_id) REFERENCES sales.retry_schedules(client_id, id);


--
-- Name: transactions transactions_root_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_root_fkey FOREIGN KEY (client_id, root_transaction_id) REFERENCES sales.transactions(client_id, id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: transactions transactions_source_account_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_source_account_fkey FOREIGN KEY (client_id, source_account_id) REFERENCES access.source_accounts(client_id, id);


--
-- Name: transactions transactions_subscription_fkey; Type: FK CONSTRAINT; Schema: sales; Owner: -
--

ALTER TABLE ONLY sales.transactions
    ADD CONSTRAINT transactions_subscription_fkey FOREIGN KEY (client_id, subscription_id) REFERENCES sales.subscriptions(client_id, id);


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
-- Name: source_accounts client_isolation; Type: POLICY; Schema: access; Owner: -
--

CREATE POLICY client_isolation ON access.source_accounts USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: user_invites client_isolation; Type: POLICY; Schema: access; Owner: -
--

CREATE POLICY client_isolation ON access.user_invites USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: user_mfa_methods client_isolation; Type: POLICY; Schema: access; Owner: -
--

CREATE POLICY client_isolation ON access.user_mfa_methods USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: user_sessions client_isolation; Type: POLICY; Schema: access; Owner: -
--

CREATE POLICY client_isolation ON access.user_sessions USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: users client_isolation; Type: POLICY; Schema: access; Owner: -
--

CREATE POLICY client_isolation ON access.users USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: clients; Type: ROW SECURITY; Schema: access; Owner: -
--

ALTER TABLE access.clients ENABLE ROW LEVEL SECURITY;

--
-- Name: source_accounts; Type: ROW SECURITY; Schema: access; Owner: -
--

ALTER TABLE access.source_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: user_invites; Type: ROW SECURITY; Schema: access; Owner: -
--

ALTER TABLE access.user_invites ENABLE ROW LEVEL SECURITY;

--
-- Name: user_mfa_methods; Type: ROW SECURITY; Schema: access; Owner: -
--

ALTER TABLE access.user_mfa_methods ENABLE ROW LEVEL SECURITY;

--
-- Name: user_sessions; Type: ROW SECURITY; Schema: access; Owner: -
--

ALTER TABLE access.user_sessions ENABLE ROW LEVEL SECURITY;

--
-- Name: users; Type: ROW SECURITY; Schema: access; Owner: -
--

ALTER TABLE access.users ENABLE ROW LEVEL SECURITY;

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
-- Name: site_domains client_isolation; Type: POLICY; Schema: catalog; Owner: -
--

CREATE POLICY client_isolation ON catalog.site_domains USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: site_mids client_isolation; Type: POLICY; Schema: catalog; Owner: -
--

CREATE POLICY client_isolation ON catalog.site_mids USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: sites client_isolation; Type: POLICY; Schema: catalog; Owner: -
--

CREATE POLICY client_isolation ON catalog.sites USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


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
-- Name: site_domains; Type: ROW SECURITY; Schema: catalog; Owner: -
--

ALTER TABLE catalog.site_domains ENABLE ROW LEVEL SECURITY;

--
-- Name: site_mids; Type: ROW SECURITY; Schema: catalog; Owner: -
--

ALTER TABLE catalog.site_mids ENABLE ROW LEVEL SECURITY;

--
-- Name: sites; Type: ROW SECURITY; Schema: catalog; Owner: -
--

ALTER TABLE catalog.sites ENABLE ROW LEVEL SECURITY;

--
-- Name: addresses; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.addresses ENABLE ROW LEVEL SECURITY;

--
-- Name: affiliate_sites; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.affiliate_sites ENABLE ROW LEVEL SECURITY;

--
-- Name: affiliate_subs; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.affiliate_subs ENABLE ROW LEVEL SECURITY;

--
-- Name: affiliates; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.affiliates ENABLE ROW LEVEL SECURITY;

--
-- Name: blocklist_entries; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.blocklist_entries ENABLE ROW LEVEL SECURITY;

--
-- Name: addresses client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.addresses USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: affiliate_sites client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.affiliate_sites USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: affiliate_subs client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.affiliate_subs USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: affiliates client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.affiliates USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: blocklist_entries client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.blocklist_entries USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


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
-- Name: postback_configs client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.postback_configs USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: prospects client_isolation; Type: POLICY; Schema: crm; Owner: -
--

CREATE POLICY client_isolation ON crm.prospects USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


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
-- Name: postback_configs; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.postback_configs ENABLE ROW LEVEL SECURITY;

--
-- Name: prospects; Type: ROW SECURITY; Schema: crm; Owner: -
--

ALTER TABLE crm.prospects ENABLE ROW LEVEL SECURITY;

--
-- Name: alerts; Type: ROW SECURITY; Schema: disputes; Owner: -
--

ALTER TABLE disputes.alerts ENABLE ROW LEVEL SECURITY;

--
-- Name: alerts client_isolation; Type: POLICY; Schema: disputes; Owner: -
--

CREATE POLICY client_isolation ON disputes.alerts USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: dispute_updates client_isolation; Type: POLICY; Schema: disputes; Owner: -
--

CREATE POLICY client_isolation ON disputes.dispute_updates USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: disputes client_isolation; Type: POLICY; Schema: disputes; Owner: -
--

CREATE POLICY client_isolation ON disputes.disputes USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: dispute_updates; Type: ROW SECURITY; Schema: disputes; Owner: -
--

ALTER TABLE disputes.dispute_updates ENABLE ROW LEVEL SECURITY;

--
-- Name: disputes; Type: ROW SECURITY; Schema: disputes; Owner: -
--

ALTER TABLE disputes.disputes ENABLE ROW LEVEL SECURITY;

--
-- Name: bank_accounts; Type: ROW SECURITY; Schema: merchant; Owner: -
--

ALTER TABLE merchant.bank_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: bank_accounts client_isolation; Type: POLICY; Schema: merchant; Owner: -
--

CREATE POLICY client_isolation ON merchant.bank_accounts USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: mid_external_ids client_isolation; Type: POLICY; Schema: merchant; Owner: -
--

CREATE POLICY client_isolation ON merchant.mid_external_ids USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: mid_funding_terms client_isolation; Type: POLICY; Schema: merchant; Owner: -
--

CREATE POLICY client_isolation ON merchant.mid_funding_terms USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: mids client_isolation; Type: POLICY; Schema: merchant; Owner: -
--

CREATE POLICY client_isolation ON merchant.mids USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: processor_accounts client_isolation; Type: POLICY; Schema: merchant; Owner: -
--

CREATE POLICY client_isolation ON merchant.processor_accounts USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: provider_accounts client_isolation; Type: POLICY; Schema: merchant; Owner: -
--

CREATE POLICY client_isolation ON merchant.provider_accounts USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: mid_external_ids; Type: ROW SECURITY; Schema: merchant; Owner: -
--

ALTER TABLE merchant.mid_external_ids ENABLE ROW LEVEL SECURITY;

--
-- Name: mid_funding_terms; Type: ROW SECURITY; Schema: merchant; Owner: -
--

ALTER TABLE merchant.mid_funding_terms ENABLE ROW LEVEL SECURITY;

--
-- Name: mids; Type: ROW SECURITY; Schema: merchant; Owner: -
--

ALTER TABLE merchant.mids ENABLE ROW LEVEL SECURITY;

--
-- Name: processor_accounts; Type: ROW SECURITY; Schema: merchant; Owner: -
--

ALTER TABLE merchant.processor_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: provider_accounts; Type: ROW SECURITY; Schema: merchant; Owner: -
--

ALTER TABLE merchant.provider_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: api_requests; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.api_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: blocklist_hits; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.blocklist_hits ENABLE ROW LEVEL SECURITY;

--
-- Name: api_requests client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.api_requests USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK (((client_id IS NULL) OR (client_id = ( SELECT platform.current_client_id() AS current_client_id))));


--
-- Name: blocklist_hits client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.blocklist_hits USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: event_consumers client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.event_consumers USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: events client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.events USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: external_refs client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.external_refs USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: idempotency_keys client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.idempotency_keys USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: identity_links client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.identity_links USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: import_batches client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.import_batches USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: import_mappings client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.import_mappings USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: import_records client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.import_records USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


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
-- Name: postback_attempts client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.postback_attempts USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: postback_jobs client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.postback_jobs USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: signals client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.signals USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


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
-- Name: workflow_runs client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.workflow_runs USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: workflow_steps client_isolation; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY client_isolation ON platform.workflow_steps USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: event_consumers; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.event_consumers ENABLE ROW LEVEL SECURITY;

--
-- Name: events; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.events ENABLE ROW LEVEL SECURITY;

--
-- Name: external_refs; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.external_refs ENABLE ROW LEVEL SECURITY;

--
-- Name: idempotency_keys; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.idempotency_keys ENABLE ROW LEVEL SECURITY;

--
-- Name: identity_links; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.identity_links ENABLE ROW LEVEL SECURITY;

--
-- Name: import_batches; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.import_batches ENABLE ROW LEVEL SECURITY;

--
-- Name: import_mappings; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.import_mappings ENABLE ROW LEVEL SECURITY;

--
-- Name: import_records; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.import_records ENABLE ROW LEVEL SECURITY;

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
-- Name: postback_attempts; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.postback_attempts ENABLE ROW LEVEL SECURITY;

--
-- Name: postback_jobs; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.postback_jobs ENABLE ROW LEVEL SECURITY;

--
-- Name: signal_keys read_global_or_own; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY read_global_or_own ON platform.signal_keys FOR SELECT USING (((client_id IS NULL) OR (client_id = ( SELECT platform.current_client_id() AS current_client_id))));


--
-- Name: signal_keys; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.signal_keys ENABLE ROW LEVEL SECURITY;

--
-- Name: signals; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.signals ENABLE ROW LEVEL SECURITY;

--
-- Name: inbound_messages unclaimed_read; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY unclaimed_read ON platform.inbound_messages FOR SELECT TO crm_ops_readonly USING ((client_id IS NULL));


--
-- Name: signal_keys update_own; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY update_own ON platform.signal_keys FOR UPDATE USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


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
-- Name: workflow_runs; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.workflow_runs ENABLE ROW LEVEL SECURITY;

--
-- Name: workflow_steps; Type: ROW SECURITY; Schema: platform; Owner: -
--

ALTER TABLE platform.workflow_steps ENABLE ROW LEVEL SECURITY;

--
-- Name: signal_keys write_own; Type: POLICY; Schema: platform; Owner: -
--

CREATE POLICY write_own ON platform.signal_keys FOR INSERT WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: provider_record_actions client_isolation; Type: POLICY; Schema: provider; Owner: -
--

CREATE POLICY client_isolation ON provider.provider_record_actions USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: provider_records client_isolation; Type: POLICY; Schema: provider; Owner: -
--

CREATE POLICY client_isolation ON provider.provider_records USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: settlement_batches client_isolation; Type: POLICY; Schema: provider; Owner: -
--

CREATE POLICY client_isolation ON provider.settlement_batches USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: sync_cursors client_isolation; Type: POLICY; Schema: provider; Owner: -
--

CREATE POLICY client_isolation ON provider.sync_cursors USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: provider_record_actions; Type: ROW SECURITY; Schema: provider; Owner: -
--

ALTER TABLE provider.provider_record_actions ENABLE ROW LEVEL SECURITY;

--
-- Name: provider_records; Type: ROW SECURITY; Schema: provider; Owner: -
--

ALTER TABLE provider.provider_records ENABLE ROW LEVEL SECURITY;

--
-- Name: settlement_batches; Type: ROW SECURITY; Schema: provider; Owner: -
--

ALTER TABLE provider.settlement_batches ENABLE ROW LEVEL SECURITY;

--
-- Name: sync_cursors; Type: ROW SECURITY; Schema: provider; Owner: -
--

ALTER TABLE provider.sync_cursors ENABLE ROW LEVEL SECURITY;

--
-- Name: reason_codes client_isolation; Type: POLICY; Schema: ref; Owner: -
--

CREATE POLICY client_isolation ON ref.reason_codes USING (((client_id IS NULL) OR (client_id = ( SELECT platform.current_client_id() AS current_client_id)))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: reason_codes; Type: ROW SECURITY; Schema: ref; Owner: -
--

ALTER TABLE ref.reason_codes ENABLE ROW LEVEL SECURITY;

--
-- Name: mandates client_isolation; Type: POLICY; Schema: sales; Owner: -
--

CREATE POLICY client_isolation ON sales.mandates USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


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
-- Name: payment_method_cof_anchors client_isolation; Type: POLICY; Schema: sales; Owner: -
--

CREATE POLICY client_isolation ON sales.payment_method_cof_anchors USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: retry_schedules client_isolation; Type: POLICY; Schema: sales; Owner: -
--

CREATE POLICY client_isolation ON sales.retry_schedules USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: subscriptions client_isolation; Type: POLICY; Schema: sales; Owner: -
--

CREATE POLICY client_isolation ON sales.subscriptions USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: transactions client_isolation; Type: POLICY; Schema: sales; Owner: -
--

CREATE POLICY client_isolation ON sales.transactions USING ((client_id = ( SELECT platform.current_client_id() AS current_client_id))) WITH CHECK ((client_id = ( SELECT platform.current_client_id() AS current_client_id)));


--
-- Name: mandates; Type: ROW SECURITY; Schema: sales; Owner: -
--

ALTER TABLE sales.mandates ENABLE ROW LEVEL SECURITY;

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
-- Name: payment_method_cof_anchors; Type: ROW SECURITY; Schema: sales; Owner: -
--

ALTER TABLE sales.payment_method_cof_anchors ENABLE ROW LEVEL SECURITY;

--
-- Name: retry_schedules; Type: ROW SECURITY; Schema: sales; Owner: -
--

ALTER TABLE sales.retry_schedules ENABLE ROW LEVEL SECURITY;

--
-- Name: subscriptions; Type: ROW SECURITY; Schema: sales; Owner: -
--

ALTER TABLE sales.subscriptions ENABLE ROW LEVEL SECURITY;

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
    ('20261211110300'),
    ('20261212090000'),
    ('20261212090100'),
    ('20261212090200'),
    ('20261212090300'),
    ('20261212090400'),
    ('20261212090500'),
    ('20261212090600'),
    ('20261213090000'),
    ('20261214090000'),
    ('20261215090000'),
    ('20261216090000'),
    ('20261217090000'),
    ('20261218090000'),
    ('20261219090000');
