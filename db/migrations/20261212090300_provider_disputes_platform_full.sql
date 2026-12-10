-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- squawk-ignore-file constraint-missing-not-valid, adding-foreign-key-constraint, ban-drop-constraint
-- (Before launch: the tables altered here hold no live traffic, so adding a validated
-- constraint in one step locks nothing anyone waits on. After launch, use NOT VALID +
-- VALIDATE in separate migrations.)
-- SCHEMA-SPEC §8, §9, §11 + SCHEMA-V4-CHANGES §3, §8: the provider's own record (for
-- CRM <-> NMI matching), chargebacks and alerts, and the rest of platform (outside ids,
-- imports, postbacks, blocklist hits, workflows, signals).
-- Partitioned tables get a default partition (v4 §3) and are listed in src/worker/jobs/partitions.ts.
-- squawk-ignore-file prefer-bigint-over-smallint

-- ---------- provider ----------

-- One per provider transaction, as the provider reports it
CREATE TABLE provider.provider_records (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  provider_account_id uuid NOT NULL,
  provider_txn_id text NOT NULL,
  -- our match
  transaction_id uuid,
  -- the reference we sent (NMI orderid = our transaction id)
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
  match_status text NOT NULL DEFAULT 'unmatched',
  last_modified_at timestamptz NOT NULL,
  last_modified_at_raw text NOT NULL,
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT provider_records_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT provider_records_account_fkey FOREIGN KEY (client_id, provider_account_id)
    REFERENCES merchant.provider_accounts (client_id, id),
  CONSTRAINT provider_records_transaction_fkey FOREIGN KEY (client_id, transaction_id)
    REFERENCES sales.transactions (client_id, id),
  CONSTRAINT provider_records_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT provider_records_txn_key UNIQUE (client_id, provider_account_id, provider_txn_id),
  CONSTRAINT provider_records_match_status_check CHECK (match_status IN ('matched', 'unmatched', 'mismatch', 'ignored'))
);
CREATE INDEX provider_records_transaction_idx ON provider.provider_records (client_id, transaction_id);
CREATE INDEX provider_records_our_ref_idx ON provider.provider_records (client_id, our_ref_sent);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON provider.provider_records
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('provider.provider_records');

-- What the provider did to a record (sale, settle, refund, chargeback). Insert-only.
CREATE TABLE provider.provider_record_actions (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  action_at timestamptz NOT NULL,
  provider_record_id uuid NOT NULL,
  action_type text NOT NULL,
  -- signed: positive = more money for the merchant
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
  fx_rate numeric(20, 10),
  fx_rate_source text,
  action_at_raw text NOT NULL,
  source text,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT provider_record_actions_pkey PRIMARY KEY (client_id, id, action_at),
  CONSTRAINT provider_record_actions_record_fkey FOREIGN KEY (client_id, provider_record_id)
    REFERENCES provider.provider_records (client_id, id),
  CONSTRAINT provider_record_actions_key UNIQUE (client_id, provider_record_id, action_type, action_at, amount),
  CONSTRAINT provider_record_actions_type_check CHECK (action_type IN (
    'sale', 'auth', 'capture', 'void', 'settle', 'refund', 'credit', 'return', 'chargeback'))
) PARTITION BY RANGE (action_at);
CREATE TABLE provider.provider_record_actions_default PARTITION OF provider.provider_record_actions DEFAULT;
SELECT platform.create_monthly_partitions('provider.provider_record_actions', 3);
SELECT platform.make_insert_only('provider.provider_record_actions');
SELECT platform.enable_client_rls('provider.provider_record_actions');

CREATE TABLE provider.settlement_batches (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  provider_account_id uuid NOT NULL,
  provider_code text NOT NULL,
  batch_ref text NOT NULL,
  mid_ref_raw text,
  mid_id uuid,
  -- with host capture the gateway batch is only a hint
  capture_mode text NOT NULL,
  settled_on date NOT NULL,
  txn_count int NOT NULL,
  gross_amount bigint NOT NULL,
  refund_amount bigint NOT NULL,
  net_amount bigint NOT NULL,
  currency text NOT NULL,
  settlement_amount bigint,
  settlement_currency text,
  by_card_type jsonb NOT NULL DEFAULT '{}',
  -- ref only (recon is built later, v4 §4)
  source_file_id uuid,
  inbound_message_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT settlement_batches_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT settlement_batches_account_fkey FOREIGN KEY (client_id, provider_account_id)
    REFERENCES merchant.provider_accounts (client_id, id),
  CONSTRAINT settlement_batches_provider_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers (code),
  CONSTRAINT settlement_batches_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT settlement_batches_batch_key UNIQUE (client_id, provider_account_id, batch_ref),
  CONSTRAINT settlement_batches_capture_mode_check CHECK (capture_mode IN ('terminal', 'host'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON provider.settlement_batches
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('provider.settlement_batches');

-- How far we've read each provider account's records (plumbing, updated in place)
CREATE TABLE provider.sync_cursors (
  client_id bigint NOT NULL,
  provider_account_id uuid NOT NULL,
  last_modified_until timestamptz NOT NULL,
  overlap interval NOT NULL DEFAULT '15 minutes',
  last_run_at timestamptz,
  last_status text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sync_cursors_pkey PRIMARY KEY (client_id, provider_account_id),
  CONSTRAINT sync_cursors_account_fkey FOREIGN KEY (client_id, provider_account_id)
    REFERENCES merchant.provider_accounts (client_id, id),
  CONSTRAINT sync_cursors_last_status_check CHECK (last_status IN ('ok', 'failed', 'partial'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON provider.sync_cursors
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('provider.sync_cursors');

-- ---------- disputes ----------

-- Recorded by providers through the API (RocketMetrics), by processor-portal
-- reconciliation (source_tier = processor) or by import. Matching keys are shared with alerts.
CREATE TABLE disputes.disputes (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  provider_code text NOT NULL,
  provider_case_id text NOT NULL,
  network text NOT NULL,
  network_case_id text,
  method_type text NOT NULL DEFAULT 'card',
  case_type text NOT NULL,
  reason_code text NOT NULL,
  reason_description text,
  reason_normalized text NOT NULL,
  is_fraud boolean NOT NULL DEFAULT false,
  -- false for bank-debit disputes
  is_contestable boolean NOT NULL DEFAULT true,
  amount bigint NOT NULL,
  currency text NOT NULL,
  -- feeds Beast cb_date_final
  chargeback_on date NOT NULL,
  received_at timestamptz NOT NULL,
  response_due_at timestamptz,
  status text NOT NULL DEFAULT 'open',
  outcome_at timestamptz,
  -- the processor outranks a provider
  source_tier text NOT NULL,
  source_alert_id uuid,
  -- matching keys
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
  match_status text NOT NULL DEFAULT 'unmatched',
  matched_at timestamptz,
  raw_payload jsonb NOT NULL,
  origin text NOT NULL DEFAULT 'native',
  source_account_id uuid,
  import_record_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  CONSTRAINT disputes_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT disputes_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT disputes_provider_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers (code),
  CONSTRAINT disputes_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT disputes_method_type_fkey FOREIGN KEY (method_type) REFERENCES ref.payment_method_types (code),
  CONSTRAINT disputes_transaction_fkey FOREIGN KEY (client_id, transaction_id) REFERENCES sales.transactions (client_id, id),
  CONSTRAINT disputes_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders (client_id, id),
  CONSTRAINT disputes_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers (client_id, id),
  CONSTRAINT disputes_subscription_fkey FOREIGN KEY (client_id, subscription_id) REFERENCES sales.subscriptions (client_id, id),
  CONSTRAINT disputes_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT disputes_source_account_fkey FOREIGN KEY (client_id, source_account_id)
    REFERENCES access.source_accounts (client_id, id),
  CONSTRAINT disputes_case_key UNIQUE (client_id, provider_code, provider_case_id),
  CONSTRAINT disputes_case_type_check CHECK (case_type IN ('inquiry', 'chargeback', 'pre_arbitration', 'arbitration')),
  CONSTRAINT disputes_reason_normalized_check CHECK (reason_normalized IN (
    'fraud', 'not_received', 'cancelled_recurring', 'not_as_described', 'credit_not_processed',
    'duplicate', 'authorization', 'processing', 'unauthorized_debit')),
  CONSTRAINT disputes_status_check CHECK (status IN ('open', 'won', 'lost', 'accepted', 'expired')),
  CONSTRAINT disputes_source_tier_check CHECK (source_tier IN ('processor', 'provider')),
  CONSTRAINT disputes_match_method_check CHECK (match_method IN (
    'provider_ref', 'arn', 'par', 'auth_amount_date', 'bin_last4_amount_date', 'descriptor')),
  CONSTRAINT disputes_match_status_check CHECK (match_status IN ('matched', 'unmatched', 'review')),
  CONSTRAINT disputes_origin_check CHECK (origin IN ('native', 'imported')),
  CONSTRAINT disputes_amount_check CHECK (amount >= 0)
);
CREATE UNIQUE INDEX disputes_network_case_key ON disputes.disputes (client_id, network, network_case_id)
  WHERE network_case_id IS NOT NULL;
CREATE INDEX disputes_order_idx ON disputes.disputes (client_id, order_id);
CREATE INDEX disputes_chargeback_on_idx ON disputes.disputes (client_id, chargeback_on);
CREATE INDEX disputes_unmatched_idx ON disputes.disputes (client_id, card_bin, card_last4, txn_amount)
  WHERE match_status <> 'matched';
CREATE TRIGGER set_updated_at BEFORE UPDATE ON disputes.disputes
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('disputes.disputes');

-- Each step of a dispute. Insert-only.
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
  due_at timestamptz,
  occurred_at timestamptz NOT NULL,
  raw_payload jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT dispute_updates_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT dispute_updates_dispute_fkey FOREIGN KEY (client_id, dispute_id) REFERENCES disputes.disputes (client_id, id),
  CONSTRAINT dispute_updates_event_key UNIQUE (client_id, provider_code, provider_event_id)
);
CREATE INDEX dispute_updates_dispute_idx ON disputes.dispute_updates (client_id, dispute_id, occurred_at);
SELECT platform.make_insert_only('disputes.dispute_updates');
SELECT platform.enable_client_rls('disputes.dispute_updates');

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
  received_at timestamptz NOT NULL,
  respond_by timestamptz,
  is_action_required boolean NOT NULL DEFAULT true,
  -- true for RDR: the network already refunded, so we must not refund again
  is_refunded_by_network boolean NOT NULL DEFAULT false,
  status text NOT NULL DEFAULT 'new',
  outcome text,
  outcome_raw text,
  outcome_at timestamptz,
  refund_transaction_id uuid,
  is_subscription_cancelled boolean NOT NULL DEFAULT false,
  became_dispute_id uuid,
  -- matching keys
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
  match_status text NOT NULL DEFAULT 'unmatched',
  matched_at timestamptz,
  raw_payload jsonb NOT NULL,
  origin text NOT NULL DEFAULT 'native',
  source_account_id uuid,
  import_record_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  CONSTRAINT alerts_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT alerts_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT alerts_provider_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers (code),
  CONSTRAINT alerts_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code),
  CONSTRAINT alerts_refund_transaction_fkey FOREIGN KEY (client_id, refund_transaction_id)
    REFERENCES sales.transactions (client_id, id),
  CONSTRAINT alerts_became_dispute_fkey FOREIGN KEY (client_id, became_dispute_id) REFERENCES disputes.disputes (client_id, id),
  CONSTRAINT alerts_transaction_fkey FOREIGN KEY (client_id, transaction_id) REFERENCES sales.transactions (client_id, id),
  CONSTRAINT alerts_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders (client_id, id),
  CONSTRAINT alerts_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers (client_id, id),
  CONSTRAINT alerts_subscription_fkey FOREIGN KEY (client_id, subscription_id) REFERENCES sales.subscriptions (client_id, id),
  CONSTRAINT alerts_mid_fkey FOREIGN KEY (client_id, mid_id) REFERENCES merchant.mids (client_id, id),
  CONSTRAINT alerts_source_account_fkey FOREIGN KEY (client_id, source_account_id)
    REFERENCES access.source_accounts (client_id, id),
  CONSTRAINT alerts_provider_alert_key UNIQUE (client_id, provider_code, provider_alert_id),
  CONSTRAINT alerts_alert_source_check CHECK (alert_source IN ('ethoca', 'cdrn', 'rdr', 'tc40', 'safe')),
  CONSTRAINT alerts_alert_type_check CHECK (alert_type IN ('fraud', 'dispute', 'fraud_report')),
  CONSTRAINT alerts_status_check CHECK (status IN ('new', 'in_progress', 'responded', 'expired', 'closed')),
  CONSTRAINT alerts_match_method_check CHECK (match_method IN (
    'provider_ref', 'arn', 'par', 'auth_amount_date', 'bin_last4_amount_date', 'descriptor')),
  CONSTRAINT alerts_match_status_check CHECK (match_status IN ('matched', 'unmatched', 'review')),
  CONSTRAINT alerts_origin_check CHECK (origin IN ('native', 'imported')),
  CONSTRAINT alerts_rdr_refund_check CHECK (NOT (is_refunded_by_network AND refund_transaction_id IS NOT NULL))
);
-- v4 §3: the same network alert is never stored twice
CREATE UNIQUE INDEX alerts_network_alert_key ON disputes.alerts (client_id, alert_source, network_alert_id)
  WHERE network_alert_id IS NOT NULL;
CREATE INDEX alerts_order_idx ON disputes.alerts (client_id, order_id);
CREATE INDEX alerts_open_idx ON disputes.alerts (client_id, respond_by) WHERE status IN ('new', 'in_progress');
CREATE TRIGGER set_updated_at BEFORE UPDATE ON disputes.alerts
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('disputes.alerts');

ALTER TABLE disputes.disputes ADD CONSTRAINT disputes_source_alert_fkey
  FOREIGN KEY (client_id, source_alert_id) REFERENCES disputes.alerts (client_id, id);

-- ---------- platform ----------

-- Finds our row from an outside id (a Sticky order number), and theirs from ours
CREATE TABLE platform.external_refs (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  source_account_id uuid NOT NULL,
  external_type text NOT NULL,
  external_id text NOT NULL,
  entity_type text NOT NULL,
  -- ref only (polymorphic)
  entity_id uuid NOT NULL,
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  last_payload_sha256 text,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT external_refs_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT external_refs_source_account_fkey FOREIGN KEY (client_id, source_account_id)
    REFERENCES access.source_accounts (client_id, id),
  CONSTRAINT external_refs_key UNIQUE (client_id, source_account_id, external_type, external_id, entity_type)
);
CREATE INDEX external_refs_entity_idx ON platform.external_refs (client_id, entity_type, entity_id);
CREATE INDEX external_refs_external_id_idx ON platform.external_refs (client_id, external_id);
SELECT platform.enable_client_rls('platform.external_refs');

CREATE TABLE platform.import_batches (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  source_account_id uuid NOT NULL,
  kind text NOT NULL,
  window_from timestamptz,
  window_to timestamptz,
  status text NOT NULL DEFAULT 'running',
  started_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  counts jsonb NOT NULL DEFAULT '{}',
  error text,
  created_by_user_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT import_batches_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT import_batches_source_account_fkey FOREIGN KEY (client_id, source_account_id)
    REFERENCES access.source_accounts (client_id, id),
  CONSTRAINT import_batches_kind_check CHECK (kind IN ('backfill', 'incremental', 'file_upload', 'webhook')),
  CONSTRAINT import_batches_status_check CHECK (status IN ('running', 'done', 'failed', 'cancelled'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.import_batches
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.import_batches');

-- Every record read from an outside CRM, kept as evidence. Insert-only.
CREATE TABLE platform.import_records (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  import_batch_id uuid NOT NULL,
  source_account_id uuid NOT NULL,
  external_type text NOT NULL,
  external_id text NOT NULL,
  -- card data stripped
  payload jsonb NOT NULL,
  payload_sha256 text NOT NULL,
  outcome text NOT NULL,
  error text,
  mapped_entities jsonb NOT NULL DEFAULT '{}',
  CONSTRAINT import_records_pkey PRIMARY KEY (client_id, id, received_at),
  CONSTRAINT import_records_batch_fkey FOREIGN KEY (client_id, import_batch_id)
    REFERENCES platform.import_batches (client_id, id),
  CONSTRAINT import_records_outcome_check CHECK (outcome IN ('applied', 'skipped_dup', 'rejected', 'error'))
) PARTITION BY RANGE (received_at);
CREATE TABLE platform.import_records_default PARTITION OF platform.import_records DEFAULT;
SELECT platform.create_monthly_partitions('platform.import_records', 3);
CREATE INDEX import_records_external_idx ON platform.import_records (client_id, source_account_id, external_type, external_id);
SELECT platform.make_insert_only('platform.import_records');
SELECT platform.enable_client_rls('platform.import_records');

CREATE TABLE platform.import_mappings (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  source_account_id uuid NOT NULL,
  map_type text NOT NULL,
  source_value text NOT NULL,
  -- e.g. Sticky campaign 339 -> {campaign_id, site_id, affiliate_id}
  target jsonb NOT NULL,
  status text NOT NULL DEFAULT 'proposed',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  version int NOT NULL DEFAULT 1,
  CONSTRAINT import_mappings_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT import_mappings_source_account_fkey FOREIGN KEY (client_id, source_account_id)
    REFERENCES access.source_accounts (client_id, id),
  CONSTRAINT import_mappings_key UNIQUE (client_id, source_account_id, map_type, source_value),
  CONSTRAINT import_mappings_map_type_check CHECK (map_type IN (
    'campaign', 'order_type', 'status', 'decline_text', 'gateway', 'product', 'tracking_slot', 'cancel_reason')),
  CONSTRAINT import_mappings_status_check CHECK (status IN ('proposed', 'approved', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.import_mappings
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.import_mappings');

-- Affiliate postbacks to send (plumbing, updated in place)
CREATE TABLE platform.postback_jobs (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  postback_config_id uuid NOT NULL,
  -- ref only (partitioned table)
  event_id uuid NOT NULL,
  event_occurred_at timestamptz NOT NULL,
  order_id uuid,
  prospect_id uuid,
  -- config + event type + click id, else root order: one postback per order chain
  dedupe_key text NOT NULL,
  status text NOT NULL DEFAULT 'pending',
  suppress_reason text,
  next_attempt_at timestamptz,
  attempt_count int NOT NULL DEFAULT 0,
  -- the full URL is in postback_attempts (v4 §8); this one hides {secret:...} values
  rendered_url_redacted text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT postback_jobs_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT postback_jobs_config_fkey FOREIGN KEY (client_id, postback_config_id)
    REFERENCES crm.postback_configs (client_id, id),
  CONSTRAINT postback_jobs_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders (client_id, id),
  CONSTRAINT postback_jobs_prospect_fkey FOREIGN KEY (client_id, prospect_id) REFERENCES crm.prospects (client_id, id),
  CONSTRAINT postback_jobs_dedupe_key UNIQUE (client_id, dedupe_key),
  CONSTRAINT postback_jobs_status_check CHECK (status IN ('pending', 'sent', 'failed', 'suppressed')),
  CONSTRAINT postback_jobs_suppress_check CHECK (
    (status = 'suppressed') = (suppress_reason IS NOT NULL)
    AND (suppress_reason IS NULL OR suppress_reason IN ('test', 'imported', 'duplicate', 'prepaid')))
);
CREATE INDEX postback_jobs_due_idx ON platform.postback_jobs (client_id, next_attempt_at) WHERE status = 'pending';
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.postback_jobs
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.postback_jobs');

-- Every postback try, with the full URL and answer (v4 §8). Insert-only.
CREATE TABLE platform.postback_attempts (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  attempted_at timestamptz NOT NULL DEFAULT now(),
  postback_job_id uuid NOT NULL,
  attempt_no int NOT NULL,
  method text NOT NULL,
  url text NOT NULL,
  request_headers jsonb NOT NULL DEFAULT '{}',
  request_body text,
  http_status int,
  response_headers jsonb,
  response_body text,
  latency_ms int,
  error text,
  CONSTRAINT postback_attempts_pkey PRIMARY KEY (client_id, id, attempted_at),
  CONSTRAINT postback_attempts_job_fkey FOREIGN KEY (client_id, postback_job_id)
    REFERENCES platform.postback_jobs (client_id, id)
) PARTITION BY RANGE (attempted_at);
CREATE TABLE platform.postback_attempts_default PARTITION OF platform.postback_attempts DEFAULT;
SELECT platform.create_monthly_partitions('platform.postback_attempts', 3);
SELECT platform.make_insert_only('platform.postback_attempts');
SELECT platform.enable_client_rls('platform.postback_attempts');

-- Each time a blocklist entry matched. Insert-only.
CREATE TABLE platform.blocklist_hits (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  blocklist_entry_id uuid NOT NULL,
  stage text NOT NULL,
  order_id uuid,
  prospect_id uuid,
  subscription_id uuid,
  customer_id uuid,
  outcome text NOT NULL,
  override_user_id uuid,
  CONSTRAINT blocklist_hits_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT blocklist_hits_entry_fkey FOREIGN KEY (client_id, blocklist_entry_id)
    REFERENCES crm.blocklist_entries (client_id, id),
  CONSTRAINT blocklist_hits_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders (client_id, id),
  CONSTRAINT blocklist_hits_prospect_fkey FOREIGN KEY (client_id, prospect_id) REFERENCES crm.prospects (client_id, id),
  CONSTRAINT blocklist_hits_subscription_fkey FOREIGN KEY (client_id, subscription_id)
    REFERENCES sales.subscriptions (client_id, id),
  CONSTRAINT blocklist_hits_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers (client_id, id),
  CONSTRAINT blocklist_hits_override_user_fkey FOREIGN KEY (client_id, override_user_id) REFERENCES access.users (client_id, id),
  CONSTRAINT blocklist_hits_stage_check CHECK (stage IN ('prospect', 'checkout', 'upsell', 'rebill', 'retry', 'manual_check')),
  CONSTRAINT blocklist_hits_outcome_check CHECK (outcome IN ('blocked', 'flagged', 'overridden'))
);
CREATE INDEX blocklist_hits_entry_idx ON platform.blocklist_hits (client_id, blocklist_entry_id, created_at);
SELECT platform.make_insert_only('platform.blocklist_hits');
SELECT platform.enable_client_rls('platform.blocklist_hits');

-- Our own orchestration: every background flow is a workflow run (plumbing, updated in place).
-- A money step is never re-run after a crash: it goes to unknown.
CREATE TABLE platform.workflow_runs (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  workflow_type text NOT NULL,
  workflow_version int NOT NULL DEFAULT 1,
  entity_type text NOT NULL,
  -- ref only (polymorphic)
  entity_id uuid NOT NULL,
  -- e.g. rebill:<subscription>:<cycle>
  dedupe_key text NOT NULL,
  status text NOT NULL DEFAULT 'pending',
  run_at timestamptz NOT NULL DEFAULT now(),
  current_step text,
  input jsonb NOT NULL DEFAULT '{}',
  locked_by text,
  locked_until timestamptz,
  error text,
  finished_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT workflow_runs_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT workflow_runs_dedupe_key UNIQUE (client_id, dedupe_key),
  CONSTRAINT workflow_runs_status_check CHECK (status IN ('pending', 'running', 'waiting', 'done', 'failed', 'cancelled'))
);
CREATE INDEX workflow_runs_due_idx ON platform.workflow_runs (client_id, status, run_at);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.workflow_runs
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.workflow_runs');

CREATE TABLE platform.workflow_steps (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  workflow_run_id uuid NOT NULL,
  step_name text NOT NULL,
  step_no int NOT NULL,
  status text NOT NULL DEFAULT 'pending',
  attempt_count int NOT NULL DEFAULT 0,
  is_money_step boolean NOT NULL DEFAULT false,
  -- ref only
  transaction_id uuid,
  output jsonb,
  error text,
  started_at timestamptz,
  finished_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT workflow_steps_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT workflow_steps_run_fkey FOREIGN KEY (client_id, workflow_run_id)
    REFERENCES platform.workflow_runs (client_id, id),
  CONSTRAINT workflow_steps_step_no_key UNIQUE (client_id, workflow_run_id, step_no),
  CONSTRAINT workflow_steps_status_check CHECK (status IN ('pending', 'running', 'done', 'failed', 'unknown', 'skipped')),
  -- a money step that crashed is unknown, never retried: only a non-money step may fail and run again
  CONSTRAINT workflow_steps_money_attempts_check CHECK (NOT is_money_step OR attempt_count <= 1)
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.workflow_steps
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.workflow_steps');

-- The analytics entry point: outside identities and signals nobody defined up front
CREATE TABLE platform.identity_links (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  namespace text NOT NULL,
  external_value text NOT NULL,
  customer_id uuid,
  prospect_id uuid,
  order_id uuid,
  affiliate_id uuid,
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  source text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT identity_links_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT identity_links_customer_fkey FOREIGN KEY (client_id, customer_id) REFERENCES crm.customers (client_id, id),
  CONSTRAINT identity_links_prospect_fkey FOREIGN KEY (client_id, prospect_id) REFERENCES crm.prospects (client_id, id),
  CONSTRAINT identity_links_order_fkey FOREIGN KEY (client_id, order_id) REFERENCES sales.orders (client_id, id),
  CONSTRAINT identity_links_affiliate_fkey FOREIGN KEY (client_id, affiliate_id) REFERENCES crm.affiliates (client_id, id),
  CONSTRAINT identity_links_key UNIQUE (client_id, namespace, external_value),
  CONSTRAINT identity_links_namespace_check CHECK (namespace ~ '^[a-z][a-z0-9_]*$'),
  CONSTRAINT identity_links_source_check CHECK (source IN ('checkout', 'api', 'import'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.identity_links
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
SELECT platform.enable_client_rls('platform.identity_links');

-- Registry of signal names: global rows (client_id null) and a client's own.
-- Same RLS shape as ref.reason_codes: global readable by all, own rows only by that client.
CREATE TABLE platform.signal_keys (
  id uuid NOT NULL,
  client_id bigint,
  key text NOT NULL,
  value_type text NOT NULL,
  unit text,
  -- read by Beast MCP
  description text NOT NULL,
  source_provider text,
  is_pii boolean NOT NULL DEFAULT false,
  -- copied onto the order's feed row
  is_feed_promoted boolean NOT NULL DEFAULT false,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT signal_keys_pkey PRIMARY KEY (id),
  CONSTRAINT signal_keys_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT signal_keys_key UNIQUE NULLS NOT DISTINCT (client_id, key),
  CONSTRAINT signal_keys_key_check CHECK (key ~ '^[a-z][a-z0-9_]*$'),
  CONSTRAINT signal_keys_value_type_check CHECK (value_type IN ('number', 'text', 'bool', 'json')),
  CONSTRAINT signal_keys_status_check CHECK (status IN ('active', 'inactive'))
);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON platform.signal_keys
  FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at();
ALTER TABLE platform.signal_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE platform.signal_keys FORCE ROW LEVEL SECURITY;
CREATE POLICY read_global_or_own ON platform.signal_keys FOR SELECT
  USING (client_id IS NULL OR client_id = (SELECT platform.current_client_id()));
CREATE POLICY write_own ON platform.signal_keys FOR INSERT
  WITH CHECK (client_id = (SELECT platform.current_client_id()));
CREATE POLICY update_own ON platform.signal_keys FOR UPDATE
  USING (client_id = (SELECT platform.current_client_id()))
  WITH CHECK (client_id = (SELECT platform.current_client_id()));

-- Signals: one observed value about a subject. Insert-only. Unknown keys are rejected (FK).
CREATE TABLE platform.signals (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  observed_at timestamptz NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  signal_key_id uuid NOT NULL,
  subject_type text NOT NULL,
  subject_id uuid,
  identity_namespace text,
  identity_value text,
  value_num numeric,
  value_text text,
  value_bool boolean,
  value_json jsonb,
  -- the sender's idempotency key; a resend must keep the same observed_at
  client_signal_id text,
  api_key_id uuid,
  CONSTRAINT signals_pkey PRIMARY KEY (client_id, id, observed_at),
  CONSTRAINT signals_key_fkey FOREIGN KEY (signal_key_id) REFERENCES platform.signal_keys (id),
  CONSTRAINT signals_client_signal_key UNIQUE (client_id, api_key_id, client_signal_id, observed_at),
  CONSTRAINT signals_subject_type_check CHECK (subject_type IN (
    'customer', 'prospect', 'order', 'transaction', 'affiliate', 'identity')),
  CONSTRAINT signals_subject_check CHECK (
    subject_id IS NOT NULL OR (identity_namespace IS NOT NULL AND identity_value IS NOT NULL)),
  CONSTRAINT signals_one_value_check CHECK (num_nonnulls(value_num, value_text, value_bool, value_json) = 1)
) PARTITION BY RANGE (observed_at);
CREATE TABLE platform.signals_default PARTITION OF platform.signals DEFAULT;
SELECT platform.create_monthly_partitions('platform.signals', 3);
CREATE INDEX signals_subject_idx ON platform.signals (client_id, subject_type, subject_id, observed_at);
SELECT platform.make_insert_only('platform.signals');
SELECT platform.enable_client_rls('platform.signals');

-- migrate:down
DROP TABLE platform.signals;
DROP TABLE platform.signal_keys;
DROP TABLE platform.identity_links;
DROP TABLE platform.workflow_steps;
DROP TABLE platform.workflow_runs;
DROP TABLE platform.blocklist_hits;
DROP TABLE platform.postback_attempts;
DROP TABLE platform.postback_jobs;
DROP TABLE platform.import_mappings;
DROP TABLE platform.import_records;
DROP TABLE platform.import_batches;
DROP TABLE platform.external_refs;
ALTER TABLE disputes.disputes DROP CONSTRAINT disputes_source_alert_fkey;
DROP TABLE disputes.alerts;
DROP TABLE disputes.dispute_updates;
DROP TABLE disputes.disputes;
DROP TABLE provider.sync_cursors;
DROP TABLE provider.settlement_batches;
DROP TABLE provider.provider_record_actions;
DROP TABLE provider.provider_records;
