# Payments: rules and sandbox findings

Read this before touching orders, refunds, the resolver or subscriptions.
Full results: `beast-crm-docs` → `SCHEMA-V4-CHANGES.md` and the `crm-spikes` repo (`SPIKE-RESULTS.md`).

## The flow

```
checkout → VGS inbound route (card → tok_ aliases) → our API → VGS card API (BIN, brand, fingerprint)
        → Beast routing (which MID) → VGS outbound route (aliases → real values) → NMI transact.php
```

Our API and database only ever see aliases. Every card-taking endpoint **rejects** any card field that isn't a `tok_` alias, because a VGS filter that doesn't match lets the raw card through.

## Rules that are never broken

1. **Never charge twice.** A charge with no answer is `unknown`. It is never sent again, on any MID, until the resolver finds it in NMI (`query.php?order_id=<our transaction id>`).
2. **Our transaction id is NMI's `orderid`**, for sales **and** refunds and voids. Without its own `orderid`, a refund is filed under the sale's id.
3. **The CVV is never stored.** `tok_cvv` lives only in memory for the checkout request. VGS drops it after about 1 hour. After that, leave `cvv` out; never send an expired alias.
4. **Retries on another MID send no CVV** until our PCI assessor (QSA) confirms reuse is allowed.
5. **Rebills and other merchant-initiated charges** send `initiated_by=merchant`, `stored_credential_indicator=used` and `initial_transaction_id=<first sale's NMI id>`, and no CVV. NMI returns no network transaction id, so the anchor is NMI's id per NMI account.
6. **Refund cap:** lock the sale row and check that refunded so far + this refund ≤ the sale amount. A refund or void whose result is `unknown` still counts.
7. **An answer we can't read is no answer.** If NMI's reply has no `response` of 1, 2 or 3, the payment is `unknown` (202), never `failed`: a void we once misread as failed had in fact gone through.

## Upsells

`POST /v1/orders/{id}/upsells` charges the order's **saved card** (its stored alias, the same one the first sale sent) on the **first sale's MID**:

- `initiated_by=customer`, `stored_credential_indicator=used`, `initial_transaction_id=<first sale's NMI id>`, **no CVV**; `charge_role=upsell`, `cof_type=cit_stored`.
- Only on an `approved` order. A decline fails only the item; the order stays approved. **No cascade.**
- A paid upsell adds to the order's total. The order's refund/void status is worked out across **all** its sales: `voided` only if every sale was voided, `refunded` only if every sale was taken back in full, else `partially_refunded`.

## Blocklist

Checked **before every charge** (checkout and upsell), in the same database transaction that writes the order or item, so it costs no extra round trip.

| Entry action                     | What happens                                                                                                                                                                             |
| -------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `block`                          | Checkout: order `rejected`, item `cancelled`. Upsell: the item `cancelled`, the order unchanged. **Nothing is sent.** A `blocklist_hits` row (`blocked`) and a `blocklist.blocked` event |
| `review`                         | The charge goes ahead; the hit is recorded as `flagged` (`blocklist.flagged`)                                                                                                            |
| A customer with status `blocked` | Refused like a `block` entry                                                                                                                                                             |

An entry applies when it is active (`deactivated_at` empty), its `applies_to` holds the charge (`straight_sale` or `initial` at checkout, `upsell`), and its scope is `all`, the order's campaign or the product. How values are stored in `value_normalized`, and matched:

| `match_type`                  | Stored as                                                                                                                |
| ----------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| `email` / `email_domain`      | lower-case address / the part after `@`                                                                                  |
| `phone`                       | E.164 (`+15125550199`); a US/CA number without `+1` gets it                                                              |
| `ip` / `ip_range`             | Postgres `host(inet)` / `ip_range` (cidr)                                                                                |
| `card_fingerprint`            | the vault's fingerprint, with `fingerprint_scope = 'vgs'`                                                                |
| `card_bin` / `card_bin_range` | a 6–8 digit prefix / `bin_from` to `bin_to`, same length                                                                 |
| `card_bin_last4`              | `<first 6 digits>:<last 4>`                                                                                              |
| `address_hash`                | sha256 of line1, line2, city, region, postal code and country, each trimmed, lower-case, single spaces, joined with `\|` |
| `customer`                    | `customer_id`                                                                                                            |

Rejected orders have no transaction, so they are never counted as attempts (SCHEMA-SPEC, approval rates). Reasons: `ref.reason_codes` category `blocklist` (`fraud`, `chargeback`, `excessive_refunds`, `customer_request`, `abuse`, `other`).

## The status checker (resolver)

A worker job (`payment-status`, every minute) for payments still waiting for an answer. It **only reads** NMI (`query.php`) and **never sends money again**.

| Waiting payment                                                                         | Checked after                            | How NMI is asked                                                                                                  |
| --------------------------------------------------------------------------------------- | ---------------------------------------- | ----------------------------------------------------------------------------------------------------------------- |
| `unknown`: sent, no answer                                                              | 1 min                                    | sale, refund: `order_id` = our transaction id                                                                     |
| `pending`: written, result never recorded (e.g. the database failed after NMI answered) | 5 min (past the longest live call, 45 s) | void: `transaction_id` = the **sale's** NMI id. A void is an action on the sale's record, not a record of its own |

| NMI says                                                     | We record                                                                                                                                                                    |
| ------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| One record, with the action                                  | Its result, mapped like a live answer (`resolved_by = reconciliation`). The order follows: approved, declined, refunded, voided. A declined sale is **never cascaded** later |
| Nothing, for under 30 min                                    | Nothing yet; asked again next minute                                                                                                                                         |
| Nothing, after 30 min                                        | `failed`, `failure_source = not_sent`: it never reached NMI. A refund's amount is freed again                                                                                |
| Two records for one id, or a void of a sale NMI doesn't have | Nothing: logged as "needs review" for a person                                                                                                                               |
| An error, or an answer it can't read                         | Nothing; asked again                                                                                                                                                         |

Only a row still `pending` or `unknown` is changed, so a late live answer and the checker never both record a result. Payments already recorded wrongly (sandbox order 100003, before the parser fix) are not its job: that is the provider sync, below.

## Provider sync

Every 5 minutes (worker job `provider-sync`) and per NMI account, the sync reads **NMI's own records** for every action since its last run, stores them, and compares them with our payments. Read-only at NMI: it never sends money. Code: `src/modules/provider-sync/`.

- **Window:** NMI's date range returns every record with **any** action dated in it, so a void, refund or settlement days later brings the sale back. Each run reads from the cursor (`provider.sync_cursors.last_modified_until`) minus 15 minutes of overlap, to a minute ago, 500 records a page. A new account starts 3 days back. The cursor moves on only when every record in the window was read and stored; otherwise the next run reads the same window again (storing is idempotent).
- **Stored:** one `provider.provider_records` row per NMI transaction (status, processor, amount, card BIN and last 4, auth code) and its actions in `provider.provider_record_actions`, insert-only, amounts signed as NMI reports them (a refund is negative).
- **Matched** to our sale or refund by NMI's id, else by the `order_id` we sent. A void rewrites the sale's `order_id` at NMI (facts below), so an `order_id` that is one of our voids means that void's sale.

| NMI says                                        | We recorded                  | The sync                                                                  |
| ----------------------------------------------- | ---------------------------- | ------------------------------------------------------------------------- |
| The same (approved, or not approved)            | anything final               | `matched`                                                                 |
| Approved                                        | declined or failed           | adds a **correction** (below); `matched`                                  |
| Not approved                                    | approved                     | **a person decides**: `mismatch`, event `provider_record.mismatch` (once) |
| Amounts differ                                  |                              | a person decides                                                          |
| anything                                        | still `pending` or `unknown` | nothing: that is the status checker's                                     |
| A record we never sent (made in the NMI portal) |                              | stored, `unmatched`                                                       |

**Which void:** NMI voids a sale at most once and doesn't say which of our requests it was. It is the one of our voids made at most 5 minutes before NMI's void (ours are written before they are sent; NMI's dates are whole seconds, UTC). If none or more than one fits, a person decides.

**Corrections.** A payment's final status never changes (a database rule), so the wrong row stays exactly as recorded. The sync adds a **new row** with NMI's result (`source = 'reconciliation'`, `resolved_by = 'sync'`, `corrects_transaction_id` = the wrong row; at most one per row), writes `transaction.corrected`, and the order follows as it would have on a live answer: a voided or refunded sale updates the order (order 100003 becomes `voided`); a sale makes the order paid, or the upsell item paid. The API shows it as a transaction with `corrects` set. A correction is never made when:

- **we** say approved and NMI doesn't (money we think we have: a person checks);
- it would take back more than the sale (the refund cap);
- it shows a cascade charged on two MIDs: the correction is recorded (it happened) and a person refunds one (`provider_record.mismatch`, "charged twice").

## NMI webhooks

`POST /v1/webhooks/nmi/{client id}/{token}` (not in the public API docs). NMI calls it when something happens to a transaction. Code: `src/modules/provider-sync/router.ts` and `receiveNmiWebhook`.

- **Who it is:** no API key. The random `webhook_token` in the URL finds the NMI account (within the client in the URL); NMI's signature proves the message: header `Webhook-Signature: t=<nonce>,s=<hex>`, HMAC-SHA256 of `<nonce>.<raw body>` with the account's signing key (`webhook_secret_ref`, e.g. `env:NMI_SANDBOX_WEBHOOK_SIGNING_KEY`). Checked in constant time, over the raw bytes (the route is mounted before JSON parsing).
- **Logged first:** every message, signed or not, goes to `platform.inbound_messages` (`kind = 'webhook'`, `signature_verified`). An unknown URL is stored with no client (only ops can read it) and answered 404; a bad signature 401.
- **Repeats:** `platform.inbound_receipts`, unique on NMI's `event_id`: a repeated event is answered 200 and not processed again.
- **What it does:** **nothing based on what the message says.** It reads that transaction from NMI's Query API (`event_body.transaction_id`) and matches it exactly as the provider sync does (corrections, review). So a webhook only makes the sync faster; a lost one changes nothing, because the sync reads everything every 5 minutes.
- **Failures:** if NMI's Query API fails while we process, the receipt is `failed` and we still answer 200: the sync catches up, so NMI isn't asked to resend.

Set up per NMI account: the seed (`npm run db:seed`) gives the demo account a token and prints the URL path; in the NMI portal, Developer > Webhooks: that URL on the API host, the events, and the secret key into `.env`.

## NMI sandbox facts (9 Dec 2026)

| Finding                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     | Meaning for code                                                                                                                                                                                                              |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Duplicate check: same card + amount within 20 min is blocked (code 300 "Duplicate transaction"), even with a new `orderid` and on another MID. Declines don't count. **Since 11 Dec the sandbox merchant has "Include Order ID when performing Duplicate Transaction check"** (partner portal, Advanced Merchant Features, all processors): only the same card + amount + `orderid` is blocked, as "Duplicate order". `dup_seconds` (any value, 0 too) is refused on the sandbox processors | Map both texts to `duplicate_transaction`. Our `orderid` is our transaction id, so an upsell at the same price passes and only a resend of the same charge is blocked. **Every live merchant account needs the same setting** |
| Sandbox approves expired cards, CVV and AVS mismatches                                                                                                                                                                                                                                                                                                                                                                                                                                      | Don't test decline logic on those. Use amount 0.50 for a decline                                                                                                                                                              |
| Webhooks: header `Webhook-Signature: t=<nonce>,s=<sig>`, HMAC-SHA256 of `nonce.body`                                                                                                                                                                                                                                                                                                                                                                                                        | Verify before storing. Dedupe on `event_id`                                                                                                                                                                                   |
| Void works once, only before settlement                                                                                                                                                                                                                                                                                                                                                                                                                                                     | Then refund                                                                                                                                                                                                                   |
| A void (and a capture) answers with the **sale's** `transactionid`; so does a refused void. Refunds get a new id                                                                                                                                                                                                                                                                                                                                                                            | `provider_txn_id` is unique only per approved row and payment type                                                                                                                                                            |
| Answers are `text/html` `key=value&…`, with **unencoded spaces** (`responsetext=Transaction Void Successful`)                                                                                                                                                                                                                                                                                                                                                                               | The parser accepts spaces in values                                                                                                                                                                                           |
| A vault gives one card one alias, so the same card under two customers has the same token                                                                                                                                                                                                                                                                                                                                                                                                   | Card tokens are unique per saved card, not per client                                                                                                                                                                         |
| Query API (`query.php`) answers XML. Nothing found is an empty `<nm_response>`. Action `response_code`: 100 approved, 2xx bank decline, 3xx NMI rule, 4xx processor error                                                                                                                                                                                                                                                                                                                   | The status checker reads it (`src/adapters/nmi/query.ts`)                                                                                                                                                                     |
| (11 Dec) Sending a void, **even a refused one**, rewrites the sale record's `order_id` to the void's `orderid`                                                                                                                                                                                                                                                                                                                                                                              | After a void, find a sale by NMI's id, not by our id                                                                                                                                                                          |
| (11 Dec) Webhook body: `{ event_id, event_type, event_body }`, e.g. `transaction.sale.success`; `event_body` has `transaction_id`, `order_id`, `condition`, an `action` object, billing and shipping, and `card` with `cc_number` masked to first 6 + last 4, no CVV                                                                                                                                                                                                                        | We read only `event_id` and `event_body.transaction_id`; the rest is logged                                                                                                                                                   |
| (11 Dec) `start_date`/`end_date` (UTC, `YYYYMMDDhhmmss`) return every record with **any** action dated in the range; `date_search` is ignored. Paging: `result_limit`, `page_number` from 0                                                                                                                                                                                                                                                                                                 | The provider sync's window                                                                                                                                                                                                    |
| `email` triggers NMI receipts                                                                                                                                                                                                                                                                                                                                                                                                                                                               | Don't send it; receipts are off on live accounts                                                                                                                                                                              |
