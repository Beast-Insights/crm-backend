-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- SCHEMA-SPEC §3 and §4, thin slice: provider accounts, MIDs, products, offers, campaigns.
-- Sites, caps and funding come with M1. Every FK between client tables is (client_id, x_id).

CREATE TABLE merchant.provider_accounts (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  provider_code text NOT NULL,
  connector_type text NOT NULL,
  name text NOT NULL,
  environment text NOT NULL,
  is_legacy boolean NOT NULL DEFAULT false,
  external_account_id text,
  api_base_url text,
  -- a pointer to the secret (Key Vault name; env:NAME locally), never the secret itself
  credentials_secret_ref text,
  webhook_secret_ref text,
  timezone text,
  status text NOT NULL DEFAULT 'active',
  settings jsonb NOT NULL DEFAULT '{}',
  extras jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT provider_accounts_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT provider_accounts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT provider_accounts_provider_code_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers (code),
  CONSTRAINT provider_accounts_connector_type_check CHECK (connector_type IN (
    'payment_processor', 'authentication', 'vault', 'fraud', 'payout', 'messaging')),
  CONSTRAINT provider_accounts_environment_check CHECK (environment IN ('live', 'test')),
  CONSTRAINT provider_accounts_status_check CHECK (status IN ('active', 'inactive')),
  CONSTRAINT provider_accounts_credentials_check CHECK (is_legacy OR credentials_secret_ref IS NOT NULL)
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.provider_accounts
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('merchant.provider_accounts');

CREATE TABLE merchant.mids (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  provider_account_id uuid NOT NULL,
  mid_kind text NOT NULL DEFAULT 'acquirer_mid',
  gateway_no int NOT NULL,
  -- NMI processor_id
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
  presentment_currencies text[] NOT NULL DEFAULT '{}',
  accepted_method_types text[] NOT NULL DEFAULT '{card}',
  accepted_card_brands text[],
  status text NOT NULL DEFAULT 'active',
  opened_on date,
  closed_on date,
  close_reason text,
  extras jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT mids_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT mids_provider_account_fkey FOREIGN KEY (client_id, provider_account_id)
    REFERENCES merchant.provider_accounts (client_id, id),
  CONSTRAINT mids_settlement_currency_fkey FOREIGN KEY (settlement_currency) REFERENCES ref.currencies (code),
  CONSTRAINT mids_client_id_gateway_no_key UNIQUE (client_id, gateway_no),
  CONSTRAINT mids_client_id_provider_account_id_external_ref_key UNIQUE (client_id, provider_account_id, external_ref),
  CONSTRAINT mids_mid_kind_check CHECK (mid_kind IN (
    'acquirer_mid', 'psp_merchant_account', 'wallet_payee', 'bnpl_merchant', 'bank_creditor', 'crypto_merchant')),
  CONSTRAINT mids_mcc_check CHECK (mcc ~ '^[0-9]{4}$'),
  CONSTRAINT mids_status_check CHECK (status IN ('active', 'inactive', 'closed'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON merchant.mids
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('merchant.mids');

CREATE TABLE catalog.products (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  product_no int NOT NULL,
  sku text NOT NULL,
  name text NOT NULL,
  default_price_amount bigint NOT NULL,
  currency text NOT NULL,
  is_shippable boolean NOT NULL DEFAULT true,
  status text NOT NULL DEFAULT 'active',
  extras jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT products_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT products_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT products_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT products_client_id_product_no_key UNIQUE (client_id, product_no),
  CONSTRAINT products_client_id_sku_key UNIQUE (client_id, sku),
  CONSTRAINT products_default_price_amount_check CHECK (default_price_amount >= 0),
  CONSTRAINT products_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.products
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('catalog.products');

CREATE TABLE catalog.offers (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  name text NOT NULL,
  offer_kind text NOT NULL,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT offers_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT offers_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT offers_offer_kind_check CHECK (offer_kind IN ('one_time', 'trial_then_recurring', 'recurring', 'prepaid')),
  CONSTRAINT offers_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.offers
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('catalog.offers');

CREATE TABLE catalog.offer_cycles (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  offer_id uuid NOT NULL,
  cycle_no int NOT NULL,
  product_id uuid NOT NULL,
  price_amount bigint NOT NULL,
  currency text NOT NULL,
  days_to_next int,
  is_repeating boolean NOT NULL DEFAULT false,
  is_trial boolean NOT NULL DEFAULT false,
  is_shippable boolean NOT NULL DEFAULT true,
  shipment_count int NOT NULL DEFAULT 1,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT offer_cycles_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT offer_cycles_offer_fkey FOREIGN KEY (client_id, offer_id) REFERENCES catalog.offers (client_id, id),
  CONSTRAINT offer_cycles_product_fkey FOREIGN KEY (client_id, product_id) REFERENCES catalog.products (client_id, id),
  CONSTRAINT offer_cycles_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT offer_cycles_client_id_offer_id_cycle_no_key UNIQUE (client_id, offer_id, cycle_no),
  CONSTRAINT offer_cycles_price_amount_check CHECK (price_amount >= 0),
  CONSTRAINT offer_cycles_days_to_next_check CHECK (days_to_next > 0)
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.offer_cycles
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('catalog.offer_cycles');

CREATE TABLE catalog.campaigns (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  campaign_no int NOT NULL,
  name text NOT NULL,
  currency text NOT NULL,
  traffic_tag text,
  status text NOT NULL DEFAULT 'active',
  extras jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT campaigns_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT campaigns_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT campaigns_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT campaigns_client_id_campaign_no_key UNIQUE (client_id, campaign_no),
  CONSTRAINT campaigns_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.campaigns
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('catalog.campaigns');

CREATE TABLE catalog.campaign_offers (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  campaign_id uuid NOT NULL,
  offer_id uuid NOT NULL,
  role text NOT NULL,
  position int NOT NULL,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT campaign_offers_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT campaign_offers_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns (client_id, id),
  CONSTRAINT campaign_offers_offer_fkey FOREIGN KEY (client_id, offer_id) REFERENCES catalog.offers (client_id, id),
  CONSTRAINT campaign_offers_client_id_campaign_id_position_key UNIQUE (client_id, campaign_id, position),
  CONSTRAINT campaign_offers_role_check CHECK (role IN ('main', 'upsell')),
  CONSTRAINT campaign_offers_position_check CHECK ((role = 'main') = (position = 0)),
  CONSTRAINT campaign_offers_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.campaign_offers
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('catalog.campaign_offers');

-- Which MIDs a campaign may charge on. In live, Beast routing picks among them; the sandbox
-- uses them in gateway_no order (routing is never called from the sandbox).
CREATE TABLE catalog.campaign_mids (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  campaign_id uuid NOT NULL,
  mid_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT campaign_mids_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT campaign_mids_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns (client_id, id),
  CONSTRAINT campaign_mids_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT campaign_mids_client_id_campaign_id_mid_id_key UNIQUE (client_id, campaign_id, mid_id),
  CONSTRAINT campaign_mids_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON catalog.campaign_mids
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('catalog.campaign_mids');

-- migrate:down
DROP TABLE catalog.campaign_mids;
DROP TABLE catalog.campaign_offers;
DROP TABLE catalog.campaigns;
DROP TABLE catalog.offer_cycles;
DROP TABLE catalog.offers;
DROP TABLE catalog.products;
DROP TABLE merchant.mids;
DROP TABLE merchant.provider_accounts;
