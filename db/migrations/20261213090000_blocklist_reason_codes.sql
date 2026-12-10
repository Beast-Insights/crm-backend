-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- Why a customer, card, email, … is on the blocklist. Every blocklist entry needs one
-- (category 'blocklist'), and none were seeded. Starting list; clients can add their own.
INSERT INTO ref.reason_codes (id, category, code, name) VALUES
  (gen_random_uuid(), 'blocklist', 'fraud', 'Fraud or suspected fraud'),
  (gen_random_uuid(), 'blocklist', 'chargeback', 'Filed a chargeback'),
  (gen_random_uuid(), 'blocklist', 'excessive_refunds', 'Too many refund requests'),
  (gen_random_uuid(), 'blocklist', 'customer_request', 'Asked not to be sold to again'),
  (gen_random_uuid(), 'blocklist', 'abuse', 'Abusive to staff'),
  (gen_random_uuid(), 'blocklist', 'other', 'Other');

-- migrate:down
DELETE FROM ref.reason_codes WHERE client_id IS NULL AND category = 'blocklist';
