-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- squawk-ignore-file constraint-missing-not-valid, adding-foreign-key-constraint, ban-drop-constraint
-- (Before launch: the tables altered here hold no live traffic, so adding a validated
-- constraint in one step locks nothing anyone waits on. After launch, use NOT VALID +
-- VALIDATE in separate migrations.)
-- SCHEMA-SPEC §5 and §6 + SCHEMA-V4-CHANGES §3: affiliates, leads, blocklist, postback setup,
-- subscriptions, card-on-file consent, scheduled retries, and the columns orders and
-- transactions need to point at them.
-- squawk-ignore-file prefer-bigint-over-smallint

-- Like platform.check_reason_code, for tables whose reason columns have other names:
-- the trigger's arguments name the columns to check.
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

-- ---------- crm ----------

CREATE TABLE crm.affiliates (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  -- the id the checkout sends
  external_ref text NOT NULL,
  name text NOT NULL,
  status text NOT NULL DEFAULT 'active',
  cpa_amount bigint,
  currency text,
  network_code text,
  network_affiliate_ref text,
  extras jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT affiliates_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT affiliates_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT affiliates_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT affiliates_network_fkey FOREIGN KEY (network_code) REFERENCES ref.providers (code),
  CONSTRAINT affiliates_external_ref_key UNIQUE (client_id, external_ref),
  CONSTRAINT affiliates_status_check CHECK (status IN ('active', 'paused', 'inactive')),
  CONSTRAINT affiliates_cpa_check CHECK (cpa_amount IS NULL OR (cpa_amount >= 0 AND currency IS NOT NULL))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.affiliates
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('crm.affiliates');

CREATE TABLE crm.affiliate_subs (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  affiliate_id uuid NOT NULL,
  sub_code text NOT NULL,
  name text,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT affiliate_subs_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT affiliate_subs_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates (client_id, id),
  CONSTRAINT affiliate_subs_sub_code_key UNIQUE (client_id, affiliate_id, sub_code),
  CONSTRAINT affiliate_subs_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.affiliate_subs
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('crm.affiliate_subs');

CREATE TABLE crm.affiliate_sites (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  affiliate_id uuid NOT NULL,
  site_id uuid NOT NULL,
  -- a white-label site for this affiliate only
  is_exclusive boolean NOT NULL DEFAULT false,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT affiliate_sites_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT affiliate_sites_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates (client_id, id),
  CONSTRAINT affiliate_sites_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites (client_id, id),
  CONSTRAINT affiliate_sites_key UNIQUE (client_id, affiliate_id, site_id),
  CONSTRAINT affiliate_sites_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.affiliate_sites
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('crm.affiliate_sites');

-- Leads before payment. The order points at the prospect; no link back.
CREATE TABLE crm.prospects (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  campaign_id uuid NOT NULL,
  site_id uuid,
  email text,
  phone text,
  first_name text,
  last_name text,
  address jsonb NOT NULL DEFAULT '{}',
  affiliate_id uuid,
  affiliate_sub_id uuid,
  click_id text,
  sub_ids jsonb NOT NULL DEFAULT '{}',
  utm jsonb NOT NULL DEFAULT '{}',
  ip inet,
  user_agent text,
  landing_url text,
  status text NOT NULL DEFAULT 'open',
  converted_at timestamptz,
  extras jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  CONSTRAINT prospects_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT prospects_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns (client_id, id),
  CONSTRAINT prospects_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites (client_id, id),
  CONSTRAINT prospects_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates (client_id, id),
  CONSTRAINT prospects_affiliate_sub_fkey FOREIGN KEY (client_id, affiliate_sub_id) REFERENCES crm.affiliate_subs (client_id, id),
  CONSTRAINT prospects_status_check CHECK (status IN ('open', 'converted', 'abandoned')),
  CONSTRAINT prospects_converted_check CHECK ((status = 'converted') = (converted_at IS NOT NULL))
);
CREATE INDEX prospects_email_idx ON crm.prospects (client_id, lower(email));
CREATE INDEX prospects_created_idx ON crm.prospects (client_id, created_at);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.prospects
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('crm.prospects');

-- Applies to every sale type. A block found before the gateway creates no transaction:
-- the order is 'rejected'.
CREATE TABLE crm.blocklist_entries (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  match_type text NOT NULL,
  -- lower-case email, E.164 phone, bin:last4, sha256 of the normalised address
  value_normalized text,
  ip_range cidr,
  bin_from text,
  bin_to text,
  fingerprint_scope text,
  customer_id uuid,
  scope_type text NOT NULL DEFAULT 'all',
  -- campaign, product or site id (polymorphic, so no FK)
  scope_id uuid,
  applies_to text[] NOT NULL DEFAULT '{initial,upsell,straight_sale,rebill,retry}',
  action text NOT NULL DEFAULT 'block',
  is_cancel_subscriptions boolean NOT NULL DEFAULT false,
  reason_code_id uuid NOT NULL,
  source text NOT NULL,
  source_dispute_id uuid,
  source_alert_id uuid,
  source_order_id uuid,
  created_by_user_id uuid,
  created_by_api_key_id uuid,
  deactivate_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT blocklist_entries_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT blocklist_entries_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT blocklist_entries_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers (client_id, id),
  CONSTRAINT blocklist_entries_reason_fkey FOREIGN KEY (reason_code_id) REFERENCES ref.reason_codes (id),
  CONSTRAINT blocklist_entries_match_type_check CHECK (match_type IN (
    'email', 'email_domain', 'phone', 'ip', 'ip_range', 'card_fingerprint', 'card_bin',
    'card_bin_range', 'card_bin_last4', 'address_hash', 'device_id', 'customer')),
  CONSTRAINT blocklist_entries_value_check CHECK (CASE match_type
    WHEN 'ip_range' THEN ip_range IS NOT NULL
    WHEN 'card_bin_range' THEN bin_from IS NOT NULL AND bin_to IS NOT NULL
    WHEN 'customer' THEN customer_id IS NOT NULL
    WHEN 'card_fingerprint' THEN value_normalized IS NOT NULL AND fingerprint_scope IS NOT NULL
    ELSE value_normalized IS NOT NULL END),
  CONSTRAINT blocklist_entries_scope_check CHECK (
    (scope_type = 'all') = (scope_id IS NULL) AND scope_type IN ('all', 'campaign', 'product', 'site')),
  CONSTRAINT blocklist_entries_action_check CHECK (action IN ('block', 'review')),
  CONSTRAINT blocklist_entries_source_check CHECK (source IN (
    'agent', 'api', 'dispute_rule', 'alert_rule', 'import', 'provider'))
);
CREATE UNIQUE INDEX blocklist_entries_active_key ON crm.blocklist_entries
  (client_id, match_type, value_normalized, scope_type, scope_id) NULLS NOT DISTINCT
  WHERE deactivated_at IS NULL;
CREATE INDEX blocklist_entries_lookup_idx ON crm.blocklist_entries (client_id, match_type, value_normalized);
CREATE INDEX blocklist_entries_ip_range_idx ON crm.blocklist_entries USING gist (ip_range inet_ops)
  WHERE ip_range IS NOT NULL;
CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.blocklist_entries
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
CREATE TRIGGER check_reason_code BEFORE INSERT OR UPDATE ON crm.blocklist_entries
  FOR EACH ROW EXECUTE FUNCTION platform.check_reason_code();
SELECT platform.enable_client_rls('crm.blocklist_entries');

-- Affiliate postbacks (Everflow style). Fire once per order chain, on first approval.
CREATE TABLE crm.postback_configs (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  -- scope; null = any
  affiliate_id uuid,
  campaign_id uuid,
  site_id uuid,
  offer_id uuid,
  event_type text NOT NULL,
  method text NOT NULL DEFAULT 'GET',
  -- tokens: {click_id} {sub1}..{sub5} {order_no} {amount} {payout} {currency} {event_id} {secret:name}
  url_template text NOT NULL,
  body_template text,
  secret_ref text,
  adv_event_ref text,
  is_fire_on_prepaid boolean NOT NULL DEFAULT false,
  is_fire_on_retry_approval boolean NOT NULL DEFAULT true,
  delay interval,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  deactivated_at timestamptz,
  CONSTRAINT postback_configs_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT postback_configs_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT postback_configs_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates (client_id, id),
  CONSTRAINT postback_configs_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns (client_id, id),
  CONSTRAINT postback_configs_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites (client_id, id),
  CONSTRAINT postback_configs_offer_fkey FOREIGN KEY (client_id, offer_id) REFERENCES catalog.offers (client_id, id),
  CONSTRAINT postback_configs_event_type_check CHECK (event_type IN (
    'lead', 'initial_approved', 'upsell_approved', 'rebill_approved', 'refund', 'chargeback', 'cancel')),
  CONSTRAINT postback_configs_method_check CHECK (method IN ('GET', 'POST')),
  CONSTRAINT postback_configs_url_check CHECK (url_template ~ '^https?://'),
  CONSTRAINT postback_configs_status_check CHECK (status IN ('active', 'paused', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON crm.postback_configs
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('crm.postback_configs');

ALTER TABLE crm.customers
  ADD COLUMN source_account_id uuid,
  ADD COLUMN import_record_id uuid;
ALTER TABLE crm.customers ADD CONSTRAINT customers_source_account_fkey
  FOREIGN KEY (client_id, source_account_id) REFERENCES access.source_accounts (client_id, id);

ALTER TABLE crm.payment_method_tokens ADD COLUMN network_token_requestor_ref text;

-- ---------- sales ----------

CREATE TABLE sales.subscriptions (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  customer_id uuid NOT NULL,
  campaign_id uuid NOT NULL,
  offer_id uuid NOT NULL,
  site_id uuid,
  origin_order_id uuid NOT NULL,
  -- the item that started it; an item can't start two subscriptions
  origin_order_item_id uuid NOT NULL,
  quantity int NOT NULL DEFAULT 1,
  -- the card currently charged
  payment_method_id uuid NOT NULL,
  -- the consent in force; inserted right after, in the same transaction
  mandate_id uuid,
  status text NOT NULL DEFAULT 'active',
  current_cycle_no int NOT NULL DEFAULT 0,
  next_bill_at timestamptz,
  next_amount bigint,
  currency text NOT NULL,
  -- before any manual change
  original_next_bill_at timestamptz,
  -- the offer's cycles, frozen at purchase
  offer_snapshot jsonb NOT NULL,
  last_mid_id uuid,
  paused_at timestamptz,
  paused_until timestamptz,
  pause_reason_code_id uuid,
  cancelled_at timestamptz,
  cancel_reason_code_id uuid,
  cancelled_by text,
  failed_at timestamptz,
  -- an imported subscription we now bill
  adopted_at timestamptz,
  origin text NOT NULL DEFAULT 'native',
  source_account_id uuid,
  import_record_id uuid,
  extras jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  CONSTRAINT subscriptions_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT subscriptions_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers (client_id, id),
  CONSTRAINT subscriptions_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns (client_id, id),
  CONSTRAINT subscriptions_offer_fkey FOREIGN KEY (client_id, offer_id) REFERENCES catalog.offers (client_id, id),
  CONSTRAINT subscriptions_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites (client_id, id),
  CONSTRAINT subscriptions_origin_order_fkey FOREIGN KEY (client_id, origin_order_id) REFERENCES sales.orders (client_id, id),
  CONSTRAINT subscriptions_origin_item_fkey FOREIGN KEY (client_id, origin_order_item_id)
    REFERENCES sales.order_items (client_id, id),
  CONSTRAINT subscriptions_origin_item_key UNIQUE (client_id, origin_order_item_id),
  CONSTRAINT subscriptions_payment_method_fkey FOREIGN KEY (client_id, payment_method_id)
    REFERENCES crm.payment_methods (client_id, id),
  CONSTRAINT subscriptions_last_mid_fkey FOREIGN KEY (client_id, last_mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT subscriptions_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT subscriptions_pause_reason_fkey FOREIGN KEY (pause_reason_code_id) REFERENCES ref.reason_codes (id),
  CONSTRAINT subscriptions_cancel_reason_fkey FOREIGN KEY (cancel_reason_code_id) REFERENCES ref.reason_codes (id),
  CONSTRAINT subscriptions_source_account_fkey FOREIGN KEY (client_id, source_account_id)
    REFERENCES access.source_accounts (client_id, id),
  CONSTRAINT subscriptions_status_check CHECK (status IN ('active', 'paused', 'cancelled', 'failed', 'completed')),
  CONSTRAINT subscriptions_cancelled_by_check CHECK (cancelled_by IN (
    'customer', 'agent', 'system', 'alert', 'dispute', 'blocklist')),
  CONSTRAINT subscriptions_origin_check CHECK (origin IN ('native', 'imported')),
  CONSTRAINT subscriptions_quantity_check CHECK (quantity > 0),
  CONSTRAINT subscriptions_next_bill_check CHECK (status = 'active' OR next_bill_at IS NULL OR status = 'paused'),
  CONSTRAINT subscriptions_cancel_check CHECK ((status = 'cancelled') = (cancelled_at IS NOT NULL))
);
CREATE INDEX subscriptions_due_idx ON sales.subscriptions (client_id, status, next_bill_at);
CREATE INDEX subscriptions_customer_idx ON sales.subscriptions (client_id, customer_id);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON sales.subscriptions
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
CREATE TRIGGER check_reason_code BEFORE INSERT OR UPDATE ON sales.subscriptions
  FOR EACH ROW EXECUTE FUNCTION platform.check_reason_code_columns('pause_reason_code_id', 'cancel_reason_code_id');
SELECT platform.enable_client_rls('sales.subscriptions');

-- The customer's consent to be charged again. Insert-only; new terms are a new row.
-- status (and the reminder / revoke fields) move forward only.
CREATE TABLE sales.mandates (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  subscription_id uuid,
  payment_method_id uuid NOT NULL,
  scheme text NOT NULL,
  mandate_type text NOT NULL,
  provider_account_id uuid,
  provider_mandate_id text,
  -- the one the customer sees
  mandate_reference text,
  creditor_id text,
  sequence_type text,
  status text NOT NULL DEFAULT 'pending',
  inactive_reason text,
  amount_type text NOT NULL,
  consent_text_version text NOT NULL,
  consent_text_sha256 text NOT NULL,
  consent_captured_at timestamptz NOT NULL,
  signed_at timestamptz,
  consent_ip inet,
  consent_user_agent text,
  consent_channel text NOT NULL,
  amount bigint NOT NULL,
  currency text NOT NULL,
  interval_days int NOT NULL,
  trial_days int,
  trial_amount bigint,
  first_full_charge_at timestamptz,
  cancel_url text,
  descriptor text,
  prenotify_days smallint,
  next_prenotify_due_at timestamptz,
  last_prenotified_at timestamptz,
  reminder_due_at timestamptz,
  reminder_sent_at timestamptz,
  confirmation_sent_at timestamptz,
  revoked_at timestamptz,
  revoke_source text,
  is_stop_all_charges boolean NOT NULL DEFAULT false,
  stop_reason_code text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT mandates_pkey PRIMARY KEY (client_id, id),
  -- circular with subscriptions.mandate_id, so checked at commit (v4 §3)
  CONSTRAINT mandates_subscription_fkey FOREIGN KEY (client_id, subscription_id)
    REFERENCES sales.subscriptions (client_id, id) DEFERRABLE INITIALLY DEFERRED,
  CONSTRAINT mandates_payment_method_fkey FOREIGN KEY (client_id, payment_method_id)
    REFERENCES crm.payment_methods (client_id, id),
  CONSTRAINT mandates_provider_account_fkey FOREIGN KEY (client_id, provider_account_id)
    REFERENCES merchant.provider_accounts (client_id, id),
  CONSTRAINT mandates_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT mandates_scheme_check CHECK (scheme IN (
    'card_network', 'ach', 'sepa_core', 'bacs', 'becs', 'paypal_billing_agreement', 'bnpl')),
  CONSTRAINT mandates_mandate_type_check CHECK (mandate_type IN ('recurring', 'installment', 'ucof')),
  CONSTRAINT mandates_status_check CHECK (status IN ('pending', 'active', 'inactive', 'revoked')),
  CONSTRAINT mandates_inactive_reason_check CHECK (inactive_reason IN (
    'disputed', 'revoked_by_customer', 'revoked_at_bank', 'account_closed')),
  CONSTRAINT mandates_amount_type_check CHECK (amount_type IN ('fixed', 'maximum', 'variable')),
  CONSTRAINT mandates_consent_channel_check CHECK (consent_channel IN ('web', 'phone', 'api')),
  CONSTRAINT mandates_amount_check CHECK (amount >= 0 AND interval_days > 0)
);
CREATE INDEX mandates_subscription_idx ON sales.mandates (client_id, subscription_id);
SELECT platform.enable_client_rls('sales.mandates');

CREATE FUNCTION sales.mandates_forward_only() RETURNS trigger
  LANGUAGE plpgsql AS $$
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
CREATE TRIGGER forward_only BEFORE UPDATE OR DELETE ON sales.mandates
  FOR EACH ROW EXECUTE FUNCTION sales.mandates_forward_only();

ALTER TABLE sales.subscriptions ADD CONSTRAINT subscriptions_mandate_fkey
  FOREIGN KEY (client_id, mandate_id) REFERENCES sales.mandates (client_id, id) DEFERRABLE INITIALLY DEFERRED;

-- The first customer charge per provider account: what later merchant-initiated charges point to.
-- NMI returns no network transaction id, so initial_provider_txn_id is the link we use (v4 §1).
CREATE TABLE sales.payment_method_cof_anchors (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  payment_method_id uuid NOT NULL,
  provider_account_id uuid NOT NULL,
  initial_transaction_id uuid NOT NULL,
  initial_provider_txn_id text NOT NULL,
  initial_mid_id uuid NOT NULL,
  -- Discover merchant-initiated charges need it (v4 §3)
  initial_amount bigint NOT NULL,
  network_txn_id text,
  anchor_type text NOT NULL,
  established_at timestamptz NOT NULL,
  superseded_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT payment_method_cof_anchors_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT cof_anchors_payment_method_fkey FOREIGN KEY (client_id, payment_method_id)
    REFERENCES crm.payment_methods (client_id, id),
  CONSTRAINT cof_anchors_provider_account_fkey FOREIGN KEY (client_id, provider_account_id)
    REFERENCES merchant.provider_accounts (client_id, id),
  CONSTRAINT cof_anchors_transaction_fkey FOREIGN KEY (client_id, initial_transaction_id)
    REFERENCES sales.transactions (client_id, id),
  CONSTRAINT cof_anchors_mid_fkey FOREIGN KEY (client_id, initial_mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT cof_anchors_anchor_type_check CHECK (anchor_type IN ('cit_sale', 'zero_auth_verify', 'migrated'))
);
CREATE UNIQUE INDEX cof_anchors_current_key ON sales.payment_method_cof_anchors
  (client_id, payment_method_id, provider_account_id) WHERE superseded_at IS NULL;
CREATE TRIGGER set_updated_at BEFORE UPDATE ON sales.payment_method_cof_anchors
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('sales.payment_method_cof_anchors');

-- Planned retries. Never in the ledger: running one inserts a new transaction.
-- No mid_id: the MID comes from routing at run time (v4 §3).
CREATE TABLE sales.retry_schedules (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  order_id uuid NOT NULL,
  root_transaction_id uuid NOT NULL,
  attempt_no int NOT NULL,
  run_at timestamptz NOT NULL,
  trigger text NOT NULL,
  reason_code_id uuid,
  status text NOT NULL DEFAULT 'pending',
  decided_by text NOT NULL,
  agent_decision_ref text,
  skip_reason text,
  result_transaction_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  CONSTRAINT retry_schedules_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT retry_schedules_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders (client_id, id),
  CONSTRAINT retry_schedules_root_fkey FOREIGN KEY (client_id, root_transaction_id)
    REFERENCES sales.transactions (client_id, id),
  CONSTRAINT retry_schedules_result_fkey FOREIGN KEY (client_id, result_transaction_id)
    REFERENCES sales.transactions (client_id, id),
  CONSTRAINT retry_schedules_reason_fkey FOREIGN KEY (reason_code_id) REFERENCES ref.reason_codes (id),
  CONSTRAINT retry_schedules_trigger_check CHECK (trigger IN ('scheduler', 'webhook', 'manual')),
  CONSTRAINT retry_schedules_status_check CHECK (status IN ('pending', 'running', 'done', 'cancelled', 'skipped')),
  CONSTRAINT retry_schedules_decided_by_check CHECK (decided_by IN ('agent', 'policy', 'user')),
  CONSTRAINT retry_schedules_attempt_check CHECK (attempt_no > 1)
);
CREATE INDEX retry_schedules_due_idx ON sales.retry_schedules (client_id, status, run_at) WHERE status = 'pending';
CREATE TRIGGER set_updated_at BEFORE UPDATE ON sales.retry_schedules
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
CREATE TRIGGER check_reason_code BEFORE INSERT OR UPDATE ON sales.retry_schedules
  FOR EACH ROW EXECUTE FUNCTION platform.check_reason_code();
SELECT platform.enable_client_rls('sales.retry_schedules');

-- Orders: site, lead, resolved affiliate, device, import origin
ALTER TABLE sales.orders
  ADD COLUMN site_id uuid,
  ADD COLUMN prospect_id uuid,
  ADD COLUMN affiliate_id uuid,
  ADD COLUMN affiliate_sub_id uuid,
  -- Visa wants a device id on card-not-present orders (v4 §3)
  ADD COLUMN device_id text,
  ADD COLUMN source_account_id uuid,
  ADD COLUMN import_record_id uuid;
ALTER TABLE sales.orders
  ADD CONSTRAINT orders_site_fkey FOREIGN KEY (client_id, site_id) REFERENCES catalog.sites (client_id, id),
  ADD CONSTRAINT orders_prospect_fkey FOREIGN KEY (client_id, prospect_id) REFERENCES crm.prospects (client_id, id),
  ADD CONSTRAINT orders_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates (client_id, id),
  ADD CONSTRAINT orders_affiliate_sub_fkey FOREIGN KEY (client_id, affiliate_sub_id)
    REFERENCES crm.affiliate_subs (client_id, id),
  ADD CONSTRAINT orders_subscription_fkey FOREIGN KEY (client_id, subscription_id)
    REFERENCES sales.subscriptions (client_id, id),
  ADD CONSTRAINT orders_source_account_fkey FOREIGN KEY (client_id, source_account_id)
    REFERENCES access.source_accounts (client_id, id);
-- squawk-ignore require-concurrent-index-creation
CREATE INDEX orders_affiliate_placed_idx ON sales.orders (client_id, affiliate_id, placed_at);
-- squawk-ignore require-concurrent-index-creation
CREATE INDEX orders_site_placed_idx ON sales.orders (client_id, site_id, placed_at);
-- a rebill order bills one subscription cycle, once
-- squawk-ignore require-concurrent-index-creation
CREATE UNIQUE INDEX orders_subscription_cycle_key ON sales.orders (client_id, subscription_id, cycle_no)
  WHERE subscription_id IS NOT NULL;

ALTER TABLE sales.order_items ADD CONSTRAINT order_items_subscription_fkey
  FOREIGN KEY (client_id, subscription_id) REFERENCES sales.subscriptions (client_id, id);

-- Transactions: Group A columns (set at insert, never changed) for retries, consent and wallets
ALTER TABLE sales.transactions
  ADD COLUMN retry_schedule_id uuid,
  ADD COLUMN capture_seq smallint,
  ADD COLUMN cof_anchor_id uuid,
  ADD COLUMN mandate_id uuid,
  ADD COLUMN network_txn_id_sent text,
  ADD COLUMN partner_ref text,
  ADD COLUMN wallet_type text,
  ADD COLUMN is_network_token boolean NOT NULL DEFAULT false,
  ADD COLUMN card_last4_dynamic text,
  -- the card fingerprint at charge time: network retry limits count per card, not per customer (v4 §3)
  ADD COLUMN card_fingerprint text,
  ADD COLUMN method_snapshot jsonb NOT NULL DEFAULT '{}',
  ADD COLUMN source_account_id uuid,
  ADD COLUMN import_record_id uuid;
ALTER TABLE sales.transactions
  ADD CONSTRAINT transactions_subscription_fkey FOREIGN KEY (client_id, subscription_id)
    REFERENCES sales.subscriptions (client_id, id),
  ADD CONSTRAINT transactions_retry_schedule_fkey FOREIGN KEY (client_id, retry_schedule_id)
    REFERENCES sales.retry_schedules (client_id, id),
  ADD CONSTRAINT transactions_cof_anchor_fkey FOREIGN KEY (client_id, cof_anchor_id)
    REFERENCES sales.payment_method_cof_anchors (client_id, id),
  ADD CONSTRAINT transactions_mandate_fkey FOREIGN KEY (client_id, mandate_id)
    REFERENCES sales.mandates (client_id, id),
  ADD CONSTRAINT transactions_source_account_fkey FOREIGN KEY (client_id, source_account_id)
    REFERENCES access.source_accounts (client_id, id);
-- squawk-ignore require-concurrent-index-creation
CREATE INDEX transactions_fingerprint_idx ON sales.transactions (client_id, card_fingerprint, created_at)
  WHERE card_fingerprint IS NOT NULL;
-- squawk-ignore require-concurrent-index-creation
CREATE INDEX transactions_subscription_idx ON sales.transactions (client_id, subscription_id)
  WHERE subscription_id IS NOT NULL;

-- migrate:down
DROP INDEX sales.transactions_subscription_idx;
DROP INDEX sales.transactions_fingerprint_idx;
ALTER TABLE sales.transactions
  DROP CONSTRAINT transactions_source_account_fkey,
  DROP CONSTRAINT transactions_mandate_fkey,
  DROP CONSTRAINT transactions_cof_anchor_fkey,
  DROP CONSTRAINT transactions_retry_schedule_fkey,
  DROP CONSTRAINT transactions_subscription_fkey;
ALTER TABLE sales.transactions
  DROP COLUMN import_record_id, DROP COLUMN source_account_id, DROP COLUMN method_snapshot,
  DROP COLUMN card_fingerprint, DROP COLUMN card_last4_dynamic, DROP COLUMN is_network_token,
  DROP COLUMN wallet_type, DROP COLUMN partner_ref, DROP COLUMN network_txn_id_sent,
  DROP COLUMN mandate_id, DROP COLUMN cof_anchor_id, DROP COLUMN capture_seq, DROP COLUMN retry_schedule_id;
ALTER TABLE sales.order_items DROP CONSTRAINT order_items_subscription_fkey;
DROP INDEX sales.orders_subscription_cycle_key;
DROP INDEX sales.orders_site_placed_idx;
DROP INDEX sales.orders_affiliate_placed_idx;
ALTER TABLE sales.orders
  DROP CONSTRAINT orders_source_account_fkey, DROP CONSTRAINT orders_subscription_fkey,
  DROP CONSTRAINT orders_affiliate_sub_fkey, DROP CONSTRAINT orders_affiliate_fkey,
  DROP CONSTRAINT orders_prospect_fkey, DROP CONSTRAINT orders_site_fkey;
ALTER TABLE sales.orders
  DROP COLUMN import_record_id, DROP COLUMN source_account_id, DROP COLUMN device_id,
  DROP COLUMN affiliate_sub_id, DROP COLUMN affiliate_id, DROP COLUMN prospect_id, DROP COLUMN site_id;
DROP TABLE sales.retry_schedules;
DROP TABLE sales.payment_method_cof_anchors;
ALTER TABLE sales.subscriptions DROP CONSTRAINT subscriptions_mandate_fkey;
DROP TABLE sales.mandates;
DROP FUNCTION sales.mandates_forward_only();
DROP TABLE sales.subscriptions;
ALTER TABLE crm.payment_method_tokens DROP COLUMN network_token_requestor_ref;
ALTER TABLE crm.customers DROP CONSTRAINT customers_source_account_fkey;
ALTER TABLE crm.customers DROP COLUMN import_record_id, DROP COLUMN source_account_id;
DROP TABLE crm.postback_configs;
DROP TABLE crm.blocklist_entries;
DROP TABLE crm.prospects;
DROP TABLE crm.affiliate_sites;
DROP TABLE crm.affiliate_subs;
DROP TABLE crm.affiliates;
DROP FUNCTION platform.check_reason_code_columns();
