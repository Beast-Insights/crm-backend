-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- SCHEMA-SPEC §6 + v4, thin slice: order numbers, orders, order items, transactions.
-- Subscriptions, mandates, card-on-file anchors and retry schedules come with M7.

-- Short numbers for support. Gaps are allowed.
CREATE TABLE sales.order_counters (
  client_id bigint NOT NULL,
  next_order_no bigint NOT NULL DEFAULT 100001,
  CONSTRAINT order_counters_pkey PRIMARY KEY (client_id),
  CONSTRAINT order_counters_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id)
);
SELECT platform.enable_client_rls('sales.order_counters');

CREATE TABLE sales.orders (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  order_no bigint NOT NULL,
  client_order_ref text,
  order_type text NOT NULL,
  customer_id uuid NOT NULL,
  campaign_id uuid NOT NULL,
  subscription_id uuid,
  cycle_no int,
  parent_order_id uuid,
  root_order_id uuid NOT NULL,
  lineage_source text NOT NULL DEFAULT 'native',
  affiliate_ref_raw text,
  sub_id_raw text,
  click_id text,
  sub_ids jsonb NOT NULL DEFAULT '{}',
  utm jsonb NOT NULL DEFAULT '{}',
  traffic_tag text,
  funnel_ref text,
  landing_url text,
  ip inet,
  user_agent text,
  billing_address_id uuid,
  shipping_address_id uuid,
  -- v4: frozen copies, so editing an address never rewrites an old order
  billing_address_snapshot jsonb,
  shipping_address_snapshot jsonb,
  currency text NOT NULL,
  subtotal_amount bigint NOT NULL,
  shipping_amount bigint NOT NULL DEFAULT 0,
  tax_amount bigint NOT NULL DEFAULT 0,
  total_amount bigint NOT NULL,
  status text NOT NULL DEFAULT 'pending',
  reject_reason_code_id uuid,
  capture_mode text NOT NULL DEFAULT 'per_charge',
  is_test boolean NOT NULL DEFAULT false,
  is_excluded_from_reporting boolean NOT NULL DEFAULT false,
  is_fraud boolean NOT NULL DEFAULT false,
  created_by_user_id uuid,
  created_by_api_key_id uuid,
  placed_at timestamptz NOT NULL DEFAULT now(),
  origin text NOT NULL DEFAULT 'native',
  extras jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  CONSTRAINT orders_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT orders_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers (client_id, id),
  CONSTRAINT orders_campaign_fkey FOREIGN KEY (client_id, campaign_id) REFERENCES catalog.campaigns (client_id, id),
  CONSTRAINT orders_billing_address_fkey FOREIGN KEY (client_id, billing_address_id) REFERENCES crm.addresses (client_id, id),
  CONSTRAINT orders_shipping_address_fkey FOREIGN KEY (client_id, shipping_address_id) REFERENCES crm.addresses (client_id, id),
  CONSTRAINT orders_order_type_fkey FOREIGN KEY (order_type) REFERENCES ref.order_types (code),
  CONSTRAINT orders_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT orders_client_id_order_no_key UNIQUE (client_id, order_no),
  CONSTRAINT orders_status_check CHECK (status IN (
    'pending', 'approved', 'declined', 'partially_refunded', 'refunded', 'voided', 'cancelled', 'rejected', 'failed')),
  CONSTRAINT orders_lineage_source_check CHECK (lineage_source IN ('native', 'source_field', 'inferred')),
  CONSTRAINT orders_capture_mode_check CHECK (capture_mode IN ('per_charge', 'combined')),
  CONSTRAINT orders_origin_check CHECK (origin IN ('native', 'imported')),
  CONSTRAINT orders_amounts_check CHECK (
    subtotal_amount >= 0 AND shipping_amount >= 0 AND tax_amount >= 0
    AND total_amount = subtotal_amount + shipping_amount + tax_amount)
);
CREATE INDEX orders_client_id_customer_id_idx ON sales.orders (client_id, customer_id);
CREATE INDEX orders_client_id_root_order_id_idx ON sales.orders (client_id, root_order_id);
CREATE INDEX orders_client_id_placed_at_idx ON sales.orders (client_id, placed_at);
CREATE INDEX orders_client_id_client_order_ref_idx ON sales.orders (client_id, client_order_ref);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON sales.orders
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('sales.orders');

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
  position int NOT NULL,
  quantity int NOT NULL DEFAULT 1,
  unit_price_amount bigint NOT NULL,
  total_amount bigint NOT NULL,
  currency text NOT NULL,
  status text NOT NULL DEFAULT 'pending',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT order_items_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT order_items_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders (client_id, id),
  CONSTRAINT order_items_campaign_offer_fkey FOREIGN KEY (client_id, campaign_offer_id)
    REFERENCES catalog.campaign_offers (client_id, id),
  CONSTRAINT order_items_offer_fkey FOREIGN KEY (client_id, offer_id) REFERENCES catalog.offers (client_id, id),
  CONSTRAINT order_items_offer_cycle_fkey FOREIGN KEY (client_id, offer_cycle_id) REFERENCES catalog.offer_cycles (client_id, id),
  CONSTRAINT order_items_product_fkey FOREIGN KEY (client_id, product_id) REFERENCES catalog.products (client_id, id),
  CONSTRAINT order_items_role_check CHECK (role IN ('main', 'upsell')),
  CONSTRAINT order_items_quantity_check CHECK (quantity > 0),
  CONSTRAINT order_items_total_amount_check CHECK (total_amount = unit_price_amount * quantity),
  CONSTRAINT order_items_status_check CHECK (status IN ('pending', 'paid', 'failed', 'refunded', 'cancelled'))
);
CREATE INDEX order_items_client_id_order_id_idx ON sales.order_items (client_id, order_id);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON sales.order_items
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('sales.order_items');

-- One row per call to a provider. Group A is set at insert and never changes; Group B
-- (the result) is filled once, forward only (trigger below). Refunds and voids are new rows.
CREATE TABLE sales.transactions (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  -- Group A
  order_id uuid NOT NULL,
  order_item_id uuid,
  subscription_id uuid,
  transaction_type text NOT NULL,
  charge_role text,
  root_transaction_id uuid NOT NULL,
  retry_of_transaction_id uuid,
  attempt_no int NOT NULL DEFAULT 1,
  retry_kind text,
  parent_transaction_id uuid,
  reason_code_id uuid,
  method_type text NOT NULL DEFAULT 'card',
  method_family text NOT NULL DEFAULT 'card',
  payment_method_id uuid,
  payment_method_token_id uuid,
  provider_account_id uuid NOT NULL,
  mid_id uuid NOT NULL,
  routing_decision_ref uuid,
  amount bigint NOT NULL,
  currency text NOT NULL,
  initiated_by text NOT NULL,
  cof_type text NOT NULL DEFAULT 'none',
  initial_provider_txn_id_sent text,
  is_cvv_sent boolean NOT NULL DEFAULT false,
  source text NOT NULL,
  card_bin text,
  card_last4 text,
  card_brand text,
  descriptor_sent text,
  idempotency_key text,
  actor_user_id uuid,
  actor_api_key_id uuid,
  requested_at timestamptz NOT NULL DEFAULT now(),
  origin text NOT NULL DEFAULT 'native',
  created_at timestamptz NOT NULL DEFAULT now(),
  -- Group B
  status text NOT NULL DEFAULT 'pending',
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
  provider_data jsonb NOT NULL DEFAULT '{}',
  processed_at timestamptz,
  resolved_by text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT transactions_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT transactions_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders (client_id, id),
  CONSTRAINT transactions_order_item_fkey FOREIGN KEY (client_id, order_item_id) REFERENCES sales.order_items (client_id, id),
  CONSTRAINT transactions_root_fkey FOREIGN KEY (client_id, root_transaction_id)
    REFERENCES sales.transactions (client_id, id) DEFERRABLE INITIALLY DEFERRED,
  CONSTRAINT transactions_retry_of_fkey FOREIGN KEY (client_id, retry_of_transaction_id) REFERENCES sales.transactions (client_id, id),
  CONSTRAINT transactions_parent_fkey FOREIGN KEY (client_id, parent_transaction_id) REFERENCES sales.transactions (client_id, id),
  CONSTRAINT transactions_payment_method_fkey FOREIGN KEY (client_id, payment_method_id) REFERENCES crm.payment_methods (client_id, id),
  CONSTRAINT transactions_payment_method_token_fkey FOREIGN KEY (client_id, payment_method_token_id)
    REFERENCES crm.payment_method_tokens (client_id, id),
  CONSTRAINT transactions_provider_account_fkey FOREIGN KEY (client_id, provider_account_id)
    REFERENCES merchant.provider_accounts (client_id, id),
  CONSTRAINT transactions_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT transactions_transaction_type_fkey FOREIGN KEY (transaction_type) REFERENCES ref.transaction_types (code),
  CONSTRAINT transactions_decline_code_fkey FOREIGN KEY (decline_code) REFERENCES ref.decline_codes (code),
  CONSTRAINT transactions_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT transactions_provider_txn_key UNIQUE (client_id, provider_account_id, provider_txn_id),
  CONSTRAINT transactions_amount_check CHECK (amount >= 0),
  CONSTRAINT transactions_attempt_no_check CHECK (attempt_no >= 1),
  CONSTRAINT transactions_charge_role_check CHECK (charge_role IN ('initial', 'upsell', 'rebill')),
  CONSTRAINT transactions_retry_kind_check CHECK (retry_kind IN ('cascade', 'customer_resubmit', 'dunning', 'reprocess', 'manual')),
  CONSTRAINT transactions_method_check CHECK (method_type = 'card' AND method_family = 'card'),
  CONSTRAINT transactions_card_fields_check CHECK (
    method_family <> 'card' OR transaction_type NOT IN ('sale', 'auth', 'verify')
    OR (card_bin IS NOT NULL AND card_last4 IS NOT NULL AND card_brand IS NOT NULL)),
  CONSTRAINT transactions_initiated_by_check CHECK (initiated_by IN ('customer', 'merchant')),
  CONSTRAINT transactions_cof_type_check CHECK (cof_type IN (
    'cit_first_store', 'cit_stored', 'mit_recurring', 'mit_ucof', 'mit_resubmission', 'none')),
  CONSTRAINT transactions_cvv_check CHECK (NOT (is_cvv_sent AND initiated_by = 'merchant')),
  CONSTRAINT transactions_source_check CHECK (source IN (
    'api', 'scheduler', 'webhook', 'agent', 'partner', 'reconciliation', 'import')),
  CONSTRAINT transactions_refund_parent_check CHECK (
    transaction_type NOT IN ('refund', 'void', 'capture') OR parent_transaction_id IS NOT NULL),
  CONSTRAINT transactions_status_check CHECK (status IN (
    'pending', 'requires_action', 'processing', 'unknown', 'approved', 'declined', 'failed', 'cancelled')),
  -- set only on a final failure (never on unknown, which can still become approved)
  CONSTRAINT transactions_failure_source_check CHECK (failure_source IS NULL OR (
    failure_source IN ('issuer', 'gateway_rule', 'fraud_screen', 'provider_error', 'timeout', 'not_sent')
    AND status IN ('declined', 'failed'))),
  CONSTRAINT transactions_resolved_by_check CHECK (resolved_by IN ('sync', 'reconciliation', 'webhook', 'import')),
  CONSTRAINT transactions_origin_check CHECK (origin IN ('native', 'imported'))
);
CREATE INDEX transactions_client_id_order_id_idx ON sales.transactions (client_id, order_id);
CREATE INDEX transactions_client_id_root_transaction_id_idx ON sales.transactions (client_id, root_transaction_id);
CREATE INDEX transactions_client_id_parent_transaction_id_idx ON sales.transactions (client_id, parent_transaction_id)
  WHERE parent_transaction_id IS NOT NULL;
CREATE INDEX transactions_client_id_created_at_idx ON sales.transactions (client_id, created_at);
CREATE INDEX transactions_client_id_mid_id_created_at_idx ON sales.transactions (client_id, mid_id, created_at);
CREATE INDEX transactions_client_id_idempotency_key_idx ON sales.transactions (client_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;
CREATE INDEX transactions_unresolved_idx ON sales.transactions (client_id) WHERE status IN ('unknown', 'processing');
SELECT platform.enable_client_rls('sales.transactions');

-- Group B is filled once, forward only; Group A never changes; no DELETE.
CREATE FUNCTION sales.transactions_forward_only() RETURNS trigger
  LANGUAGE plpgsql AS $$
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
CREATE TRIGGER forward_only BEFORE UPDATE ON sales.transactions
  FOR EACH ROW EXECUTE FUNCTION sales.transactions_forward_only();
CREATE TRIGGER forbid_delete BEFORE DELETE ON sales.transactions
  FOR EACH ROW EXECUTE FUNCTION platform.forbid_change();

-- v4 refund cap: lock the sale, then refunds + voids that may still succeed must not
-- exceed it. Two refunds at the same moment wait for each other here.
CREATE FUNCTION sales.check_refund_cap() RETURNS trigger
  LANGUAGE plpgsql AS $$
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
CREATE TRIGGER check_refund_cap BEFORE INSERT ON sales.transactions
  FOR EACH ROW EXECUTE FUNCTION sales.check_refund_cap();
CREATE TRIGGER check_reason_code BEFORE INSERT ON sales.transactions
  FOR EACH ROW EXECUTE FUNCTION platform.check_reason_code();

-- migrate:down
DROP TABLE sales.transactions;
DROP FUNCTION sales.check_refund_cap();
DROP FUNCTION sales.transactions_forward_only();
DROP TABLE sales.order_items;
DROP TABLE sales.orders;
DROP TABLE sales.order_counters;
