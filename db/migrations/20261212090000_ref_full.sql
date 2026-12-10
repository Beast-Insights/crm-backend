-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- squawk-ignore-file constraint-missing-not-valid, adding-foreign-key-constraint, ban-drop-constraint
-- (Before launch: the tables altered here hold no live traffic, so adding a validated
-- constraint in one step locks nothing anyone waits on. After launch, use NOT VALID +
-- VALIDATE in separate migrations.)
-- SCHEMA-SPEC §1: the rest of ref. A new type is a new row here, never an ALTER TABLE.
-- Global tables (no client_id) except money_line_type_map, whose client_id is ref only.
-- Writes are revoked: these change by migration only.
-- squawk-ignore-file prefer-bigint-over-smallint

CREATE TABLE ref.payment_method_families (
  code text NOT NULL,
  name text NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT payment_method_families_pkey PRIMARY KEY (code)
);
INSERT INTO ref.payment_method_families (code, name) VALUES
  ('card', 'Card'),
  ('wallet', 'Wallet'),
  ('bank_debit', 'Bank debit'),
  ('bank_redirect', 'Bank redirect'),
  ('bank_transfer', 'Bank transfer'),
  ('real_time_payment', 'Real-time payment'),
  ('pay_later', 'Pay later'),
  ('crypto', 'Crypto'),
  ('voucher', 'Voucher'),
  ('gift_card', 'Gift card'),
  ('open_banking', 'Open banking'),
  ('mobile_payment', 'Mobile payment'),
  ('network_token', 'Network token');

CREATE TABLE ref.payment_method_types (
  code text NOT NULL,
  family text NOT NULL,
  name text NOT NULL,
  -- JSON Schema for crm.payment_methods.details and transactions.method_snapshot (app-validated)
  details_schema jsonb NOT NULL DEFAULT '{}',
  is_reusable boolean NOT NULL DEFAULT true,
  is_async boolean NOT NULL DEFAULT false,
  needs_mandate boolean NOT NULL DEFAULT false,
  supports_manual_capture boolean NOT NULL DEFAULT false,
  supports_partial_capture boolean NOT NULL DEFAULT false,
  supports_partial_refund boolean NOT NULL DEFAULT true,
  has_disputes boolean NOT NULL DEFAULT true,
  disputes_contestable boolean NOT NULL DEFAULT true,
  refund_window interval,
  return_window interval,
  default_retry_policy jsonb,
  beast_payment_type text,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT payment_method_types_pkey PRIMARY KEY (code),
  -- lets payment_methods and transactions carry (method_type, method_family) with one FK
  CONSTRAINT payment_method_types_code_family_key UNIQUE (code, family),
  CONSTRAINT payment_method_types_family_fkey FOREIGN KEY (family) REFERENCES ref.payment_method_families (code)
);
-- Launch is cards on NMI (v4 §4). Other types get rows (and details schemas) when we add them.
INSERT INTO ref.payment_method_types
  (code, family, name, supports_manual_capture, supports_partial_capture, beast_payment_type) VALUES
  ('card', 'card', 'Card', true, true, 'Credit Card');

CREATE TABLE ref.advice_codes (
  code text NOT NULL,
  description text NOT NULL,
  blocks_retry boolean NOT NULL DEFAULT false,
  min_wait interval,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT advice_codes_pkey PRIMARY KEY (code)
);
INSERT INTO ref.advice_codes (code, description, blocks_retry, min_wait) VALUES
  ('do_not_try_again', 'Never retry this card for this merchant', true, NULL),
  ('try_again_later', 'Retry later', false, '1 hour'),
  ('retry_after_1_hour', 'Retry after at least 1 hour', false, '1 hour'),
  ('retry_after_24_hours', 'Retry after at least 24 hours', false, '24 hours'),
  ('retry_after_2_days', 'Retry after at least 2 days', false, '2 days'),
  ('retry_after_4_days', 'Retry after at least 4 days', false, '4 days'),
  ('retry_after_6_days', 'Retry after at least 6 days', false, '6 days'),
  ('retry_after_8_days', 'Retry after at least 8 days', false, '8 days'),
  ('retry_after_10_days', 'Retry after at least 10 days', false, '10 days'),
  ('new_account_information_available', 'Get updated card details before retrying', true, NULL),
  ('update_payment_method', 'Ask the customer for another card', true, NULL),
  ('stop_recurring_payment', 'Stop recurring charges on this card', true, NULL),
  ('cancel_all_recurring', 'The cardholder cancelled all recurring payments', true, NULL),
  ('retry_with_authentication', 'Retry with 3D Secure', false, NULL),
  ('payment_cancellation', 'The cardholder stopped this payment', true, NULL),
  ('no_advice', 'The network gave no advice', false, NULL);

ALTER TABLE ref.decline_codes
  ADD COLUMN stops_mandate boolean NOT NULL DEFAULT false,
  ADD COLUMN default_min_wait interval;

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
  step_up_possible boolean NOT NULL DEFAULT false,
  normalized_value text,
  network_category smallint,
  min_wait interval,
  effective_on date NOT NULL DEFAULT '2026-01-01',
  ended_on date,
  source_url text,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT decline_code_map_pkey PRIMARY KEY (id),
  CONSTRAINT decline_code_map_key UNIQUE (provider_code, flow, code_type, raw_code, effective_on),
  -- provider_code is also 'visa' / 'mastercard' for network codes, so no FK to ref.providers
  CONSTRAINT decline_code_map_decline_code_fkey FOREIGN KEY (decline_code) REFERENCES ref.decline_codes (code),
  CONSTRAINT decline_code_map_advice_code_fkey FOREIGN KEY (advice_code) REFERENCES ref.advice_codes (code),
  CONSTRAINT decline_code_map_flow_check CHECK (flow IN ('auth', 'capture', 'refund', 'debit_return')),
  CONSTRAINT decline_code_map_code_type_check CHECK (code_type IN (
    'gateway_code', 'issuer_response', 'mac', 'ach_return', 'sepa_reason', 'avs', 'cvv')),
  CONSTRAINT decline_code_map_failure_source_check CHECK (failure_source IN (
    'issuer', 'gateway_rule', 'fraud_screen', 'provider_error', 'timeout', 'not_sent')),
  CONSTRAINT decline_code_map_decision_check CHECK (decision IN (
    'retry', 'do_not_retry', 'retry_with_3ds', 'update_method')),
  CONSTRAINT decline_code_map_normalized_value_check CHECK (normalized_value IN (
    'match', 'no_match', 'partial', 'unavailable', 'not_checked', 'not_provided')),
  CONSTRAINT decline_code_map_dates_check CHECK (ended_on IS NULL OR ended_on > effective_on)
);
-- What src/adapters/nmi/map-response.ts does today, as data (the adapter moves to reading it later)
INSERT INTO ref.decline_code_map (id, provider_code, flow, code_type, raw_code, raw_text, decline_code, failure_source, decision) VALUES
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '200', 'Transaction was declined by processor', 'generic_decline', 'issuer', 'retry'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '300', 'Transaction was rejected by gateway (duplicate)', 'duplicate_transaction', 'gateway_rule', 'do_not_retry'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '400', 'Transaction error returned by processor', 'provider_error', 'provider_error', 'do_not_retry');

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
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT retry_limits_pkey PRIMARY KEY (id),
  CONSTRAINT retry_limits_counts_check CHECK (counts IN ('attempts', 'declines')),
  CONSTRAINT retry_limits_max_count_check CHECK (max_count > 0)
);
-- Network caps are data, filled once the rules are confirmed (open question: retry ownership, v4 §5 Q2)

CREATE TABLE ref.event_types (
  code text NOT NULL,
  entity_type text NOT NULL,
  version int NOT NULL DEFAULT 1,
  description text NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT event_types_pkey PRIMARY KEY (code),
  CONSTRAINT event_types_code_check CHECK (code ~ '^[a-z_]+\.[a-z_]+$')
);
-- The registry of event names. platform.events has no FK to it yet: it is added once every
-- module's events are listed here (a missing row would fail a write).
INSERT INTO ref.event_types (code, entity_type, description) VALUES
  ('customer.created', 'customer', 'A customer was created'),
  ('customer.updated', 'customer', 'A customer''s details changed'),
  ('customer.blocked', 'customer', 'A customer was blocked'),
  ('customer.merged', 'customer', 'A customer was merged into another'),
  ('payment_method.added', 'payment_method', 'A card was saved on a customer'),
  ('payment_method.updated', 'payment_method', 'A saved card changed (expiry, status)'),
  ('note.added', 'note', 'A note was added'),
  ('order.created', 'order', 'An order was created'),
  ('order.approved', 'order', 'An order was paid'),
  ('order.declined', 'order', 'An order''s payment was declined'),
  ('order.failed', 'order', 'An order could not be charged'),
  ('order.rejected', 'order', 'An order was refused before charging'),
  ('order.updated', 'order', 'An order changed'),
  ('transaction.approved', 'transaction', 'A charge was approved'),
  ('transaction.declined', 'transaction', 'A charge was declined'),
  ('transaction.failed', 'transaction', 'A charge failed before reaching the bank'),
  ('transaction.unknown', 'transaction', 'A charge was sent and no answer came back'),
  ('refund.approved', 'transaction', 'A refund was accepted'),
  ('refund.declined', 'transaction', 'A refund was refused'),
  ('refund.failed', 'transaction', 'A refund could not be sent'),
  ('void.approved', 'transaction', 'A void was accepted'),
  ('void.declined', 'transaction', 'A void was refused'),
  ('void.failed', 'transaction', 'A void could not be sent'),
  ('subscription.created', 'subscription', 'A subscription started'),
  ('subscription.paused', 'subscription', 'A subscription was paused'),
  ('subscription.restarted', 'subscription', 'A subscription was restarted'),
  ('subscription.cancelled', 'subscription', 'A subscription was cancelled'),
  ('subscription.date_changed', 'subscription', 'A subscription''s next bill date changed'),
  ('subscription.failed', 'subscription', 'A subscription stopped after failed rebills'),
  ('subscription.completed', 'subscription', 'A subscription reached its last cycle'),
  ('dispute.created', 'dispute', 'A chargeback was recorded'),
  ('dispute.updated', 'dispute', 'A chargeback moved to a new stage'),
  ('alert.created', 'alert', 'A pre-chargeback alert was recorded'),
  ('alert.updated', 'alert', 'An alert was responded to or closed'),
  ('affiliate.created', 'affiliate', 'An affiliate was added'),
  ('affiliate.updated', 'affiliate', 'An affiliate changed'),
  ('blocklist.added', 'blocklist_entry', 'A blocklist entry was added'),
  ('blocklist.removed', 'blocklist_entry', 'A blocklist entry was deactivated'),
  ('campaign.updated', 'campaign', 'A campaign changed'),
  ('product.updated', 'product', 'A product changed'),
  ('mid.updated', 'mid', 'A MID changed'),
  ('site.updated', 'site', 'A site changed'),
  ('user.invited', 'user', 'A team member was invited'),
  ('user.updated', 'user', 'A team member''s role or status changed');

CREATE TABLE ref.money_line_types (
  code text NOT NULL,
  name text NOT NULL,
  expected_sign smallint NOT NULL,
  balance_effect text NOT NULL,
  links_to text NOT NULL,
  beast_account_type text NOT NULL,
  beast_category text,
  beast_account_name text,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT money_line_types_pkey PRIMARY KEY (code),
  CONSTRAINT money_line_types_sign_check CHECK (expected_sign IN (-1, 0, 1)),
  CONSTRAINT money_line_types_balance_effect_check CHECK (balance_effect IN ('payable', 'reserve', 'risk_hold', 'none')),
  CONSTRAINT money_line_types_links_to_check CHECK (links_to IN ('transaction', 'dispute', 'alert', 'none'))
);
INSERT INTO ref.money_line_types (code, name, expected_sign, balance_effect, links_to, beast_account_type) VALUES
  ('sale', 'Sale', 1, 'payable', 'transaction', 'Gross Sale'),
  ('refund', 'Refund', -1, 'payable', 'transaction', 'Refund & CB'),
  ('chargeback', 'Chargeback', -1, 'payable', 'dispute', 'Refund & CB'),
  ('second_chargeback', 'Second chargeback', -1, 'payable', 'dispute', 'Refund & CB'),
  ('chargeback_reversal', 'Chargeback reversal', 1, 'payable', 'dispute', 'Refund & CB'),
  ('rdr_debit', 'RDR debit', -1, 'payable', 'alert', 'Refund & CB'),
  ('representment_credit', 'Representment credit', 1, 'payable', 'dispute', 'Refund & CB'),
  ('fee_interchange', 'Interchange fee', -1, 'payable', 'none', 'Processing & Other Fee'),
  ('fee_scheme', 'Scheme fee', -1, 'payable', 'none', 'Processing & Other Fee'),
  ('fee_processor', 'Processor fee', -1, 'payable', 'none', 'Processing & Other Fee'),
  ('fee_chargeback', 'Chargeback fee', -1, 'payable', 'dispute', 'Processing & Other Fee'),
  ('fee_monthly', 'Monthly fee', -1, 'payable', 'none', 'Processing & Other Fee'),
  ('fee_other', 'Other fee', -1, 'payable', 'none', 'Processing & Other Fee'),
  ('reserve_hold', 'Reserve hold', -1, 'reserve', 'none', 'Reserve Change'),
  ('reserve_release', 'Reserve release', 1, 'reserve', 'none', 'Reserve Change'),
  ('risk_hold', 'Risk hold', -1, 'risk_hold', 'none', 'Reserve Change'),
  ('risk_release', 'Risk release', 1, 'risk_hold', 'none', 'Reserve Change'),
  ('adjustment', 'Adjustment', 0, 'payable', 'none', 'Processing & Other Fee'),
  ('ach_return', 'ACH return', -1, 'payable', 'transaction', 'Refund & CB'),
  ('funding_unexplained', 'Unexplained funding difference', 0, 'payable', 'none', 'Processing & Other Fee');

CREATE TABLE ref.money_line_type_map (
  id uuid NOT NULL,
  -- null = every client; ref only (ref sits above access)
  client_id bigint,
  provider_code text NOT NULL,
  raw_type text NOT NULL,
  raw_subtype text,
  raw_description_pattern text,
  money_line_type text NOT NULL,
  sign_multiplier smallint NOT NULL DEFAULT 1,
  effective_on date NOT NULL,
  ended_on date,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT money_line_type_map_pkey PRIMARY KEY (id),
  CONSTRAINT money_line_type_map_key UNIQUE NULLS NOT DISTINCT
    (client_id, provider_code, raw_type, raw_subtype, raw_description_pattern, effective_on),
  CONSTRAINT money_line_type_map_type_fkey FOREIGN KEY (money_line_type) REFERENCES ref.money_line_types (code),
  CONSTRAINT money_line_type_map_sign_check CHECK (sign_multiplier IN (-1, 1))
);

CREATE TABLE ref.provider_currency_rules (
  provider_code text NOT NULL,
  currency text NOT NULL,
  api_exponent smallint NOT NULL,
  rounding_rule text,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT provider_currency_rules_pkey PRIMARY KEY (provider_code, currency),
  CONSTRAINT provider_currency_rules_provider_fkey FOREIGN KEY (provider_code) REFERENCES ref.providers (code),
  CONSTRAINT provider_currency_rules_currency_fkey FOREIGN KEY (currency) REFERENCES ref.currencies (code)
);

-- Providers the rest of the schema names (alerts, disputes, affiliates, outside CRMs)
INSERT INTO ref.providers (code, name, capabilities) VALUES
  ('ethoca', 'Ethoca', '{alert}'),
  ('verifi', 'Verifi', '{alert,dispute}'),
  ('rocketmetrics', 'RocketMetrics', '{dispute,alert}'),
  ('everflow', 'Everflow', '{affiliate_network}'),
  ('sticky', 'Sticky.io', '{crm}'),
  ('konnektive', 'Konnektive', '{crm}'),
  ('vrio', 'VRIO', '{crm}'),
  ('checkoutchamp', 'Checkout Champ', '{crm}'),
  ('posthog', 'PostHog', '{analytics}');

-- Cards' (method_type, method_family) now point at the type list
ALTER TABLE crm.payment_methods
  ADD CONSTRAINT payment_methods_method_type_fkey FOREIGN KEY (method_type, method_family)
  REFERENCES ref.payment_method_types (code, family);
ALTER TABLE sales.transactions
  ADD CONSTRAINT transactions_method_type_fkey FOREIGN KEY (method_type, method_family)
  REFERENCES ref.payment_method_types (code, family);

REVOKE INSERT, UPDATE ON ref.payment_method_families, ref.payment_method_types, ref.advice_codes,
  ref.decline_code_map, ref.retry_limits, ref.event_types, ref.money_line_types,
  ref.money_line_type_map, ref.provider_currency_rules FROM crm_app_rw, crm_app_worker;

-- migrate:down
ALTER TABLE sales.transactions DROP CONSTRAINT transactions_method_type_fkey;
ALTER TABLE crm.payment_methods DROP CONSTRAINT payment_methods_method_type_fkey;
DELETE FROM ref.providers WHERE code IN
  ('ethoca', 'verifi', 'rocketmetrics', 'everflow', 'sticky', 'konnektive', 'vrio', 'checkoutchamp', 'posthog');
DROP TABLE ref.provider_currency_rules;
DROP TABLE ref.money_line_type_map;
DROP TABLE ref.money_line_types;
DROP TABLE ref.event_types;
DROP TABLE ref.retry_limits;
DROP TABLE ref.decline_code_map;
ALTER TABLE ref.decline_codes DROP COLUMN default_min_wait, DROP COLUMN stops_mandate;
DROP TABLE ref.advice_codes;
DROP TABLE ref.payment_method_types;
DROP TABLE ref.payment_method_families;
