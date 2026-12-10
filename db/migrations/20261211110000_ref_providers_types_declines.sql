-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- SCHEMA-SPEC §1: the codes orders and transactions point at. Changed by migration only.
-- Thin slice for cards on NMI (SCHEMA-V4-CHANGES §4): other payment types come later.

CREATE TABLE ref.providers (
  code text NOT NULL,
  name text NOT NULL,
  capabilities text[] NOT NULL DEFAULT '{}',
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT providers_pkey PRIMARY KEY (code)
);
INSERT INTO ref.providers (code, name, capabilities) VALUES
  ('nmi', 'NMI', '{card_processing}'),
  ('vgs', 'Very Good Security', '{vault}');

CREATE TABLE ref.order_types (
  code text NOT NULL,
  name text NOT NULL,
  is_subscription boolean NOT NULL DEFAULT false,
  beast_sales_type text NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT order_types_pkey PRIMARY KEY (code)
);
INSERT INTO ref.order_types (code, name, is_subscription, beast_sales_type) VALUES
  ('straight_sale', 'Straight sale', false, 'Straight Sales'),
  ('trial', 'Trial', true, 'Initials'),
  ('subscription_initial', 'Subscription, first order', true, 'Initials'),
  ('rebill', 'Rebill', true, 'Rebills'),
  ('upsell_order', 'Upsell sold as its own order', false, 'Upsale');

CREATE TABLE ref.transaction_types (
  code text NOT NULL,
  name text NOT NULL,
  moves_money boolean NOT NULL,
  -- squawk-ignore prefer-bigint-over-smallint
  sign smallint NOT NULL,
  is_attempt boolean NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT transaction_types_pkey PRIMARY KEY (code),
  CONSTRAINT transaction_types_sign_check CHECK (sign IN (-1, 0, 1))
);
INSERT INTO ref.transaction_types (code, name, moves_money, sign, is_attempt) VALUES
  ('sale', 'Sale', true, 1, true),
  ('auth', 'Authorization', false, 0, true),
  ('capture', 'Capture', true, 1, false),
  ('void', 'Void', false, 0, false),
  ('expire', 'Authorization expired', false, 0, false),
  ('refund', 'Refund', true, -1, false),
  ('credit', 'Credit', true, -1, false),
  ('return', 'Return', true, -1, false),
  ('verify', 'Verify', false, 0, false);

-- Our own decline reasons. NMI's codes map onto these in src/adapters/nmi.
CREATE TABLE ref.decline_codes (
  code text NOT NULL,
  description text NOT NULL,
  category text NOT NULL,
  is_hard boolean NOT NULL DEFAULT false,
  is_retryable boolean NOT NULL DEFAULT true,
  needs_updated_card boolean NOT NULL DEFAULT false,
  beast_decline_group text,
  customer_message text,
  is_active boolean NOT NULL DEFAULT true,
  CONSTRAINT decline_codes_pkey PRIMARY KEY (code),
  CONSTRAINT decline_codes_category_check CHECK (category IN (
    'issuer_never', 'issuer_later', 'data_quality', 'generic', 'gateway_rule', 'fraud', 'system'))
);
INSERT INTO ref.decline_codes
  (code, description, category, is_hard, is_retryable, needs_updated_card, beast_decline_group, customer_message) VALUES
  ('generic_decline', 'The bank declined the charge', 'generic', false, true, false, 'Generic Decline',
   'Your bank declined the payment. Try another card.'),
  ('duplicate_transaction', 'NMI blocked the same card and amount within its duplicate window', 'gateway_rule', false, false, false, 'Duplicate',
   'This payment looks like a duplicate of one made a few minutes ago.'),
  ('invalid_card_data', 'The card number, expiry or CVV was not valid', 'data_quality', true, false, true, 'Invalid Card',
   'Check the card details and try again.'),
  ('provider_error', 'The payment provider returned an error', 'system', false, true, false, 'System Error',
   'The payment could not be processed. Try again in a few minutes.');

REVOKE INSERT, UPDATE ON ref.providers, ref.order_types, ref.transaction_types, ref.decline_codes
  FROM crm_app_rw, crm_app_worker;

-- migrate:down
DROP TABLE ref.decline_codes;
DROP TABLE ref.transaction_types;
DROP TABLE ref.order_types;
DROP TABLE ref.providers;
