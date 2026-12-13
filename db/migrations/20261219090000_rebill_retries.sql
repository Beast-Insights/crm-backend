-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- Rebill retries (M7 step 4, docs/PAYMENTS.md "Rebill retries"). The CRM schedules them and
-- keeps to the card networks' limits; routing only picks the MID (decided 12 Dec).

-- 1. Declines told apart, so a retry is never sent where the bank said never.
INSERT INTO ref.decline_codes
  (code, description, category, is_hard, is_retryable, needs_updated_card, stops_mandate,
   default_min_wait, beast_decline_group, customer_message) VALUES
  ('do_not_honor', 'The bank declined without a reason (do not honor)', 'generic', false, true, false, false,
   NULL, 'Do Not Honor', 'Your bank declined the payment. Try another card.'),
  ('insufficient_funds', 'Not enough funds or credit', 'issuer_later', false, true, false, false,
   NULL, 'Insufficient Funds', 'Your card has insufficient funds. Try another card.'),
  ('over_limit', 'Over the card''s limit', 'issuer_later', false, true, false, false,
   NULL, 'Insufficient Funds', 'Your card is over its limit. Try another card.'),
  ('retry_later', 'The bank asked to retry in a few days', 'issuer_later', false, true, false, false,
   '3 days', 'Generic Decline', 'Your bank declined the payment. Try again in a few days.'),
  ('call_issuer', 'The bank asked the cardholder to call it', 'generic', false, true, false, false,
   NULL, 'Generic Decline', 'Your bank declined the payment. Please call your bank.'),
  ('transaction_not_allowed', 'This card can''t be used for this payment', 'issuer_never', true, false, false, false,
   NULL, 'Not Allowed', 'This card can''t be used for this payment. Try another card.'),
  ('invalid_account', 'No such card or issuer', 'issuer_never', true, false, true, false,
   NULL, 'Invalid Card', 'This card number isn''t valid. Try another card.'),
  ('expired_card', 'The card has expired', 'data_quality', true, false, true, false,
   NULL, 'Expired Card', 'Your card has expired. Try another card.'),
  ('update_card_data', 'The bank has newer card details', 'data_quality', true, false, true, false,
   NULL, 'Invalid Card', 'Your card details have changed. Enter them again.'),
  ('lost_or_stolen_card', 'Pick up, lost, stolen or fraudulent card', 'fraud', true, false, false, false,
   NULL, 'Lost/Stolen', 'Your bank declined the payment. Try another card.'),
  ('stop_recurring', 'The cardholder stopped recurring payments on this card', 'issuer_never', true, false, false, true,
   NULL, 'Stop Recurring', 'Your bank declined this recurring payment.');

-- NMI's response codes for a declined sale (response = 2), from NMI's Response Codes page.
-- src/adapters/nmi/map-response.ts holds the same map; it moves to reading this later.
INSERT INTO ref.decline_code_map
  (id, provider_code, flow, code_type, raw_code, raw_text, decline_code, failure_source, decision, source_url) VALUES
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '201', 'Do not honor.', 'do_not_honor', 'issuer', 'retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '202', 'Insufficient funds.', 'insufficient_funds', 'issuer', 'retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '203', 'Over limit.', 'over_limit', 'issuer', 'retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '204', 'Transaction not allowed.', 'transaction_not_allowed', 'issuer', 'do_not_retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '220', 'Incorrect payment information.', 'invalid_card_data', 'issuer', 'update_method', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '221', 'No such card issuer.', 'invalid_account', 'issuer', 'do_not_retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '222', 'No card number on file with issuer.', 'invalid_account', 'issuer', 'do_not_retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '223', 'Expired card.', 'expired_card', 'issuer', 'update_method', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '224', 'Invalid expiration date.', 'invalid_card_data', 'issuer', 'update_method', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '225', 'Invalid card security code.', 'invalid_card_data', 'issuer', 'update_method', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '240', 'Call issuer for further information.', 'call_issuer', 'issuer', 'retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '250', 'Pick up card.', 'lost_or_stolen_card', 'issuer', 'do_not_retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '251', 'Lost card.', 'lost_or_stolen_card', 'issuer', 'do_not_retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '252', 'Stolen card.', 'lost_or_stolen_card', 'issuer', 'do_not_retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '253', 'Fraudulent card.', 'lost_or_stolen_card', 'issuer', 'do_not_retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '260', 'Declined with further instructions available.', 'generic_decline', 'issuer', 'retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '261', 'Declined-Stop all recurring payments.', 'stop_recurring', 'issuer', 'do_not_retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '262', 'Declined-Stop this recurring program.', 'stop_recurring', 'issuer', 'do_not_retry', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '263', 'Declined-Update cardholder data available.', 'update_card_data', 'issuer', 'update_method', 'https://docs.nmi.com/reference/response-codes'),
  (gen_random_uuid(), 'nmi', 'auth', 'gateway_code', '264', 'Declined-Retry in a few days.', 'retry_later', 'issuer', 'retry', 'https://docs.nmi.com/reference/response-codes');

-- 2. The networks' retry limits, per card. Sources disagree on some numbers (Visa 15 or 20
-- reattempts in 30 days; Mastercard 35 in 30 days is from one processor's docs), so the lower
-- figure is used. Never-retry declines are refused before any count (decline_codes).
INSERT INTO ref.retry_limits (id, network, scope, applies_to_category, "window", max_count, counts, effective_on, source_url) VALUES
  (gen_random_uuid(), 'visa', 'card', NULL, '30 days', 15, 'declines', '2026-01-01',
   'https://usa.visa.com/content/dam/VCOM/global/support-legal/documents/updates-to-rules-for-declined-transaction-resubmission-and-use-of-authorization-response-codes.pdf'),
  (gen_random_uuid(), 'mastercard', 'card', NULL, '24 hours', 10, 'attempts', '2026-01-01',
   'https://developers.tabapay.com/docs/network-authorization-best-practices'),
  (gen_random_uuid(), 'mastercard', 'card', NULL, '30 days', 35, 'attempts', '2026-01-01',
   'https://developers.tabapay.com/docs/network-authorization-best-practices');

INSERT INTO ref.event_types (code, entity_type, description) VALUES
  ('subscription.retry_scheduled', 'subscription', 'A declined rebill will be tried again');

-- migrate:down
DELETE FROM ref.event_types WHERE code = 'subscription.retry_scheduled';
DELETE FROM ref.retry_limits WHERE effective_on = '2026-01-01' AND scope = 'card';
DELETE FROM ref.decline_code_map WHERE provider_code = 'nmi' AND raw_code IN
  ('201', '202', '203', '204', '220', '221', '222', '223', '224', '225', '240', '250', '251', '252', '253',
   '260', '261', '262', '263', '264');
DELETE FROM ref.decline_codes WHERE code IN
  ('do_not_honor', 'insufficient_funds', 'over_limit', 'retry_later', 'call_issuer', 'transaction_not_allowed',
   'invalid_account', 'expired_card', 'update_card_data', 'lost_or_stolen_card', 'stop_recurring');
