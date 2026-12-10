# Logging

**Rule (Bhautik, 10 Dec):** every call and action, incoming and outgoing, is stored with every parameter, so anything can be rebuilt later.

| Flow                                                                    | Where                                                                                               |
| ----------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| Calls to our API (checkout, screens, partners), including rejected ones | `platform.api_requests`: method, path, query, headers, request body, response body, status, latency |
| Calls we make (NMI, routing, VGS card API, email)                       | `platform.outbound_requests` + the answer in `platform.inbound_messages`                            |
| Webhooks to us, including ones with a bad signature                     | `platform.inbound_messages` (+ `inbound_receipts` for dedupe)                                       |
| Webhooks we send to clients                                             | `platform.webhook_delivery_attempts`                                                                |
| Business changes                                                        | `platform.events` (before/after, actor, request id)                                                 |
| App logs                                                                | stdout (pino JSON) → Application Insights                                                           |

## Never written anywhere

All logging goes through `src/platform/redact.ts`, which is tested in `redact.test.ts`:

| Never logged                                                                                        | Stored instead        |
| --------------------------------------------------------------------------------------------------- | --------------------- |
| Raw card number or CVV (the request is also rejected)                                               | `[REJECTED_RAW_CARD]` |
| The CVV alias (`tok_…` in a cvv field)                                                              | `[CVV_ALIAS]`         |
| Authorization header, cookies, API keys, NMI security key, VGS/routing credentials, signing secrets | `[REDACTED]`          |
| Passwords, 2FA and recovery codes                                                                   | `[REDACTED]`          |

The card alias (`tok_…` in a card number field) **is** logged: it isn't card data, and it lets us rebuild a charge.

Partitions are archived to Azure Blob after 13 months and kept. Nothing is deleted without a tested restore.
