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

Only a row still `pending` or `unknown` is changed, so a late live answer and the checker never both record a result. Payments already recorded wrongly (sandbox order 100003, before the parser fix) are not its job: that is the provider sync, which compares NMI's records with ours.

## NMI sandbox facts (9 Dec 2026)

| Finding                                                                                                                                                                   | Meaning for code                                                                                    |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| Duplicate check: same card + amount within 20 min is blocked (code 300 "Duplicate transaction"), even with a new `orderid` and on another MID. Declines don't count       | Map it to its own decline code. After an `unknown`, it means the first charge probably went through |
| Sandbox approves expired cards, CVV and AVS mismatches                                                                                                                    | Don't test decline logic on those. Use amount 0.50 for a decline                                    |
| Webhooks: header `Webhook-Signature: t=<nonce>,s=<sig>`, HMAC-SHA256 of `nonce.body`                                                                                      | Verify before storing. Dedupe on `event_id`                                                         |
| Void works once, only before settlement                                                                                                                                   | Then refund                                                                                         |
| A void (and a capture) answers with the **sale's** `transactionid`; so does a refused void. Refunds get a new id                                                          | `provider_txn_id` is unique only per approved row and payment type                                  |
| Answers are `text/html` `key=value&…`, with **unencoded spaces** (`responsetext=Transaction Void Successful`)                                                             | The parser accepts spaces in values                                                                 |
| A vault gives one card one alias, so the same card under two customers has the same token                                                                                 | Card tokens are unique per saved card, not per client                                               |
| Query API (`query.php`) answers XML. Nothing found is an empty `<nm_response>`. Action `response_code`: 100 approved, 2xx bank decline, 3xx NMI rule, 4xx processor error | The status checker reads it (`src/adapters/nmi/query.ts`)                                           |
| `email` triggers NMI receipts                                                                                                                                             | Don't send it; receipts are off on live accounts                                                    |
