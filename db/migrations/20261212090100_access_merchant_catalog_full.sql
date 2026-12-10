-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- squawk-ignore-file constraint-missing-not-valid, adding-foreign-key-constraint, ban-drop-constraint
-- (Before launch: the tables altered here hold no live traffic, so adding a validated
-- constraint in one step locks nothing anyone waits on. After launch, use NOT VALID +
-- VALIDATE in separate migrations.)
-- SCHEMA-SPEC §2, §3, §4: team logins, outside CRM accounts, processor and bank accounts,
-- MID funding terms, sites. Caps are not stored here: they live in the routing database
-- (SCHEMA-V4-CHANGES §5 Q3), so merchant.mid_caps is not built.
-- squawk-ignore-file prefer-bigint-over-smallint

-- ---------- access ----------

CREATE TABLE access.users (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  email text NOT NULL,
  full_name text NOT NULL,
  role text NOT NULL,
  status text NOT NULL DEFAULT 'invited',
  -- the login identity; one person working for several clients has one row per client with the same subject
  auth_subject text,
  -- the same person in Beast Insights (other database, so no FK)
  beast_user_id text,
  -- null when they only sign in through Beast
  password_hash text,
  last_login_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT users_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT users_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT users_auth_subject_key UNIQUE (client_id, auth_subject),
  CONSTRAINT users_role_check CHECK (role IN ('owner', 'admin', 'agent', 'viewer')),
  CONSTRAINT users_status_check CHECK (status IN ('invited', 'active', 'inactive'))
);
CREATE UNIQUE INDEX users_client_id_lower_email_key ON access.users (client_id, lower(email));
CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.users
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('access.users');

CREATE TABLE access.user_sessions (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  user_id uuid NOT NULL,
  token_hash text NOT NULL,
  auth_source text NOT NULL,
  mfa_verified_at timestamptz,
  ip inet,
  user_agent text,
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT user_sessions_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT user_sessions_user_fkey FOREIGN KEY (client_id, user_id) REFERENCES access.users (client_id, id),
  CONSTRAINT user_sessions_token_hash_key UNIQUE (token_hash),
  CONSTRAINT user_sessions_auth_source_check CHECK (auth_source IN ('password', 'beast_cookie'))
);
CREATE INDEX user_sessions_user_idx ON access.user_sessions (client_id, user_id);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.user_sessions
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('access.user_sessions');

CREATE TABLE access.user_mfa_methods (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  user_id uuid NOT NULL,
  method text NOT NULL,
  -- pointer to the secret store; the TOTP secret is never in this table
  secret_ref text,
  destination_masked text,
  is_default boolean NOT NULL DEFAULT false,
  verified_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deactivated_at timestamptz,
  CONSTRAINT user_mfa_methods_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT user_mfa_methods_user_fkey FOREIGN KEY (client_id, user_id) REFERENCES access.users (client_id, id),
  CONSTRAINT user_mfa_methods_method_check CHECK (method IN ('authenticator', 'sms', 'email'))
);
CREATE INDEX user_mfa_methods_user_idx ON access.user_mfa_methods (client_id, user_id);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.user_mfa_methods
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('access.user_mfa_methods');

CREATE TABLE access.user_invites (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  user_id uuid NOT NULL,
  token_hash text NOT NULL,
  expires_at timestamptz NOT NULL,
  accepted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT user_invites_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT user_invites_user_fkey FOREIGN KEY (client_id, user_id) REFERENCES access.users (client_id, id),
  CONSTRAINT user_invites_token_hash_key UNIQUE (token_hash)
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.user_invites
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('access.user_invites');

CREATE TABLE access.source_accounts (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  provider_code text NOT NULL,
  name text NOT NULL,
  external_account_ref text,
  credentials_secret_ref text,
  -- a property of the source, not the client (Checkout Champ returns New York time)
  source_timezone text NOT NULL,
  money_format text NOT NULL,
  -- which slot holds what, e.g. {"affiliate":["affid"],"sub_affiliate":["c1"],"click_id":"click_id"}
  attribution_map jsonb NOT NULL DEFAULT '{}',
  mode text NOT NULL,
  -- false while that CRM's own ETL still feeds Beast (imported rows would count twice)
  is_fed_to_beast boolean NOT NULL DEFAULT false,
  status text NOT NULL DEFAULT 'active',
  last_synced_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT source_accounts_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT source_accounts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT source_accounts_provider_code_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers (code),
  CONSTRAINT source_accounts_money_format_check CHECK (money_format IN ('decimal_string', 'minor_units')),
  CONSTRAINT source_accounts_mode_check CHECK (mode IN ('historical', 'live_sync', 'cutover_parallel')),
  CONSTRAINT source_accounts_status_check CHECK (status IN ('active', 'paused', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON access.source_accounts
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('access.source_accounts');

-- partner keys: affiliate networks and agencies acting for the client (docs/API-DESIGN.md §1)
ALTER TABLE access.api_keys DROP CONSTRAINT api_keys_kind_check;
ALTER TABLE access.api_keys ADD CONSTRAINT api_keys_kind_check
  CHECK (kind IN ('client', 'partner', 'provider', 'internal'));
ALTER TABLE access.api_keys ADD COLUMN provider_code text;
ALTER TABLE access.api_keys ADD CONSTRAINT api_keys_provider_code_fkey
  FOREIGN KEY (provider_code) REFERENCES ref.providers (code);

-- ---------- merchant ----------

ALTER TABLE merchant.provider_accounts
  -- random token in the webhook URL: finds the account (and client) before any RLS context exists
  ADD COLUMN webhook_token text,
  ADD COLUMN enabled_method_types text[] NOT NULL DEFAULT '{card}',
  ADD COLUMN adapter_version text;
-- squawk-ignore require-concurrent-index-creation
CREATE UNIQUE INDEX provider_accounts_webhook_token_key ON merchant.provider_accounts (webhook_token)
  WHERE webhook_token IS NOT NULL;

ALTER TABLE merchant.mids
  ADD COLUMN portal_access_status text,
  ADD COLUMN portal_access_checked_at timestamptz;
ALTER TABLE merchant.mids ADD CONSTRAINT mids_portal_access_status_check
  CHECK (portal_access_status IN ('valid', 'invalid', 'unknown'));

CREATE TABLE merchant.processor_accounts (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  provider_code text NOT NULL,
  name text NOT NULL,
  external_account_ref text,
  ingest_method text NOT NULL,
  credentials_secret_ref text,
  portal_timezone text,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT processor_accounts_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT processor_accounts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT processor_accounts_provider_code_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers (code),
  CONSTRAINT processor_accounts_ingest_method_check CHECK (ingest_method IN (
    'api', 'sftp', 'portal_export', 'email', 'manual_upload')),
  CONSTRAINT processor_accounts_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.processor_accounts
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('merchant.processor_accounts');

CREATE TABLE merchant.bank_accounts (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  bank_name text NOT NULL,
  -- never the full account number
  account_last4 text NOT NULL,
  currency text NOT NULL,
  -- aggregator or bank; null = statement upload
  feed_provider_code text,
  feed_secret_ref text,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT bank_accounts_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT bank_accounts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT bank_accounts_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT bank_accounts_feed_provider_fkey FOREIGN KEY (feed_provider_code) REFERENCES ref.providers (code),
  CONSTRAINT bank_accounts_last4_check CHECK (account_last4 ~ '^[0-9]{4}$'),
  CONSTRAINT bank_accounts_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.bank_accounts
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('merchant.bank_accounts');

-- Effective-dated: without it we can't tell "on the way" from "missing"
CREATE TABLE merchant.mid_funding_terms (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  mid_id uuid NOT NULL,
  processor_account_id uuid NOT NULL,
  bank_account_id uuid NOT NULL,
  funding_delay_days smallint NOT NULL,
  business_day_calendar text NOT NULL DEFAULT 'us_ach',
  grace_days smallint NOT NULL DEFAULT 2,
  fee_settlement text NOT NULL,
  reserve_type text NOT NULL DEFAULT 'none',
  -- 1000 = 10%
  reserve_rate_bps int,
  reserve_hold_days smallint,
  reserve_cap_amount bigint,
  currency text NOT NULL,
  tolerance_amount bigint NOT NULL DEFAULT 0,
  effective_on date NOT NULL,
  ended_on date,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  CONSTRAINT mid_funding_terms_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT mid_funding_terms_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT mid_funding_terms_processor_fkey FOREIGN KEY (client_id, processor_account_id)
    REFERENCES merchant.processor_accounts (client_id, id),
  CONSTRAINT mid_funding_terms_bank_fkey FOREIGN KEY (client_id, bank_account_id)
    REFERENCES merchant.bank_accounts (client_id, id),
  CONSTRAINT mid_funding_terms_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT mid_funding_terms_mid_effective_key UNIQUE (client_id, mid_id, effective_on),
  CONSTRAINT mid_funding_terms_fee_settlement_check CHECK (fee_settlement IN ('daily_net', 'monthly_debit', 'mixed')),
  CONSTRAINT mid_funding_terms_reserve_type_check CHECK (reserve_type IN ('none', 'rolling', 'fixed', 'capped', 'upfront')),
  CONSTRAINT mid_funding_terms_days_check CHECK (funding_delay_days >= 0 AND grace_days >= 0),
  CONSTRAINT mid_funding_terms_dates_check CHECK (ended_on IS NULL OR ended_on > effective_on)
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.mid_funding_terms
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('merchant.mid_funding_terms');

-- Date ranges of one MID's terms may not overlap. A trigger, because an exclusion
-- constraint needs btree_gist, a server-wide extension on the shared Beast server.
CREATE FUNCTION merchant.check_funding_terms_overlap() RETURNS trigger
  LANGUAGE plpgsql AS $$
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
CREATE TRIGGER check_overlap BEFORE INSERT OR UPDATE ON merchant.mid_funding_terms
  FOR EACH ROW EXECUTE FUNCTION merchant.check_funding_terms_overlap();

-- The identifiers processor and bank data use for a MID
CREATE TABLE merchant.mid_external_ids (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  mid_id uuid NOT NULL,
  provider_code text NOT NULL,
  id_kind text NOT NULL,
  -- a regex when id_kind ends in _pattern
  value text NOT NULL,
  effective_on date NOT NULL,
  ended_on date,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT mid_external_ids_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT mid_external_ids_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT mid_external_ids_provider_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers (code),
  CONSTRAINT mid_external_ids_key UNIQUE (client_id, provider_code, id_kind, value, effective_on),
  CONSTRAINT mid_external_ids_id_kind_check CHECK (id_kind IN (
    'merchant_number', 'terminal_id', 'processor_mid', 'descriptor', 'ach_company_id', 'bank_memo_pattern'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.mid_external_ids
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('merchant.mid_external_ids');

-- ---------- catalog ----------

ALTER TABLE catalog.products
  ADD COLUMN fulfillment_sku text,
  ADD COLUMN weight_grams int;

-- A storefront: domains, brand, support contacts. A new white-label domain is one cheap row.
CREATE TABLE catalog.sites (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  -- integer for Beast; can be set to the legacy Sticky campaign id during cutover
  site_no int NOT NULL,
  name text NOT NULL,
  brand_name text,
  default_campaign_id uuid NOT NULL,
  -- routing scope tag; wins over the campaign's
  traffic_tag text,
  support_email text,
  support_phone text,
  terms_url text,
  cancel_url text,
  -- the affiliate network's offer id (Everflow); not a catalog.offers row
  network_offer_ref text,
  status text NOT NULL DEFAULT 'active',
  extras jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT sites_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT sites_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT sites_default_campaign_fkey FOREIGN KEY (client_id, default_campaign_id)
    REFERENCES catalog.campaigns (client_id, id),
  CONSTRAINT sites_site_no_key UNIQUE (client_id, site_no),
  CONSTRAINT sites_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.sites
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('catalog.sites');

CREATE TABLE catalog.site_domains (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  site_id uuid NOT NULL,
  hostname text NOT NULL,
  is_primary boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deactivated_at timestamptz,
  CONSTRAINT site_domains_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT site_domains_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites (client_id, id),
  CONSTRAINT site_domains_hostname_key UNIQUE (client_id, hostname),
  CONSTRAINT site_domains_hostname_check CHECK (hostname = lower(hostname))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.site_domains
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('catalog.site_domains');

-- Only used if acquirers approve each MID for named websites (spec §14)
CREATE TABLE catalog.site_mids (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  site_id uuid NOT NULL,
  mid_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT site_mids_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT site_mids_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites (client_id, id),
  CONSTRAINT site_mids_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT site_mids_key UNIQUE (client_id, site_id, mid_id),
  CONSTRAINT site_mids_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.site_mids
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('catalog.site_mids');

-- migrate:down
DROP TABLE catalog.site_mids;
DROP TABLE catalog.site_domains;
DROP TABLE catalog.sites;
ALTER TABLE catalog.products DROP COLUMN weight_grams, DROP COLUMN fulfillment_sku;
DROP TABLE merchant.mid_external_ids;
DROP TABLE merchant.mid_funding_terms;
DROP FUNCTION merchant.check_funding_terms_overlap();
DROP TABLE merchant.bank_accounts;
DROP TABLE merchant.processor_accounts;
ALTER TABLE merchant.mids DROP CONSTRAINT mids_portal_access_status_check;
ALTER TABLE merchant.mids DROP COLUMN portal_access_checked_at, DROP COLUMN portal_access_status;
DROP INDEX merchant.provider_accounts_webhook_token_key;
ALTER TABLE merchant.provider_accounts
  DROP COLUMN adapter_version, DROP COLUMN enabled_method_types, DROP COLUMN webhook_token;
ALTER TABLE access.api_keys DROP CONSTRAINT api_keys_provider_code_fkey;
ALTER TABLE access.api_keys DROP COLUMN provider_code;
ALTER TABLE access.api_keys DROP CONSTRAINT api_keys_kind_check;
ALTER TABLE access.api_keys ADD CONSTRAINT api_keys_kind_check CHECK (kind IN ('client', 'provider', 'internal'));
DROP TABLE access.source_accounts;
DROP TABLE access.user_invites;
DROP TABLE access.user_mfa_methods;
DROP TABLE access.user_sessions;
DROP TABLE access.users;
