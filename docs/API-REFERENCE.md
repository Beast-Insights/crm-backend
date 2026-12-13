# API reference

Every endpoint that is built today, with its request and response field by field, and real examples from the sandbox. The rules behind them (IDs, money, errors, versioning) are in `API-DESIGN.md`. The machine-readable contract is `openapi/openapi.yaml`, generated from the same schemas (`src/modules/*/schemas.ts`); when they disagree, the code wins and this file is fixed.

| Endpoint                              | What it does                                                 | Scope                 |
| ------------------------------------- | ------------------------------------------------------------ | --------------------- |
| `POST /v1/orders`                     | Create an order and charge the card                          | `orders:write`        |
| `GET /v1/orders`                      | Search orders                                                | `orders:read`         |
| `GET /v1/orders/{id}`                 | One order with its items and payments                        | `orders:read`         |
| `POST /v1/orders/{id}/upsells`        | Add an upsell to a paid order, charged on its saved card     | `orders:write`        |
| `POST /v1/transactions/{id}/refund`   | Refund a sale, in full or in part                            | `refunds:write`       |
| `POST /v1/transactions/{id}/void`     | Cancel a sale before it settles                              | `refunds:write`       |
| `GET /v1/customers`                   | Search customers                                             | `customers:read`      |
| `GET /v1/customers/{id}`              | One customer with addresses and saved cards                  | `customers:read`      |
| `GET /v1/campaigns`                   | Active campaigns with their offers and prices                | `catalog:read`        |
| `POST /v1/notes`                      | Add a note to a customer, order, subscription or transaction | `notes:write`         |
| `GET /v1/notes`                       | The notes on one record                                      | `notes:read`          |
| `GET /v1/settlement-batches`          | NMI's settlement batches, each checked against our payments  | `settlements:read`    |
| `GET /v1/settlement-batches/{id}`     | One batch with each payment settled in it                    | `settlements:read`    |
| `GET /v1/subscriptions`               | Subscriptions, newest first                                  | `subscriptions:read`  |
| `GET /v1/subscriptions/{id}`          | One subscription with its billing plan                       | `subscriptions:read`  |
| `POST /v1/subscriptions/{id}/cancel`  | Cancel: no more rebills                                      | `subscriptions:write` |
| `POST /v1/subscriptions/{id}/pause`   | Pause until resumed (by a call, or at `resume_at`)           | `subscriptions:write` |
| `POST /v1/subscriptions/{id}/resume`  | Resume a paused subscription                                 | `subscriptions:write` |
| `POST /v1/subscriptions/{id}/restart` | Restart a cancelled or failed subscription                   | `subscriptions:write` |

---

## 1. Every call

### Hosts

| Host                                                         | Use                                                                                                                                            |
| ------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| `https://api-sandbox.crm.beastinsights.com`                  | Sandbox: test cards, NMI sandbox, no real money                                                                                                |
| `https://api.crm.beastinsights.com`                          | Live                                                                                                                                           |
| The **card host** (one per environment, given at onboarding) | Only `POST /v1/orders`. You send the real card number and CVV here; the card vault swaps them for aliases (`tok_…`) before the call reaches us |

`POST /v1/orders` sent straight to the API host with a real card number is rejected (`400`): only aliases are accepted there.

### Request headers

| Header            | When       | Value                                                                                              |
| ----------------- | ---------- | -------------------------------------------------------------------------------------------------- |
| `Authorization`   | Always     | `Bearer sk_test_…` (sandbox) or `Bearer sk_live_…` (live). Server to server only                   |
| `Content-Type`    | POST       | `application/json`                                                                                 |
| `Idempotency-Key` | Every POST | A new UUID for each customer action. Repeat it, with the same body, when you retry the same action |

### Response headers

| Header                      | Meaning                                                                           |
| --------------------------- | --------------------------------------------------------------------------------- |
| `Request-Id`                | `req_…`. Quote it to support. Also in every error body                            |
| `Idempotent-Replayed: true` | This is the stored answer to an earlier call with the same key; nothing ran again |

### Field rules

- **Names:** `snake_case`. **Unknown fields are rejected** (`400 VALIDATION_FAILED`).
- **IDs:** a prefix plus 32 hex characters (`ord_01a25f7fb2de75b7861a6f217d3bf6ab`). Treat them as opaque text.
- **Money:** a decimal string with the currency's decimals (`"49.99"`), next to a `currency` (`"USD"`). Never a number.
- **Times:** ISO 8601 in UTC (`2026-12-10T10:28:57.814Z`).
- **Missing values** are `null` in responses; they are never left out.
- **Status values** may gain new values later: treat one you don't know as "other".

### Lists

```json
{ "object": "list", "data": [{ "...": "..." }] }
```

`limit` (1–200, default 50). Newest first. Paging (`has_more`, `next_cursor`) comes later and will be added without breaking anything.

### Errors

```json
{
  "error": {
    "code": "REFUND_EXCEEDS_SALE",
    "message": "At most 39.99 can still be refunded",
    "details": { "field": "amount" },
    "request_id": "req_01a25ff7698f7feda5ad07ad2729125b"
  }
}
```

Branch on `code`, never on `message`. A **decline is not an error**: the call succeeds and the order says `declined`. All codes are in section 7.

---

## 2. Orders

### `POST /v1/orders`: create an order and charge the card

Send it to the **card host**. One call does everything: finds or creates the customer (by email), saves the card, creates the order and charges it. If the bank declines, we may retry once on another payment account, automatically, unless the decline says never to retry (e.g. `lost_or_stolen_card`, `stop_recurring`, `expired_card`).

**Request body**

| Field                         | Type    | Required | Rules                              | Meaning                                                               |
| ----------------------------- | ------- | -------- | ---------------------------------- | --------------------------------------------------------------------- |
| `campaign_id`                 | id      | yes      | `cmp_…`                            | The campaign (funnel) the order is placed in                          |
| `currency`                    | string  | yes      | 3 letters; must be the campaign's  | The currency charged                                                  |
| `items`                       | array   | yes      | exactly 1 for now                  | What is bought                                                        |
| `items[].offer_id`            | id      | yes      | `off_…`; the campaign's main offer | The offer: product + price                                            |
| `items[].quantity`            | integer | no       | 1–10, default 1                    |                                                                       |
| `client_order_ref`            | string  | no       | up to 100                          | Your own order reference. Searchable                                  |
| `customer.email`              | string  | yes      | an email, up to 254                | The same email is always the same customer                            |
| `customer.first_name`         | string  | yes      | 1–100                              |                                                                       |
| `customer.last_name`          | string  | yes      | 1–100                              |                                                                       |
| `customer.phone`              | string  | no       | up to 30                           |                                                                       |
| `billing_address.line1`       | string  | yes      | 1–200                              |                                                                       |
| `billing_address.line2`       | string  | no       | up to 200                          |                                                                       |
| `billing_address.city`        | string  | yes      | 1–100                              |                                                                       |
| `billing_address.region`      | string  | no       | up to 100                          | State or province                                                     |
| `billing_address.postal_code` | string  | yes      | 1–20                               |                                                                       |
| `billing_address.country`     | string  | yes      | ISO 2 letters, `US`                |                                                                       |
| `payment.type`                | string  | yes      | `card`                             |                                                                       |
| `payment.card.number`         | string  | yes      | the real number on the card host   | Reaches us as an alias `tok_…`                                        |
| `payment.card.exp_month`      | integer | yes      | 1–12                               |                                                                       |
| `payment.card.exp_year`       | integer | yes      | 4 digits                           |                                                                       |
| `payment.card.cvv`            | string  | no       | the real code on the card host     | Used once, on the first try, and never stored                         |
| `context.ip`                  | string  | no       | IPv4 or IPv6                       | The customer's IP. Sent to the bank; helps approvals and fraud checks |
| `context.user_agent`          | string  | no       | up to 1000                         | The customer's browser                                                |
| `context.landing_url`         | string  | no       | up to 2000                         | The page the customer came in on                                      |
| `attribution.affiliate_ref`   | string  | no       | up to 100                          | The affiliate that sent the customer                                  |
| `attribution.sub_id`          | string  | no       | up to 200                          | The affiliate's sub id                                                |
| `attribution.click_id`        | string  | no       | up to 200                          | The click id, for postbacks                                           |

**Example request** (to the card host)

```http
POST /v1/orders
Authorization: Bearer sk_test_…
Idempotency-Key: 5f0c2a4e-8d1b-4a7e-9c33-2b6f1d0e7a91
Content-Type: application/json
```

```json
{
  "campaign_id": "cmp_01a25a53000070008000000000000300",
  "currency": "USD",
  "client_order_ref": "web-88213",
  "items": [{ "offer_id": "off_01a25a53000070008000000000000201", "quantity": 1 }],
  "customer": {
    "email": "jane@example.com",
    "first_name": "Jane",
    "last_name": "Doe",
    "phone": "+15125550100"
  },
  "billing_address": {
    "line1": "1 Test Street",
    "city": "Austin",
    "region": "TX",
    "postal_code": "78701",
    "country": "US"
  },
  "payment": {
    "type": "card",
    "card": { "number": "4111111111111111", "exp_month": 10, "exp_year": 2030, "cvv": "999" }
  },
  "context": {
    "ip": "203.0.113.7",
    "user_agent": "Mozilla/5.0 …",
    "landing_url": "https://shop.example.com/serum"
  },
  "attribution": { "affiliate_ref": "aff-42", "sub_id": "fb-summer", "click_id": "c-8812" }
}
```

**Responses**

| Status | Meaning                                                                                                                                                                                                                                                                                                                | Body                       |
| ------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------- |
| `201`  | We have the result. Read `status`: `approved`, `declined`, `failed`, or `rejected` (refused by the blocklist before anything was sent)                                                                                                                                                                                 | [Order](#order)            |
| `202`  | Sent to the bank, **no answer yet**. **Never charge again.** The order updates on its own within minutes; read it with `GET /v1/orders/{id}`                                                                                                                                                                           | [Order](#order), `pending` |
| `400`  | `VALIDATION_FAILED`, `CURRENCY_MISMATCH`, `OFFER_NOT_ALLOWED`, `IDEMPOTENCY_KEY_REQUIRED`                                                                                                                                                                                                                              | Error                      |
| `404`  | `CAMPAIGN_NOT_FOUND`                                                                                                                                                                                                                                                                                                   | Error                      |
| `409`  | `DUPLICATE_ORDER`: the same customer placed the same order (campaign and amount) moments ago, and it is pending or paid. Nothing was charged. `details.order_id` is the earlier order: show its result. `IDEMPOTENCY_CONFLICT` (same key, different body), `IDEMPOTENCY_IN_PROGRESS` (the first call is still running) | Error                      |
| `502`  | `CARD_LOOKUP_FAILED`: the card vault didn't answer. Nothing was charged; retry with the same key                                                                                                                                                                                                                       | Error                      |

What to show the customer: on `approved`, the thank-you page. On `declined`, `transactions[-1].customer_message`, and offer another card when `can_retry` is true; ask for new card details when `needs_new_card` is true. On `202`, "We're confirming your payment"; never a second "Pay" button.

**Example: approved** (`201`). The full object is the same as `GET /v1/orders/{id}` below, with one sale in `transactions`.

**Example: declined, then retried once on another account** (`201`, sandbox order 100002)

```json
{
  "object": "order",
  "id": "ord_01a25f81c2e77ea18dcd2e1f826d2f40",
  "order_no": 100002,
  "status": "declined",
  "currency": "USD",
  "total_amount": "0.50",
  "...": "…",
  "transactions": [
    {
      "object": "transaction",
      "id": "txn_01a25f81d27e7be59b43425827b713ca",
      "type": "sale",
      "status": "declined",
      "amount": "0.50",
      "attempt_no": 1,
      "retry_kind": null,
      "decline_code": "generic_decline",
      "customer_message": "Your bank declined the payment. Try another card.",
      "response_text": "DECLINE",
      "cvv": "M",
      "cvv_sent": true,
      "...": "…"
    },
    {
      "object": "transaction",
      "id": "txn_01a25f81ed74723e92ec8ff28a3fb417",
      "type": "sale",
      "status": "declined",
      "amount": "0.50",
      "attempt_no": 2,
      "retry_kind": "cascade",
      "decline_code": "generic_decline",
      "customer_message": "Your bank declined the payment. Try another card.",
      "cvv": null,
      "cvv_sent": false,
      "...": "…"
    }
  ],
  "can_retry": true,
  "needs_new_card": false
}
```

### `GET /v1/orders`: search orders

**Query**

| Parameter     | Type    | Rules                            | Meaning                                                              |
| ------------- | ------- | -------------------------------- | -------------------------------------------------------------------- |
| `q`           | string  | 1–200                            | An order number, a customer email or your `client_order_ref` (exact) |
| `customer_id` | id      | `cus_…`                          | One customer's orders                                                |
| `status`      | string  | an [order status](#order-status) |                                                                      |
| `limit`       | integer | 1–200, default 50                |                                                                      |

**Response** `200`: a list of [order summaries](#order-summary).

```json
{
  "object": "list",
  "data": [
    {
      "object": "order",
      "id": "ord_01a25f9bc8bc799b8ac3ba55070f0657",
      "order_no": 100008,
      "client_order_ref": null,
      "status": "approved",
      "currency": "USD",
      "total_amount": "49.99",
      "customer": {
        "id": "cus_…",
        "customer_no": "C1AA84109",
        "email": "jane@example.com",
        "first_name": "Jane",
        "last_name": "Doe"
      },
      "payment_method": {
        "id": "pm_…",
        "display_label": "Visa •1111",
        "brand": "visa",
        "last4": "1111",
        "exp_month": 10,
        "exp_year": 2030
      },
      "placed_at": "2026-12-10T11:00:13.000Z"
    }
  ]
}
```

### `GET /v1/orders/{id}`: one order

`id` is the order id (`ord_…`). **Response** `200`: the full [Order](#order). `404 ORDER_NOT_FOUND` if there is none, or it is another client's.

Example (sandbox order 100001: paid, then $10.00 refunded):

```json
{
  "object": "order",
  "id": "ord_01a25f7fb2de75b7861a6f217d3bf6ab",
  "order_no": 100001,
  "client_order_ref": null,
  "status": "partially_refunded",
  "currency": "USD",
  "campaign_id": "cmp_01a25a53000070008000000000000300",
  "subtotal_amount": "49.99",
  "shipping_amount": "0.00",
  "tax_amount": "0.00",
  "total_amount": "49.99",
  "customer": {
    "id": "cus_01a25f7fb49c7598844fdd592a8f631a",
    "customer_no": "C2A8F631A",
    "email": "jane@example.com",
    "first_name": "Jane",
    "last_name": "Doe"
  },
  "payment_method": {
    "id": "pm_01a25f7fb9217a93b388ed556457cb40",
    "display_label": "Visa •1111",
    "brand": "visa",
    "last4": "1111",
    "exp_month": 10,
    "exp_year": 2030
  },
  "billing_address": {
    "line1": "1 Test Street",
    "line2": null,
    "city": "Austin",
    "region": "TX",
    "postal_code": "78701",
    "country": "US"
  },
  "items": [
    {
      "id": "oi_01a25f7fbc517a87bbdfb95f0b29c690",
      "offer_id": "off_01a25a53000070008000000000000201",
      "product_name": "Glow Serum 30 ml",
      "role": "main",
      "status": "paid",
      "quantity": 1,
      "total_amount": "49.99"
    }
  ],
  "transactions": [
    {
      "object": "transaction",
      "id": "txn_01a25f7fc0be7604bc907f18f3665928",
      "type": "sale",
      "status": "approved",
      "amount": "49.99",
      "currency": "USD",
      "attempt_no": 1,
      "retry_kind": null,
      "parent_transaction_id": null,
      "corrects": null,
      "decline_code": null,
      "customer_message": null,
      "response_text": "SUCCESS",
      "auth_code": "123456",
      "avs": "N",
      "cvv": "M",
      "cvv_sent": true,
      "descriptor": "BEASTDEMO*SERUM",
      "refundable_amount": "39.99",
      "reason_code": null,
      "created_at": "2026-12-10T10:28:57.814Z"
    },
    {
      "object": "transaction",
      "id": "txn_01a25f86d031771ba005ae6e000b3524",
      "type": "refund",
      "status": "approved",
      "amount": "10.00",
      "currency": "USD",
      "attempt_no": 1,
      "retry_kind": null,
      "parent_transaction_id": "txn_01a25f7fc0be7604bc907f18f3665928",
      "corrects": null,
      "decline_code": null,
      "customer_message": null,
      "response_text": "SUCCESS",
      "auth_code": null,
      "avs": null,
      "cvv": null,
      "cvv_sent": false,
      "descriptor": null,
      "refundable_amount": null,
      "reason_code": "customer_request",
      "created_at": "2026-12-10T10:36:39.384Z"
    }
  ],
  "can_retry": false,
  "needs_new_card": false,
  "placed_at": "2026-12-10T10:28:54.263Z"
}
```

---

### `POST /v1/orders/{id}/upsells`: add an upsell

Charges an upsell offer on the **card already saved on the order**: send it to the API host, with no card details. It uses the same payment account as the first sale, sends no CVV (it is never kept after the first charge), and is linked to the first sale at NMI as a stored-card charge the customer started.

| Field      | Type    | Required | Rules                                                                                          |
| ---------- | ------- | -------- | ---------------------------------------------------------------------------------------------- |
| `offer_id` | id      | yes      | `off_…`; an **upsell** offer of the order's campaign (`role: "upsell"` in `GET /v1/campaigns`) |
| `quantity` | integer | no       | 1–10, default 1                                                                                |

```json
{ "offer_id": "off_01a25a53000070008000000000000202", "quantity": 1 }
```

**Responses**

| Status | Meaning                                                                                                                                                                                                     | Body            |
| ------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------- |
| `201`  | Processed. Read the **new item's** `status`: `paid` (added to `total_amount`), `failed` (declined; the order stays `approved`, nothing is retried), or `cancelled` (refused by the blocklist; nothing sent) | [Order](#order) |
| `202`  | Sent, no answer yet: the item stays `pending` and settles on its own. **Don't send it again**                                                                                                               | [Order](#order) |
| `400`  | `OFFER_NOT_ALLOWED` (not an upsell of this campaign), `VALIDATION_FAILED`                                                                                                                                   | Error           |
| `404`  | `ORDER_NOT_FOUND`                                                                                                                                                                                           | Error           |
| `409`  | `ORDER_NOT_PAID` (the order isn't `approved`), `CARD_NOT_USABLE` (the saved card was replaced or closed), `MID_UNAVAILABLE` (the order's payment account was turned off), idempotency codes                 | Error           |

The upsell is its own sale in `transactions` (`type: "sale"`), so it is refunded or voided on its own. Refunding only the upsell leaves the order `partially_refunded`.

---

## 3. Refunds and voids

Both act on a **sale** (`txn_…` of `type: "sale"`, `status: "approved"`) and answer with the whole order, which now holds the refund or void as a new transaction.

### `POST /v1/transactions/{id}/refund`

**Request body**

| Field         | Type   | Required | Rules                            | Meaning                              |
| ------------- | ------ | -------- | -------------------------------- | ------------------------------------ |
| `amount`      | money  | no       | more than 0, at most what's left | Default: everything not refunded yet |
| `reason_code` | string | yes      | a [refund reason](#reasons)      | Why. Shown in reports                |
| `note`        | string | no       | up to 2000                       | Free text for your team              |

```json
{ "amount": "10.00", "reason_code": "customer_request", "note": "Asked by phone" }
```

### `POST /v1/transactions/{id}/void`

Cancels the whole sale before it settles (usually the same day): nothing shows on the customer's statement. After settlement, refund instead.

| Field         | Type   | Required | Rules                     |
| ------------- | ------ | -------- | ------------------------- |
| `reason_code` | string | yes      | a [void reason](#reasons) |
| `note`        | string | no       | up to 2000                |

```json
{ "reason_code": "duplicate_charge" }
```

**Responses** (both)

| Status            | Meaning                                                                                                                                                                                                                                                                                               | Body                                             |
| ----------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------ |
| `201`             | Done. The order is `partially_refunded`, `refunded` or `voided`                                                                                                                                                                                                                                       | [Order](#order)                                  |
| `202`             | Sent, no answer yet. **Don't send it again**: it still counts against what can be refunded, and resolves on its own                                                                                                                                                                                   | [Order](#order)                                  |
| `400`             | `VALIDATION_FAILED`, `REASON_CODE_NOT_FOUND`, `INVALID_AMOUNT`                                                                                                                                                                                                                                        | Error                                            |
| `404`             | `TRANSACTION_NOT_FOUND`: no such sale, or another client's                                                                                                                                                                                                                                            | Error                                            |
| `ORDER_NOT_PAID`  | 409                                                                                                                                                                                                                                                                                                   | An upsell on an order that isn't `approved`      |                                  |
| `CARD_NOT_USABLE` | 409                                                                                                                                                                                                                                                                                                   | The order's saved card can't be charged any more | Take a new order with a new card |
| `MID_UNAVAILABLE` | 409                                                                                                                                                                                                                                                                                                   | The order's payment account is turned off        | Contact us                       |
| `409`             | `NOT_REFUNDABLE` (not an approved sale), `REFUND_EXCEEDS_SALE` (more than what's left), `NOT_VOIDABLE` (already refunded or voided, in full or in part), `REFUND_FAILED` / `VOID_FAILED` (the payment company refused; `message` says why, e.g. "Only transactions pending settlement can be voided") | Error                                            |

---

## 4. Customers

### `GET /v1/customers`: search customers

| Parameter | Type    | Rules             | Meaning                                                              |
| --------- | ------- | ----------------- | -------------------------------------------------------------------- |
| `q`       | string  | 1–200             | Email, phone, last name, the card's last 4 digits or customer number |
| `limit`   | integer | 1–200, default 50 |                                                                      |

**Response** `200`: a list of [customer summaries](#customer-summary).

### `GET /v1/customers/{id}`: one customer

**Response** `200`: the full [Customer](#customer). `404 CUSTOMER_NOT_FOUND`.

```json
{
  "object": "customer",
  "id": "cus_01a25f7fb49c7598844fdd592a8f631a",
  "customer_no": "C2A8F631A",
  "email": "jane@example.com",
  "first_name": "Jane",
  "last_name": "Doe",
  "phone": null,
  "status": "active",
  "created_at": "2026-12-10T10:28:54.263Z",
  "addresses": [
    {
      "id": "addr_01a25f7fb74772639e20cb7c6cce0175",
      "type": "billing",
      "line1": "1 Test Street",
      "line2": null,
      "city": "Austin",
      "region": "TX",
      "postal_code": "78701",
      "country": "US"
    }
  ],
  "payment_methods": [
    {
      "id": "pm_01a25f7fb9217a93b388ed556457cb40",
      "display_label": "Visa •1111",
      "brand": "visa",
      "last4": "1111",
      "exp_month": 10,
      "exp_year": 2030,
      "funding": "debit",
      "status": "active",
      "created_at": "2026-12-10T10:28:54.263Z"
    }
  ]
}
```

---

## 5. Catalog

### `GET /v1/campaigns`: active campaigns, offers and prices

No parameters. **Response** `200`: a list of [Campaigns](#campaign). Your checkout uses it to know which `campaign_id` and `offer_id` to send.

```json
{
  "object": "list",
  "data": [
    {
      "object": "campaign",
      "id": "cmp_01a25a53000070008000000000000300",
      "campaign_no": 1,
      "name": "Demo store",
      "currency": "USD",
      "offers": [
        {
          "offer_id": "off_01a25a53000070008000000000000201",
          "name": "Glow Serum, one-time",
          "role": "main",
          "position": 0,
          "product_name": "Glow Serum 30 ml",
          "price_amount": "49.99",
          "currency": "USD"
        }
      ]
    }
  ]
}
```

---

## 6. Notes

### `POST /v1/notes`: add a note

| Field         | Type   | Required | Rules                                                 |
| ------------- | ------ | -------- | ----------------------------------------------------- |
| `entity_type` | string | yes      | `customer`, `order`, `subscription` or `transaction`  |
| `entity_id`   | id     | yes      | the matching id: `cus_…`, `ord_…`, `sub_…` or `txn_…` |
| `body`        | string | yes      | 1–5000                                                |

```json
{
  "entity_type": "order",
  "entity_id": "ord_01a25f7fb2de75b7861a6f217d3bf6ab",
  "body": "Customer called about delivery"
}
```

**Responses:** `201` the [Note](#note). `400 VALIDATION_FAILED` (for example an `entity_id` that doesn't match `entity_type`). `404 CUSTOMER_NOT_FOUND`, `ORDER_NOT_FOUND`, `SUBSCRIPTION_NOT_FOUND` or `TRANSACTION_NOT_FOUND` (with `details.field` = `entity_id`) when there is no such record, or it is another client's.

### `GET /v1/notes`: the notes on one record

Query: `entity_type` and `entity_id`, both required. **Response** `200`: a list of [Notes](#note), newest first. The same `404`s as adding a note when the record doesn't exist.

```json
{
  "object": "list",
  "data": [
    {
      "object": "note",
      "id": "note_01a25ff0a1b27c3d8e4f5a6b7c8d9e0f",
      "entity_type": "order",
      "entity_id": "ord_01a25f7fb2de75b7861a6f217d3bf6ab",
      "body": "Customer called about delivery",
      "author": { "type": "api_key", "id": "key_01a25a53000070008000000000000101" },
      "created_at": "2026-12-10T12:01:44.120Z"
    }
  ]
}
```

---

## 6a. Settlement batches

A batch is the group of payments NMI settled together (at the processor's daily cut-off). The CRM builds it from NMI's records and checks it against our payments: `match_status` is `matched` when every settled payment is one of ours, approved, for the same amount, and the batch's net equals ours. Otherwise it is `mismatch`, and `problems` says why. Batches appear within minutes of NMI closing them.

> The NMI sandbox can't settle (its test accounts never close a batch), so the examples below come from the test suite's NMI, not the sandbox.

### `GET /v1/settlement-batches`: the batches, newest first

| Query          | Type       | Rules                                   |
| -------------- | ---------- | --------------------------------------- |
| `settled_from` | date       | `YYYY-MM-DD`, the day NMI settled (UTC) |
| `settled_to`   | date       |                                         |
| `mid_id`       | id `mid_…` |                                         |
| `match_status` | string     | `matched` or `mismatch`                 |
| `limit`        | integer    | 1–200, default 50                       |

**Response** `200`: a list of [Settlement batches](#settlement-batch).

### `GET /v1/settlement-batches/{id}`: one batch and its payments

**Response** `200`: the [Settlement batch](#settlement-batch) with `items`, one per payment NMI settled in it. `404 SETTLEMENT_BATCH_NOT_FOUND` if there is none, or it is another client's.

```json
{
  "object": "settlement_batch",
  "id": "stb_01a2652c9d1e7f30a8b45c6d7e8f9012",
  "provider": "nmi",
  "batch_ref": "4412",
  "mid_id": "mid_01a25a53000070008000000000000401",
  "processor_id": "ccprocessora",
  "settled_on": "2026-12-12",
  "currency": "USD",
  "txn_count": 3,
  "gross_amount": "99.98",
  "refund_amount": "10.00",
  "net_amount": "89.98",
  "our_net_amount": "89.98",
  "match_status": "matched",
  "problems": [],
  "checked_at": "2026-12-12T01:05:12.300Z",
  "items": [
    {
      "provider_txn_id": "12918954211",
      "type": "sale",
      "amount": "49.99",
      "settled_at": "2026-12-12T01:00:03.000Z",
      "transaction_id": "txn_01a264bc98907271ab1e03156bc56b40",
      "order_id": "ord_01a264bc98907271ab1e03156bc56b39",
      "match_status": "matched"
    }
  ]
}
```

---

## 6b. Subscriptions

A subscription starts when the first order of a recurring offer is paid (at checkout, or later when NMI turns out to have approved it). That order is cycle 0. The next bill is the paid time plus cycle 0's days, at the next cycle's price times the quantity. The offer's cycles are frozen into the subscription (`billing_plan`), so later price changes don't affect existing subscribers. A one-time offer, or an offer with no cycle after the first, starts nothing.

**Rebills.** When `next_bill_at` comes, the CRM bills the subscription on its saved card: a new order (`order_type` `rebill`) for that cycle, found with `GET /v1/orders?customer_id=…`. Paid: the subscription moves to that cycle and the next bill is scheduled (or it becomes `completed` after the last). Declined: it is tried again on the same order after 1, 3 and 5 days (4 attempts in all), while the decline allows it and the card networks' limits are kept; `retry` shows the attempt waiting and `next_bill_at` its time. Then, or after a decline that is never retried (e.g. `stop_recurring`, `lost_or_stolen_card`, `expired_card`), it becomes `failed`; restarting it bills the same cycle again.

### `GET /v1/subscriptions`: the subscriptions, newest first

| Query         | Type       | Rules                                                  |
| ------------- | ---------- | ------------------------------------------------------ |
| `customer_id` | id `cus_…` |                                                        |
| `status`      | string     | `active`, `paused`, `cancelled`, `failed`, `completed` |
| `limit`       | integer    | 1–200, default 50                                      |

**Response** `200`: a list of [Subscriptions](#subscription).

### `GET /v1/subscriptions/{id}`: one subscription

**Response** `200`: the [Subscription](#subscription). `404 SUBSCRIPTION_NOT_FOUND` if there is none, or it is another client's.

```json
{
  "object": "subscription",
  "id": "sub_01a2659f3c2b7d10a1b2c3d4e5f60718",
  "status": "active",
  "customer_id": "cus_01a2659f3a1e7c20b9a8c7d6e5f40312",
  "campaign_id": "cmp_01a25a53000070008000000000000300",
  "offer_id": "off_01a25a53000070008000000000000230",
  "origin_order_id": "ord_01a2659f3b0d7e30a7b6c5d4e3f20101",
  "payment_method_id": "pm_01a2659f3a9f7a40b5c4d3e2f1a01234",
  "quantity": 1,
  "current_cycle_no": 0,
  "next_bill_at": "2026-12-26T10:15:00.000Z",
  "next_amount": "49.99",
  "currency": "USD",
  "last_mid_id": "mid_01a25a53000070008000000000000401",
  "billing_plan": [
    {
      "cycle_no": 0,
      "price_amount": "4.95",
      "days_to_next": 14,
      "is_repeating": false,
      "is_trial": true
    },
    {
      "cycle_no": 1,
      "price_amount": "49.99",
      "days_to_next": 30,
      "is_repeating": true,
      "is_trial": false
    }
  ],
  "paused_at": null,
  "cancelled_at": null,
  "created_at": "2026-12-12T10:15:00.000Z"
}
```

### Changing a subscription

Each change answers `200` with the subscription as it is afterwards. A change that doesn't fit the status is `409 SUBSCRIPTION_STATE_CONFLICT`, with `details.status`. Two changes at the same moment are done one after the other; the second sees what the first did.

| From                         | Call      | To          |
| ---------------------------- | --------- | ----------- |
| `active`                     | `pause`   | `paused`    |
| `paused`                     | `resume`  | `active`    |
| `active`, `paused`, `failed` | `cancel`  | `cancelled` |
| `cancelled`, `failed`        | `restart` | `active`    |

`completed` is final. Reasons are the codes in §8 "Reasons" (category `cancel`, `pause`, `restart`); an unknown one is `400 REASON_CODE_NOT_FOUND`. Dates are ISO times from now to a year ahead.

**`POST /v1/subscriptions/{id}/cancel`**: `reason_code` (required), `cancelled_by` (`customer`, the default, or `agent`). Nothing more is billed: `next_bill_at` and `next_amount` become null.

**`POST /v1/subscriptions/{id}/pause`**: `reason_code` (required), `resume_at` (optional: when it resumes by itself; without it, paused until someone resumes it). The bill date is kept.

**`POST /v1/subscriptions/{id}/resume`**: `next_bill_at` (optional). The default is the bill date it had, or now if that passed while it was paused (the next rebill run then bills it).

**`POST /v1/subscriptions/{id}/restart`**: `reason_code` and `next_bill_at`, both required (restarting moves money, so the caller picks the date). It bills the cycle that would have come next, at the price frozen at purchase. A subscription with no cycle left to bill can't restart (`409`).

```json
POST /v1/subscriptions/sub_01a2659f3c2b7d10a1b2c3d4e5f60718/pause
{ "reason_code": "too_much_product", "resume_at": "2027-01-15T00:00:00Z" }
```

---

## 7. Objects

### Order

| Field              | Type                 | Meaning                                                                                           |
| ------------------ | -------------------- | ------------------------------------------------------------------------------------------------- |
| `object`           | `"order"`            |                                                                                                   |
| `id`               | id `ord_…`           |                                                                                                   |
| `order_no`         | integer              | The short number people read out: `100245`                                                        |
| `client_order_ref` | string, null         | Your reference, as sent                                                                           |
| `status`           | string               | [Order status](#order-status)                                                                     |
| `currency`         | string               |                                                                                                   |
| `campaign_id`      | id `cmp_…`           |                                                                                                   |
| `subtotal_amount`  | money                | Items                                                                                             |
| `shipping_amount`  | money                | `"0.00"` for now                                                                                  |
| `tax_amount`       | money                | `"0.00"` for now                                                                                  |
| `total_amount`     | money                | What is charged                                                                                   |
| `customer`         | object               | `id`, `customer_no`, `email`, `first_name`, `last_name`                                           |
| `payment_method`   | object, null         | The card of the last sale: `id`, `display_label`, `brand`, `last4`, `exp_month`, `exp_year`       |
| `billing_address`  | object, null         | As it was when the order was placed: `line1`, `line2`, `city`, `region`, `postal_code`, `country` |
| `items`            | array of Order item  |                                                                                                   |
| `transactions`     | array of Transaction | Every payment on the order, oldest first: sales (and retries), refunds, voids                     |
| `can_retry`        | boolean              | `true` when declined: the customer may try again (another card)                                   |
| `needs_new_card`   | boolean              | `true` when the card details were invalid: ask for them again                                     |
| `placed_at`        | time                 |                                                                                                   |

#### Order summary

What lists return: `object`, `id`, `order_no`, `client_order_ref`, `status`, `currency`, `total_amount`, `customer`, `payment_method`, `placed_at`.

#### Order item

| Field          | Type       | Meaning                                                                                    |
| -------------- | ---------- | ------------------------------------------------------------------------------------------ |
| `id`           | id `oi_…`  |                                                                                            |
| `offer_id`     | id `off_…` |                                                                                            |
| `product_name` | string     |                                                                                            |
| `role`         | string     | `main`, or `upsell` (added after the first purchase)                                       |
| `status`       | string     | `pending`, `paid`, `failed`, `refunded`, `cancelled` (voided, or refused by the blocklist) |
| `quantity`     | integer    |                                                                                            |
| `total_amount` | money      |                                                                                            |

### Transaction

One attempt to move money: a sale, a refund or a void.

| Field                   | Type            | Meaning                                                                                                                                                                                                                                     |
| ----------------------- | --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `object`                | `"transaction"` |                                                                                                                                                                                                                                             |
| `id`                    | id `txn_…`      | Use it to refund or void a sale                                                                                                                                                                                                             |
| `type`                  | string          | `sale`, `refund`, `void`                                                                                                                                                                                                                    |
| `status`                | string          | [Transaction status](#transaction-status)                                                                                                                                                                                                   |
| `amount`                | money           |                                                                                                                                                                                                                                             |
| `currency`              | string          |                                                                                                                                                                                                                                             |
| `attempt_no`            | integer         | 1 for the first try; 2 for the automatic retry on another account                                                                                                                                                                           |
| `retry_kind`            | string, null    | `cascade` for that automatic retry; otherwise `null`                                                                                                                                                                                        |
| `parent_transaction_id` | id, null        | For a refund or void: the sale it reverses                                                                                                                                                                                                  |
| `corrects`              | id, null        | Rarely set. Our record of a payment was wrong and NMI's own record shows the real result: this transaction states it, and the one it names keeps its original status. Read the order's `status` as usual; it already follows the correction |
| `decline_code`          | string, null    | Why it didn't go through ([decline codes](#decline-codes))                                                                                                                                                                                  |
| `customer_message`      | string, null    | Safe to show the customer                                                                                                                                                                                                                   |
| `response_text`         | string, null    | The payment company's own text (`SUCCESS`, `DECLINE`). For your team, not the customer                                                                                                                                                      |
| `auth_code`             | string, null    | The bank's approval code                                                                                                                                                                                                                    |
| `avs`                   | string, null    | The address check result, as the bank sent it (`Y`, `N`, `Z`, …)                                                                                                                                                                            |
| `cvv`                   | string, null    | The security code check: `M` matched, `N` didn't, `P` not checked, `S` should have been sent, `U` unavailable                                                                                                                               |
| `cvv_sent`              | boolean         | Whether the security code was sent on this try (only on the first)                                                                                                                                                                          |
| `descriptor`            | string, null    | The name on the customer's card statement                                                                                                                                                                                                   |
| `refundable_amount`     | money, null     | Sales only: what can still be refunded                                                                                                                                                                                                      |
| `reason_code`           | string, null    | Refunds and voids: the [reason](#reasons) given                                                                                                                                                                                             |
| `created_at`            | time            |                                                                                                                                                                                                                                             |

### Customer

| Field             | Type                    | Meaning                                          |
| ----------------- | ----------------------- | ------------------------------------------------ |
| `object`          | `"customer"`            |                                                  |
| `id`              | id `cus_…`              |                                                  |
| `customer_no`     | string                  | The short reference people read out: `C2A8F631A` |
| `email`           | string                  |                                                  |
| `first_name`      | string, null            |                                                  |
| `last_name`       | string, null            |                                                  |
| `phone`           | string, null            |                                                  |
| `status`          | string                  | `active`, `blocked`, `inactive`                  |
| `created_at`      | time                    |                                                  |
| `addresses`       | array of Address        | Full object only                                 |
| `payment_methods` | array of Payment method | Full object only                                 |

#### Customer summary

What lists return: everything above except `addresses` and `payment_methods`.

#### Address

`id` (`addr_…`), `type` (`billing` or `shipping`), `line1`, `line2`, `city`, `region`, `postal_code`, `country`.

#### Payment method

A saved card. Never the full number.

| Field           | Type         | Meaning                                                          |
| --------------- | ------------ | ---------------------------------------------------------------- |
| `id`            | id `pm_…`    |                                                                  |
| `display_label` | string       | `Visa •1111`                                                     |
| `brand`         | string       | `visa`, `mastercard`, `amex`, `discover`, …                      |
| `last4`         | string       |                                                                  |
| `exp_month`     | integer      |                                                                  |
| `exp_year`      | integer      |                                                                  |
| `funding`       | string, null | `credit`, `debit`, `prepaid`                                     |
| `status`        | string       | `active`, `expired`, `replaced`, `closed`, `revoked`, `inactive` |
| `created_at`    | time         |                                                                  |

### Campaign

| Field         | Type         | Meaning                                                                                              |
| ------------- | ------------ | ---------------------------------------------------------------------------------------------------- |
| `object`      | `"campaign"` |                                                                                                      |
| `id`          | id `cmp_…`   |                                                                                                      |
| `campaign_no` | integer      |                                                                                                      |
| `name`        | string       |                                                                                                      |
| `currency`    | string       | Orders in this campaign must use it                                                                  |
| `offers`      | array        | `offer_id`, `name`, `role` (`main`/`upsell`), `position`, `product_name`, `price_amount`, `currency` |

### Note

| Field         | Type        | Meaning                                                    |
| ------------- | ----------- | ---------------------------------------------------------- |
| `object`      | `"note"`    |                                                            |
| `id`          | id `note_…` |                                                            |
| `entity_type` | string      | `customer`, `order`, `subscription`, `transaction`         |
| `entity_id`   | id          | The record it's on                                         |
| `body`        | string      |                                                            |
| `author`      | object      | `type` (`user` or `api_key`) and `id` (`usr_…` or `key_…`) |
| `created_at`  | time        |                                                            |

### Settlement batch

| Field            | Type                 | Meaning                                                                                                                                                       |
| ---------------- | -------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `object`         | `"settlement_batch"` |                                                                                                                                                               |
| `id`             | id `stb_…`           |                                                                                                                                                               |
| `provider`       | `"nmi"`              |                                                                                                                                                               |
| `batch_ref`      | string               | NMI's batch id                                                                                                                                                |
| `mid_id`         | id `mid_…` or null   | The MID, when every payment in it is on one                                                                                                                   |
| `processor_id`   | string or null       | NMI's processor id for that MID                                                                                                                               |
| `settled_on`     | date                 | The day NMI settled it (UTC)                                                                                                                                  |
| `currency`       | string               |                                                                                                                                                               |
| `txn_count`      | integer              | Payments in the batch                                                                                                                                         |
| `gross_amount`   | money                | Sales settled                                                                                                                                                 |
| `refund_amount`  | money                | Refunds settled                                                                                                                                               |
| `net_amount`     | money                | Gross minus refunds, as NMI settled it                                                                                                                        |
| `our_net_amount` | money or null        | The same, from our payments                                                                                                                                   |
| `match_status`   | string               | `matched`, `mismatch` (see `problems`), `unchecked`                                                                                                           |
| `problems`       | array of strings     | Why it doesn't match, e.g. `"NMI 12918954211: not one of our payments"`                                                                                       |
| `checked_at`     | time or null         | When it was last checked                                                                                                                                      |
| `items`          | array                | Only on `GET /v1/settlement-batches/{id}`: `provider_txn_id`, `type` (`sale`, `refund`), `amount`, `settled_at`, `transaction_id`, `order_id`, `match_status` |

### Subscription

| Field                                                | Type                         | Meaning                                                                                                                     |
| ---------------------------------------------------- | ---------------------------- | --------------------------------------------------------------------------------------------------------------------------- |
| `object`                                             | `"subscription"`             |                                                                                                                             |
| `id`                                                 | id `sub_…`                   |                                                                                                                             |
| `status`                                             | string                       | `active`, `paused`, `cancelled`, `failed` (a rebill declined and won't be retried), `completed` (last cycle billed)         |
| `customer_id`, `campaign_id`, `offer_id`             | ids                          |                                                                                                                             |
| `origin_order_id`                                    | id `ord_…`                   | The first order (cycle 0)                                                                                                   |
| `payment_method_id`                                  | id `pm_…`                    | The card rebills charge                                                                                                     |
| `quantity`                                           | integer                      |                                                                                                                             |
| `current_cycle_no`                                   | integer                      | The last cycle billed: 0 = the first order, then 1, 2, 3, … one order each                                                  |
| `next_bill_at`                                       | time or null                 | When the next rebill is due; null when not active                                                                           |
| `next_amount`                                        | money or null                | What it will charge                                                                                                         |
| `currency`                                           | string                       |                                                                                                                             |
| `last_mid_id`                                        | id `mid_…` or null           | The MID of the last approved charge                                                                                         |
| `billing_plan`                                       | array                        | The offer's cycles frozen at purchase: `cycle_no`, `price_amount`, `days_to_next` (null = last), `is_repeating`, `is_trial` |
| `retry`                                              | object or null               | A declined rebill waiting to be tried again: `attempt_no` and `run_at` (= `next_bill_at`)                                   |
| `paused_at`, `resume_at`, `pause_reason_code`        | time, time, string or null   | When it was paused, when it resumes by itself, and why                                                                      |
| `cancelled_at`, `cancelled_by`, `cancel_reason_code` | time, string, string or null | When, by whom (`customer`, `agent`, `blocklist`, …) and why it was cancelled                                                |
| `created_at`                                         | time                         |                                                                                                                             |

---

## 8. Values

### Order status

| Value                | Meaning                                                                                               |
| -------------------- | ----------------------------------------------------------------------------------------------------- |
| `pending`            | Waiting for the bank. Updates on its own; never charge again                                          |
| `approved`           | Paid                                                                                                  |
| `declined`           | The bank said no (after the automatic retry, if any)                                                  |
| `failed`             | Couldn't be sent (for example, no payment account set up)                                             |
| `partially_refunded` | Part of the money given back                                                                          |
| `refunded`           | All of it given back                                                                                  |
| `voided`             | Cancelled before the money moved                                                                      |
| `cancelled`          | Stopped before it was paid (later)                                                                    |
| `rejected`           | Refused before charging by the blocklist (a blocked email, card, IP, … or customer). Nothing was sent |

### Transaction status

| Value                                        | Meaning                                                                                |
| -------------------------------------------- | -------------------------------------------------------------------------------------- |
| `pending`                                    | Being sent                                                                             |
| `unknown`                                    | Sent, no answer. Never sent again; we check it with the payment company within minutes |
| `approved`                                   | Accepted                                                                               |
| `declined`                                   | The bank refused                                                                       |
| `failed`                                     | Stopped before or at the payment company (its rule, an error, or it never arrived)     |
| `cancelled`, `processing`, `requires_action` | Reserved for later (3-D Secure, other methods)                                         |

### Decline codes

| Code                      | Meaning                                                            | `customer_message`                                                 |
| ------------------------- | ------------------------------------------------------------------ | ------------------------------------------------------------------ |
| `generic_decline`         | The bank declined                                                  | Your bank declined the payment. Try another card.                  |
| `duplicate_transaction`   | Same card and amount a few minutes ago: blocked                    | This payment looks like a duplicate of one made a few minutes ago. |
| `invalid_card_data`       | Number, expiry or security code not valid (`needs_new_card`)       | Check the card details and try again.                              |
| `provider_error`          | The payment company had a problem, or the payment never reached it | The payment could not be processed. Try again in a few minutes.    |
| `do_not_honor`            | The bank declined without a reason                                 | Your bank declined the payment. Try another card.                  |
| `insufficient_funds`      | Not enough funds or credit                                         | Your card has insufficient funds. Try another card.                |
| `over_limit`              | Over the card's limit                                              | Your card is over its limit. Try another card.                     |
| `retry_later`             | The bank asked to retry in a few days                              | Your bank declined the payment. Try again in a few days.           |
| `call_issuer`             | The bank asked the cardholder to call it                           | Your bank declined the payment. Please call your bank.             |
| `transaction_not_allowed` | This card can't be used for this payment                           | This card can't be used for this payment. Try another card.        |
| `invalid_account`         | No such card or issuer (`needs_new_card`)                          | This card number isn't valid. Try another card.                    |
| `expired_card`            | The card has expired (`needs_new_card`)                            | Your card has expired. Try another card.                           |
| `update_card_data`        | The bank has newer card details (`needs_new_card`)                 | Your card details have changed. Enter them again.                  |
| `lost_or_stolen_card`     | Pick up, lost, stolen or fraudulent card                           | Your bank declined the payment. Try another card.                  |
| `stop_recurring`          | The cardholder stopped recurring payments on this card             | Your bank declined this recurring payment.                         |

New codes may be added; treat an unknown one like `generic_decline`. `needs_new_card` on an order is true when its last decline needs new card details.

### Reasons

| Refund (`reason_code`)     | Meaning                               | Void (`reason_code`) | Meaning                             |
| -------------------------- | ------------------------------------- | -------------------- | ----------------------------------- |
| `customer_request`         | Customer asked for a refund           | `customer_request`   | Customer asked to cancel the charge |
| `product_not_received`     | Product not received                  | `duplicate_charge`   | Duplicate charge                    |
| `product_not_as_described` | Product not as described              | `suspected_fraud`    | Suspected fraud                     |
| `did_not_recognize_charge` | Customer did not recognize the charge | `other`              | Other                               |
| `duplicate_charge`         | Duplicate charge                      |                      |                                     |
| `chargeback_prevention`    | Avoid a chargeback                    |                      |                                     |
| `other`                    | Other                                 |                      |                                     |

| Cancel (`reason_code`)      | Meaning                            | Pause (`reason_code`) | Meaning                 | Restart (`reason_code`) | Meaning                   |
| --------------------------- | ---------------------------------- | --------------------- | ----------------------- | ----------------------- | ------------------------- |
| `customer_request`          | Customer asked to cancel           | `customer_request`    | Customer asked to pause | `customer_request`      | Customer asked to restart |
| `too_expensive`             | Too expensive                      | `too_much_product`    | Has too much product    | `other`                 | Other                     |
| `not_satisfied`             | Not satisfied with the product     | `other`               | Other                   |                         |                           |
| `did_not_know_subscription` | Did not know it was a subscription |                       |                         |                         |                           |
| `chargeback_or_alert`       | Chargeback or alert received       |                       |                         |                         |                           |
| `other`                     | Other                              |                       |                         |                         |                           |

---

## 9. Error codes

| Code                                                                                                                                     | HTTP     | When                                                                                                                                             | What to do                                   |
| ---------------------------------------------------------------------------------------------------------------------------------------- | -------- | ------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------- |
| `VALIDATION_FAILED`                                                                                                                      | 400      | A field is missing, wrong or unknown. `details`: `[{ "path", "message" }]`                                                                       | Fix the request                              |
| `INVALID_JSON`                                                                                                                           | 400      | The body isn't JSON                                                                                                                              | Fix the request                              |
| `IDEMPOTENCY_KEY_REQUIRED`                                                                                                               | 400      | A POST without `Idempotency-Key`                                                                                                                 | Add one                                      |
| `CURRENCY_MISMATCH`                                                                                                                      | 400      | `currency` isn't the campaign's                                                                                                                  | Use the campaign's currency                  |
| `OFFER_NOT_ALLOWED`                                                                                                                      | 400      | The offer isn't the campaign's main offer                                                                                                        | Use an offer from `GET /v1/campaigns`        |
| `UNSUPPORTED_CURRENCY`                                                                                                                   | 400      | A currency we don't support                                                                                                                      |                                              |
| `INVALID_AMOUNT`                                                                                                                         | 400      | An amount with too many decimals for its currency, or too large                                                                                  | Fix the amount                               |
| `REASON_CODE_NOT_FOUND`                                                                                                                  | 400      | An unknown refund or void reason                                                                                                                 | Use one from [Reasons](#reasons)             |
| `UNAUTHENTICATED`                                                                                                                        | 401      | No key, or a wrong or revoked one                                                                                                                | Check the key                                |
| `FORBIDDEN`                                                                                                                              | 403      | The key lacks the scope                                                                                                                          | Ask for the scope                            |
| `ROUTE_NOT_FOUND`                                                                                                                        | 404      | No such endpoint                                                                                                                                 |                                              |
| `CAMPAIGN_NOT_FOUND`, `ORDER_NOT_FOUND`, `TRANSACTION_NOT_FOUND`, `CUSTOMER_NOT_FOUND`, `SUBSCRIPTION_NOT_FOUND`, `NOT_FOUND`            | 404      | No such record, or it belongs to another client                                                                                                  |                                              |
| `SUBSCRIPTION_STATE_CONFLICT`                                                                                                            | 409      | The change doesn't fit the subscription's status (`details.status`), or nothing is left to bill                                                  | Read the subscription again                  |
| `DUPLICATE_ORDER`                                                                                                                        | 409      | The same customer, campaign and amount was ordered within the campaign's window (default 20 minutes) and is pending or paid. Nothing was charged | Show the earlier order (`details.order_id`)  |
| `IDEMPOTENCY_CONFLICT`                                                                                                                   | 409      | The same key was used with a different body                                                                                                      | Use a new key for a new action               |
| `IDEMPOTENCY_IN_PROGRESS`                                                                                                                | 409      | The first call with this key is still running                                                                                                    | Wait, then repeat with the same key          |
| `NOT_REFUNDABLE`                                                                                                                         | 409      | Refund or void of something that isn't an approved sale                                                                                          |                                              |
| `REFUND_EXCEEDS_SALE`                                                                                                                    | 409      | More than what can still be refunded (`message` says how much)                                                                                   | Refund less                                  |
| `NOT_VOIDABLE`                                                                                                                           | 409      | The sale was already refunded or voided, in full or in part                                                                                      | Refund instead                               |
| `REFUND_FAILED`, `VOID_FAILED`                                                                                                           | 409      | The payment company refused it; `message` has its reason                                                                                         | Often: void after settlement; refund instead |
| `INTERNAL_ERROR`                                                                                                                         | 500      | Our fault                                                                                                                                        | **Repeat with the same `Idempotency-Key`**   |
| `PAYMENTS_NOT_CONFIGURED`                                                                                                                | 503      | Payments aren't set up on this environment                                                                                                       | Contact us                                   |
| `CARD_LOOKUP_FAILED`                                                                                                                     | 502      | The card vault didn't answer; nothing was charged                                                                                                | Repeat with the same key                     |
| `SETTLEMENT_BATCH_NOT_FOUND`                                                                                                             | 404      | No such settlement batch, or it belongs to another client                                                                                        |                                              |
| `PROVIDER_NOT_CONFIGURED`, `PROVIDER_ACCOUNT_NOT_FOUND`, `VGS_NOT_CONFIGURED`, `VGS_AUTH_FAILED`, `SECRET_MISSING`, `SECRET_UNSUPPORTED` | 500, 502 | A setup problem on our side                                                                                                                      | Contact us with the `request_id`             |

---

## 10. Coming later (no breaking change)

Paging (`has_more`, `next_cursor`); `metadata` on orders; changing a subscription's bill date; updating a subscription's card; webhooks (`order.approved`, `refund.approved`, …); affiliate endpoints. New fields and values are added without a new version: see `API-DESIGN.md` §6.
