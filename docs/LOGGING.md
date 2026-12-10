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

## How to log (the code)

| You are…                    | Use                                                                                                                                                                           | What it writes                                                                                                           |
| --------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| Calling any outside service | `callProvider(db, ctx, { provider, operation, method, url, body })` in `src/platform/provider-http.ts`. `fetch` anywhere else fails lint                                      | `outbound_requests`, committed **before** the call; then the answer, or the timeout/network error, in `inbound_messages` |
| Receiving a webhook         | `logInboundMessage(db, { clientId: null, kind: 'webhook', signatureVerified, headers, remoteIp, body })` in `src/platform/provider-log.ts`, **before** checking the signature | `inbound_messages` (no client yet; app roles can't read it back, ops can)                                                |
| Handling an API call        | nothing: `src/api/middleware/request-log.ts` does it                                                                                                                          | `api_requests`                                                                                                           |
| Changing data               | `writeEvent(tx, ctx, …)` in the same transaction                                                                                                                              | `events`                                                                                                                 |

Notes:

- `callProvider` returns the answer **as sent** (not redacted) to the adapter; only the log copy is redacted.
- A `ProviderCallError` means the call may or may not have reached the provider. For a charge, the transaction goes to `unknown` and is resolved by a status query, never by sending it again.
- If writing the answer's log row fails, the answer is still returned and copied to the app log. A provider's answer is never lost.
- Credentials in a URL (`https://user:pass@…`, VGS proxy style) are sent as a Basic `Authorization` header and never stored.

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
