# API design

**Every endpoint's request and response, field by field, with examples: `API-REFERENCE.md`.** Short rule list: `API-GUIDE.md`. Plain-language guide for clients: `CLIENT-GUIDE.md`. What we store, the fields and their labels: `DATA-MODEL.md`.

The contract every endpoint follows. Clients, affiliate networks and other partners build against it, so **a change that breaks it needs a new API version** (see Versioning). Endpoint details live in `openapi/openapi.yaml`, generated from the Zod schemas.

## 1. Hosts and access

| Host                                               | Use                                                                                                                               |
| -------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------- |
| `api.crm.beastinsights.com`                        | Live API                                                                                                                          |
| `api-sandbox.crm.beastinsights.com`                | Sandbox: test cards, NMI sandbox, no real money                                                                                   |
| Card host (VGS inbound route), one per environment | Only calls that carry card data (`POST /v1/orders`, later card updates). It swaps the card for aliases before the call reaches us |

- **Server to server only.** Keys never go in a browser or an app.
- **Keys:** `Authorization: Bearer sk_live_…` or `sk_test_…`. Sandbox keys work only on the sandbox host.

| Key kind   | Who                                                           | What it can reach                                                                                                              |
| ---------- | ------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| `client`   | The merchant's own systems (checkout, back office)            | What its scopes allow, for that client only                                                                                    |
| `partner`  | An affiliate network or agency acting for the client          | Only the resources named in its scopes; affiliate keys see only their own affiliate's orders, without customer contact details |
| `provider` | An outside service that sends us data (alerts, fraud signals) | Only its own inbound endpoints                                                                                                 |

- **Scopes** are `<resource>:read` or `<resource>:write`, e.g. `orders:write`, `refunds:write`, `customers:read`. A call without the scope gets `403`.
- **Rate limit:** per key. Over the limit → `429` with `Retry-After` (seconds).

## 2. Requests

- **Paths:** `/v1/<plural resource>`, `/v1/<resource>/{id}`. An action on a resource is a POST to a verb under it: `/v1/transactions/{id}/refund`. There are **no DELETE calls**: things are cancelled or deactivated.
- **Bodies:** JSON, `snake_case` fields. **Unknown fields are rejected** (`400`), so a typo is never silently dropped.
- **`Idempotency-Key` header: required on every POST.** A new value for each customer action (a UUID). The same key with the same body returns the first answer, marked `Idempotent-Replayed: true`, and nothing runs twice. The same key with a different body is `409 idempotency_conflict`. Keys last 7 days.
- **Money:** a string with the currency's decimals, `"54.04"`, with `currency: "USD"` on the same object. Never a number, never cents.
- **Times:** ISO 8601 in UTC, fields ending in `_at`. Calendar dates end in `_on` (`2026-12-15`).
- **Countries and currencies:** ISO codes (`US`, `USD`).
- **Your own data:** `metadata`, an object of up to 50 string keys and values. Stored and returned, never searched or used by us. _(Planned.)_

## 3. Responses

Every object has the same frame:

```json
{
  "object": "order",
  "id": "ord_01a25f1304a17506b96266ff3e8c8e22",
  "created_at": "2026-12-10T08:30:11.303Z",
  "...": "the object's own fields"
}
```

- **IDs** have a prefix that names the object (`ord_` + 32 hex). Treat them as opaque text: their format may change, their prefix won't. Inside the CRM they are UUIDs; `src/platform/public-id.ts` converts at the API edge (`idIn`, `idOut`, `toPublicId`). `order_no` / `customer_no` are the short numbers people read out on the phone.

| Prefix  | Object                | Prefix          | Object                             |
| ------- | --------------------- | --------------- | ---------------------------------- |
| `cus_`  | customer              | `txn_`          | transaction (charge, refund, void) |
| `pm_`   | payment method (card) | `sub_`          | subscription                       |
| `ord_`  | order                 | `cmp_`          | campaign                           |
| `oi_`   | order item            | `off_`          | offer                              |
| `prd_`  | product               | `aff_`          | affiliate                          |
| `evt_`  | event (webhooks)      | `addr_`         | address                            |
| `note_` | note                  | `usr_` / `key_` | user / API key (as an author)      |
| `mid_`  | MID                   | `stb_`          | settlement batch                   |

- **Related objects** are embedded as a short summary (an order carries `customer: {id, email, first_name, last_name}`); the full object is one GET away.
- **Statuses and other enums** are lowercase `snake_case` text. **New values can be added** without a new version, so integrations must handle a value they don't know (treat it as "other").
- **Lists:**

```json
{ "object": "list", "data": [ ... ], "has_more": true, "next_cursor": "c_…" }
```

`limit` (default 50, max 200) and `cursor` (the previous page's `next_cursor`). Newest first unless the endpoint says otherwise. _Built today: `limit` only; `has_more`/`next_cursor` come with paging (adding them is not breaking)._

- **Every response** carries a `Request-Id` header. Quote it to support.

## 4. Errors

**A decline is not an error.** If we processed the call, the answer is `2xx`; read the object's `status`.

```json
{
  "error": {
    "code": "OFFER_NOT_ALLOWED",
    "message": "This offer is not the main offer of the campaign",
    "details": { "field": "items.0.offer_id" },
    "request_id": "req_…"
  }
}
```

| HTTP | Meaning                                          | Example `code`                                                           | What to do                                 |
| ---- | ------------------------------------------------ | ------------------------------------------------------------------------ | ------------------------------------------ |
| 400  | A field is missing or wrong (`details` names it) | `VALIDATION_FAILED`, `CURRENCY_MISMATCH`                                 | Fix the request                            |
| 401  | No key, or a wrong one                           | `UNAUTHENTICATED`                                                        | Check the key                              |
| 403  | The key lacks the scope                          | `FORBIDDEN`                                                              | Ask for the scope                          |
| 404  | No such object (or not yours)                    | `ORDER_NOT_FOUND`                                                        |                                            |
| 409  | Idempotency or state conflict                    | `IDEMPOTENCY_CONFLICT`, `IDEMPOTENCY_IN_PROGRESS`, `REFUND_EXCEEDS_SALE` | Read `code`                                |
| 429  | Too many calls                                   | `RATE_LIMITED`                                                           | Wait `Retry-After` seconds                 |
| 5xx  | Our fault, or no answer                          | `INTERNAL_ERROR`                                                         | **Repeat with the same `Idempotency-Key`** |

`code` is a stable `UPPER_SNAKE` name. Integrations branch on `code`, never on `message`. For `VALIDATION_FAILED`, `details` is a list of `{ path, message }`.

## 5. Async results and webhooks

_Webhooks, signing and postbacks are planned (after the thin slice). Until then, read `GET /v1/orders/{id}` after a 202._

- **202** means "sent to the bank, result not known yet". **Do not charge again.** The webhook, or a GET of the object, gives the result.
- **Webhooks:** a POST to the client's HTTPS endpoint for each event it subscribed to:

```json
{
  "object": "event",
  "id": "evt_…",
  "type": "order.approved",
  "created_at": "…",
  "api_version": "2026-12-01",
  "data": { "object": { "object": "order", "id": "ord_…", "...": "…" } }
}
```

- Signed: `Beast-Signature: t=<unix time>,v1=<HMAC-SHA256 of "<t>.<body>">` with the endpoint's secret. Reject if the time is more than 5 minutes off.
- Delivered **at least once**, in no guaranteed order: deduplicate by `id`, and re-read the object when order matters.
- Answer `2xx` within 10 seconds. Failures retry with backoff for 3 days.
- Event names: `<object>.<what happened>`: `order.approved`, `order.declined`, `transaction.approved`, `refund.approved`, `subscription.cancelled`, …
- **Affiliate postbacks** (S2S pixels) are configured per affiliate and fire on `order.approved` and `refund.approved`. Every attempt is logged in full.

## 6. Versioning

_Built: `/v1` and the oasdiff check. Planned: per-key dated versions and `Beast-Version`._

- The path version (`/v1`) changes only for a redesign.
- Inside `/v1`, **breaking changes ship as a new dated version** (`2027-03-01`). Each key is pinned to the version it was created on; a `Beast-Version` header overrides it per call.
- **Not breaking** (no new version): new endpoints, new optional request fields, new response fields, new enum values, new event types.
- **Breaking:** removing or renaming a field, making a field required, changing a type or meaning. CI (`oasdiff`) blocks these on `/v1` without a new version.

## 7. Partners and integrations

- Each integration gets its **own key** with the narrowest scopes. Keys can be revoked one by one.
- **Affiliate networks:** `partner` keys scoped to `affiliate_orders:read`, plus postbacks. They see order id, status, amounts, product, sub ids and click id: **never** customer names, emails, addresses or cards.
- **Inbound providers** (alerts, chargebacks, fraud scores) post to `/v1/providers/<provider>/…` with their own key or signature; every message is stored as received.
- An integration that needs a field we don't expose asks for it; we add it as a new optional field (not breaking).

## 8. What is never in a request or response

- Full card numbers or CVVs. Cards appear as `{brand, last4, exp_month, exp_year, display_label: "Visa •4242"}`.
- How a MID was chosen (routing).
- Secrets, keys (after creation), passwords, 2FA codes.

## 9. Endpoint map

| Group               | Endpoints                                                                                                             | Status          |
| ------------------- | --------------------------------------------------------------------------------------------------------------------- | --------------- |
| Orders              | `POST /v1/orders`, `GET /v1/orders`, `GET /v1/orders/{id}`, `POST /v1/orders/{id}/upsells`; later `/payment-attempts` | built (sandbox) |
| Refunds and voids   | `POST /v1/transactions/{id}/refund`, `POST /v1/transactions/{id}/void`                                                | built (sandbox) |
| Customers           | `GET /v1/customers`, `GET /v1/customers/{id}`; later updates, block                                                   | built (read)    |
| Catalog             | `GET /v1/campaigns` (with offers and prices)                                                                          | built (read)    |
| Notes               | `POST /v1/notes`, `GET /v1/notes`                                                                                     | built           |
| Subscriptions       | list, get, cancel, pause, restart, change date                                                                        | M7              |
| Affiliates          | affiliates, sub ids, postbacks, `affiliate_orders`                                                                    | M9              |
| Webhooks            | `webhook_endpoints`, `events`                                                                                         | later           |
| Disputes and alerts | M10                                                                                                                   | later           |
