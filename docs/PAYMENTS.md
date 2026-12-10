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
