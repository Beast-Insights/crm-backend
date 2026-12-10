-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- SCHEMA-SPEC §5 + v4: customers (unique email), addresses, payment methods, vault tokens.
-- Card fields come from the VGS card API; the CVV is never stored (only when its alias expires).

CREATE TABLE crm.customers (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  customer_no text NOT NULL,
  email text NOT NULL,
  phone text,
  phone_raw text,
  first_name text,
  last_name text,
  status text NOT NULL DEFAULT 'active',
  blocked_at timestamptz,
  block_reason_code_id uuid,
  merged_into_customer_id uuid,
  origin text NOT NULL DEFAULT 'native',
  extras jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT customers_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT customers_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT customers_client_id_customer_no_key UNIQUE (client_id, customer_no),
  CONSTRAINT customers_status_check CHECK (status IN ('active', 'blocked', 'inactive')),
  CONSTRAINT customers_origin_check CHECK (origin IN ('native', 'imported')),
  CONSTRAINT customers_email_check CHECK (email LIKE '%_@_%')
);
-- v4: same email = same customer, even when two orders arrive together
CREATE UNIQUE INDEX customers_client_id_email_key ON crm.customers (client_id, lower(email))
  WHERE merged_into_customer_id IS NULL AND deactivated_at IS NULL;
CREATE INDEX customers_client_id_phone_idx ON crm.customers (client_id, phone);
CREATE INDEX customers_client_id_last_name_idx ON crm.customers (client_id, lower(last_name));
CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.customers
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('crm.customers');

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
  is_default boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deactivated_at timestamptz,
  CONSTRAINT addresses_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT addresses_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers (client_id, id),
  CONSTRAINT addresses_country_code_fkey FOREIGN KEY (country_code) REFERENCES ref.countries (code),
  CONSTRAINT addresses_address_type_check CHECK (address_type IN ('billing', 'shipping'))
);
CREATE INDEX addresses_client_id_customer_id_idx ON crm.addresses (client_id, customer_id);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.addresses
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('crm.addresses');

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
  exp_month int,
  exp_year int,
  par text,
  issuer_name text,
  issuer_country text,
  details jsonb NOT NULL DEFAULT '{}',
  billing_address_id uuid,
  status text NOT NULL DEFAULT 'active',
  replaced_by_payment_method_id uuid,
  cof_status text NOT NULL DEFAULT 'none',
  -- when the vault drops the CVV alias; the CVV itself is never stored
  cvv_expires_at timestamptz,
  is_account_updater_enrolled boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT payment_methods_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT payment_methods_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers (client_id, id),
  CONSTRAINT payment_methods_billing_address_fkey FOREIGN KEY (client_id, billing_address_id)
    REFERENCES crm.addresses (client_id, id),
  -- cards only for now (ref.payment_method_types comes with the next method)
  CONSTRAINT payment_methods_method_check CHECK (method_type = 'card' AND method_family = 'card'),
  CONSTRAINT payment_methods_card_fields_check CHECK (
    method_family <> 'card'
    OR (bin IS NOT NULL AND last4 IS NOT NULL AND brand IS NOT NULL AND exp_month IS NOT NULL AND exp_year IS NOT NULL)),
  CONSTRAINT payment_methods_bin_check CHECK (bin ~ '^[0-9]{6,8}$'),
  CONSTRAINT payment_methods_last4_check CHECK (last4 ~ '^[0-9]{4}$'),
  CONSTRAINT payment_methods_exp_month_check CHECK (exp_month BETWEEN 1 AND 12),
  CONSTRAINT payment_methods_exp_year_check CHECK (exp_year BETWEEN 2000 AND 2100),
  CONSTRAINT payment_methods_fingerprint_check CHECK ((fingerprint IS NULL) = (fingerprint_scope IS NULL)),
  CONSTRAINT payment_methods_status_check CHECK (status IN ('active', 'expired', 'replaced', 'closed', 'revoked', 'inactive')),
  CONSTRAINT payment_methods_cof_status_check CHECK (cof_status IN ('none', 'established', 'invalid'))
);
CREATE INDEX payment_methods_client_id_customer_id_idx ON crm.payment_methods (client_id, customer_id);
CREATE INDEX payment_methods_client_id_last4_idx ON crm.payment_methods (client_id, last4);
CREATE INDEX payment_methods_fingerprint_idx ON crm.payment_methods (client_id, fingerprint_scope, fingerprint);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.payment_methods
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('crm.payment_methods');

CREATE TABLE crm.payment_method_tokens (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  payment_method_id uuid NOT NULL,
  token_kind text NOT NULL,
  provider_code text NOT NULL,
  provider_account_id uuid,
  -- the card alias (tok_…): not card data, and it lets us charge again
  token text NOT NULL,
  token_scope text,
  status text NOT NULL DEFAULT 'active',
  expires_at timestamptz,
  revoked_at timestamptz,
  last_used_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT payment_method_tokens_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT payment_method_tokens_payment_method_fkey FOREIGN KEY (client_id, payment_method_id)
    REFERENCES crm.payment_methods (client_id, id),
  CONSTRAINT payment_method_tokens_provider_code_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers (code),
  CONSTRAINT payment_method_tokens_provider_account_fkey FOREIGN KEY (client_id, provider_account_id)
    REFERENCES merchant.provider_accounts (client_id, id),
  CONSTRAINT payment_method_tokens_token_key UNIQUE NULLS NOT DISTINCT (client_id, provider_code, provider_account_id, token),
  CONSTRAINT payment_method_tokens_token_kind_check CHECK (token_kind IN (
    'vault', 'psp', 'network_token', 'billing_agreement', 'provider_customer', 'bank_mandate')),
  CONSTRAINT payment_method_tokens_token_check CHECK (token LIKE 'tok\_%'),
  CONSTRAINT payment_method_tokens_status_check CHECK (status IN ('active', 'suspended', 'revoked', 'expired'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.payment_method_tokens
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('crm.payment_method_tokens');

-- migrate:down
DROP TABLE crm.payment_method_tokens;
DROP TABLE crm.payment_methods;
DROP TABLE crm.addresses;
DROP TABLE crm.customers;
