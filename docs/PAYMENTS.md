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
6. **Refund cap:** lock the sale row and check that refunded so far + this refund ≤ the sale amount.

## NMI sandbox facts (9 Dec 2026)

| Finding                                                                                                                                                             | Meaning for code                                                                                    |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| Duplicate check: same card + amount within 20 min is blocked (code 300 "Duplicate transaction"), even with a new `orderid` and on another MID. Declines don't count | Map it to its own decline code. After an `unknown`, it means the first charge probably went through |
| Sandbox approves expired cards, CVV and AVS mismatches                                                                                                              | Don't test decline logic on those. Use amount 0.50 for a decline                                    |
| Webhooks: header `Webhook-Signature: t=<nonce>,s=<sig>`, HMAC-SHA256 of `nonce.body`                                                                                | Verify before storing. Dedupe on `event_id`                                                         |
| Void works once, only before settlement                                                                                                                             | Then refund                                                                                         |
| `email` triggers NMI receipts                                                                                                                                       | Don't send it; receipts are off on live accounts                                                    |
