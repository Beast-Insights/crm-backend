# Beast CRM: API rules and data model

For your developers and technical team. Part A covers how to call the API. Part B covers what the CRM stores and what each record, status and term means. The full request and response for every endpoint is in the **API reference**, with the machine-readable contract (OpenAPI) alongside it.

---

# Part A: API rules

## A1. Endpoints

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
| `GET /v1/settlement-batches`          | Settlement batches, each checked against our payments        | `settlements:read`    |
| `GET /v1/settlement-batches/{id}`     | One batch with each payment settled in it                    | `settlements:read`    |
| `GET /v1/subscriptions`               | Subscriptions, newest first                                  | `subscriptions:read`  |
| `GET /v1/subscriptions/{id}`          | One subscription with its billing plan                       | `subscriptions:read`  |
| `POST /v1/subscriptions/{id}/cancel`  | Cancel: no more rebills                                      | `subscriptions:write` |
| `POST /v1/subscriptions/{id}/pause`   | Pause until resumed (by a call, or at `resume_at`)           | `subscriptions:write` |
| `POST /v1/subscriptions/{id}/resume`  | Resume a paused subscription                                 | `subscriptions:write` |
| `POST /v1/subscriptions/{id}/restart` | Restart a cancelled or failed subscription                   | `subscriptions:write` |

## A2. Hosts

| Host                                                                | Use                                                                                                                                              |
| ------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| `https://api-sandbox.crm.beastinsights.com`                         | Sandbox: test cards, no real money                                                                                                               |
| `https://api.crm.beastinsights.com`                                 | Live                                                                                                                                             |
| The **card host** (one per environment, given to you at onboarding) | Only `POST /v1/orders`. You send the real card number and CVV here; the card vault swaps them for tokens (`tok_…`) before the request reaches us |

A `POST /v1/orders` sent straight to the API host with a real card number is rejected (`400`). That host accepts only tokens.

## A3. The rules

| Rule            | Detail                                                                                                                                                                                                                                          |
| --------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Versioning**  | Paths start with `/v1`. Within a version, changes only add things (new fields, new values, new endpoints); nothing is removed or renamed                                                                                                        |
| **Auth**        | `Authorization: Bearer sk_test_…` (sandbox) or `Bearer sk_live_…` (live). Server to server only: never put a key in a browser or app                                                                                                            |
| **Idempotency** | `Idempotency-Key` is required on every POST: a new UUID for each customer action. The same key with the same body returns the first result (`Idempotent-Replayed: true`). The same key with a different body returns `409 IDEMPOTENCY_CONFLICT` |
| **Errors**      | `{ "error": { "code": "UPPER_SNAKE", "message": "…", "details": …, "request_id": "req_…" } }`. Branch on `code`, never on `message`                                                                                                             |
| **Declines**    | A decline is **not** an error. The call succeeds and the order says `declined`                                                                                                                                                                  |
| **Validation**  | Unknown fields are rejected (`400 VALIDATION_FAILED`), so a typo is never silently dropped                                                                                                                                                      |
| **Money**       | A decimal string with the currency's decimals (`"49.99"`), next to a `currency` (`"USD"`). Never a number                                                                                                                                       |
| **Times**       | ISO 8601 in UTC (`2026-12-10T10:28:57.814Z`)                                                                                                                                                                                                    |
| **IDs**         | A prefix plus 32 hex characters (`ord_01a25f7fb2de75b7861a6f217d3bf6ab`). Treat them as opaque text                                                                                                                                             |
| **Field names** | `snake_case`. A missing value is `null`; fields are never left out                                                                                                                                                                              |
| **New values**  | Status and code lists may gain values. Treat a status you don't know as "other", and an unknown decline code like `generic_decline`                                                                                                             |
| **No DELETE**   | Records are deactivated or cancelled, never deleted                                                                                                                                                                                             |
| **Lists**       | `{ "object": "list", "data": [ … ] }`, newest first, `limit` 1–200 (default 50)                                                                                                                                                                 |
| **Request-Id**  | Every response has a `Request-Id` header (`req_…`), also in every error body. Quote it when you contact support                                                                                                                                 |

### Retrying safely

- **No answer, a timeout or a `500`:** repeat the call with the **same** `Idempotency-Key`. You get the first result; the card is never charged twice.
- **`409 IDEMPOTENCY_IN_PROGRESS`:** the first call is still running. Wait, then repeat with the same key.
- **An order that says `pending`:** don't charge again. It updates on its own within minutes.

---

# Part B: Data model

## B1. The big picture

The CRM's data is split into areas. Each area holds one kind of data:

```mermaid
flowchart TB
  ref["Reference lists<br/>types, reasons, codes"]
  access["Access<br/>your account, team, keys"]
  merchant["Payment accounts<br/>merchant accounts, funding"]
  catalog["Catalog<br/>products, offers, campaigns, sites"]
  crm["Customers<br/>people, cards, leads, affiliates, blocklist"]
  sales["Sales<br/>orders, payments, subscriptions, retries"]
  provider["Gateway records<br/>the gateway's copy, settlements"]
  disputes["Disputes<br/>chargebacks, alerts"]
  platform["History and connections<br/>events, logs, postbacks, imports"]
  ref -.-> access
  access --> merchant --> catalog --> crm --> sales
  sales --> provider
  sales --> disputes
  sales --> platform
```

| Area                        | Holds                                                                                      |
| --------------------------- | ------------------------------------------------------------------------------------------ |
| **Reference lists**         | Fixed lists: types, reasons, decline and advice codes, currencies, countries, event names  |
| **Access**                  | Your company account, your team's logins and 2FA, API keys, logins to outside CRMs         |
| **Payment accounts**        | Your accounts with payment companies, the MIDs inside them, where the money lands and when |
| **Catalog**                 | What you sell, how it bills, which funnel and website sells it                             |
| **Customers**               | People, addresses, saved cards, notes, leads, affiliates, blocklist, postback setup        |
| **Sales**                   | Orders, their items, every payment, subscriptions, consent, planned retries                |
| **Gateway records**         | The gateway's own record of each payment and settlement, to check ours against             |
| **Disputes**                | Chargebacks, their updates, pre-chargeback alerts                                          |
| **History and connections** | A record of every change, full logs of every call in and out, postbacks, imports           |

## B2. How the main records connect

> A **customer** places an **order** on a **campaign**, through a **site**, often sent by an **affiliate**. The order has **order items** (the main offer, then upsells). Each item is paid by **payments** on a saved **card** through a **MID**. A refund or void is a new payment pointing to the sale. A subscription item starts a **subscription**, backed by the customer's **consent**; each billing cycle creates a new order. A **chargeback** or **alert** is matched back to the payment it's about.

```mermaid
erDiagram
  CAMPAIGN ||--o{ CAMPAIGN_OFFER : sells
  OFFER ||--o{ CAMPAIGN_OFFER : "offered in"
  OFFER ||--|{ BILLING_STEP : "bills in"
  PRODUCT ||--o{ BILLING_STEP : "billed as"
  CAMPAIGN ||--o{ SITE : "default for"
  CAMPAIGN ||--o{ CAMPAIGN_MID : "charges on"
  PAYMENT_ACCOUNT ||--o{ MID : contains
  MID ||--o{ CAMPAIGN_MID : "used in"
  CUSTOMER ||--o{ CARD : saves
  CUSTOMER ||--o{ ORDER : places
  AFFILIATE ||--o{ ORDER : sends
  LEAD |o--o| ORDER : "converts to"
  ORDER ||--|{ ORDER_ITEM : contains
  ORDER ||--o{ PAYMENT : "charged by"
  CARD ||--o{ PAYMENT : charged
  MID ||--o{ PAYMENT : "processed on"
  PAYMENT ||--o{ PAYMENT : "retry, refund or void of"
  ORDER_ITEM |o--o| SUBSCRIPTION : starts
  SUBSCRIPTION ||--o{ ORDER : "rebill per cycle"
  SUBSCRIPTION ||--o{ CONSENT : "backed by"
  PAYMENT ||--o{ GATEWAY_RECORD : "matched to"
  PAYMENT ||--o{ CHARGEBACK : "disputed by"
  PAYMENT ||--o{ ALERT : "alert on"
```

## B3. Every record, with its label

### Reference lists

Fixed lists shared by everyone. You can add your own **reasons**.

| Label                    | Holds                                                                               |
| ------------------------ | ----------------------------------------------------------------------------------- |
| **Currencies**           | ISO codes with their decimals: USD 2, JPY 0, KWD 3                                  |
| **Countries**            | ISO codes: US, GB, IN                                                               |
| **Payment method types** | Card today; wallets, bank debit and pay-later methods are added later               |
| **Order types**          | Straight sale, Trial, Subscription first order, Rebill, Upsell order                |
| **Payment types**        | Sale, Authorization, Capture, Void, Refund, Credit, Return, …                       |
| **Reasons**              | Why a refund, void, cancel, pause, restart, date change, block or reject happened   |
| **Decline reasons**      | Why the bank said no (see B5)                                                       |
| **Next-step advice**     | What the card network says to do: Don't try again, Retry later, Get updated card, … |
| **Network retry limits** | Visa and Mastercard limits on how often a card may be retried                       |
| **Event names**          | `order.approved`, `refund.approved`, `subscription.cancelled`, …                    |

### Access

| Label                 | One record is                                                      |
| --------------------- | ------------------------------------------------------------------ |
| **Client**            | Your company. Every other record belongs to exactly one client     |
| **Team member**       | One person who logs in: Owner, Admin, Agent or Viewer              |
| **2FA method**        | An authenticator app, SMS or email code for a team member          |
| **Invite**            | An invitation link sent to a new team member                       |
| **API key**           | One key a system uses to call the API, with its scopes             |
| **Outside CRM login** | A connection to another CRM we import from (Sticky, Konnektive, …) |

### Payment accounts

| Label                 | One record is                                                                            |
| --------------------- | ---------------------------------------------------------------------------------------- |
| **Payment account**   | An account with a payment company (one gateway login). Its key is kept in a secret store |
| **MID**               | One merchant account at the bank, with the **statement name** customers see              |
| **Processor account** | Who sends the money (an acquirer or processor relationship)                              |
| **Bank account**      | Where the money lands. Only the last 4 digits are stored                                 |
| **Funding terms**     | When a MID's money arrives (for example T+2), fees, reserves                             |

### Catalog

| Label              | One record is                                                                                       |
| ------------------ | --------------------------------------------------------------------------------------------------- |
| **Product**        | One thing you sell (SKU, name, shippable or not)                                                    |
| **Offer**          | How a product is sold: one-time, trial then subscription, subscription, or prepaid                  |
| **Billing step**   | One step of an offer: _step 0 = today's price, step 1 = after 14 days, repeat every 30 days_        |
| **Campaign**       | One sales funnel: its currency, MIDs and offers                                                     |
| **Campaign offer** | An offer placed in a campaign, as the **main offer** or an **upsell**, in order                     |
| **Site**           | A storefront: brand, support contacts, terms and cancel pages. A new white-label skin is a new site |
| **Site domain**    | A web address for a site                                                                            |

### Customers

| Label               | One record is                                                                    |
| ------------------- | -------------------------------------------------------------------------------- |
| **Customer**        | One person. **The same email is the same customer**                              |
| **Address**         | A billing or shipping address. Orders keep a frozen copy                         |
| **Card**            | A saved card: brand, last 4, expiry, BIN, bank. **Never the full number or CVV** |
| **Card token**      | The card vault's stand-in for the card number (`tok_…`), used to charge it       |
| **Note**            | A comment on a customer, order, subscription or payment                          |
| **Lead**            | Someone who started checkout but hasn't paid: Open, Converted or Abandoned       |
| **Affiliate**       | A traffic source, with its payout (CPA) and network                              |
| **Sub-affiliate**   | A sub-id under an affiliate                                                      |
| **Blocklist entry** | An email, phone, IP, card, BIN, address or customer we refuse (or review)        |
| **Postback setup**  | When and how to tell an affiliate network about a sale, refund or chargeback     |

### Sales

| Label                     | One record is                                                                                       |
| ------------------------- | --------------------------------------------------------------------------------------------------- |
| **Order**                 | One purchase, and one per subscription billing cycle                                                |
| **Order item**            | One product line in an order: the main offer or an upsell                                           |
| **Payment** (transaction) | **One call to the bank**: sale, retry, refund or void. Never edited after the result, never deleted |
| **Subscription**          | A recurring plan: status, next bill date and amount, current cycle                                  |
| **Consent** (mandate)     | The customer's agreement to be charged again: terms, amount, interval, when and how they agreed     |
| **Scheduled retry**       | A planned future retry of a declined subscription payment                                           |

### Gateway records

| Label                | One record is                                                     |
| -------------------- | ----------------------------------------------------------------- |
| **Gateway record**   | The gateway's own record of a payment, matched to ours            |
| **Gateway action**   | Something the gateway did to it: sale, settle, refund, chargeback |
| **Settlement batch** | One batch of payments the gateway settled, with totals            |

### Disputes

| Label                 | One record is                                            |
| --------------------- | -------------------------------------------------------- |
| **Chargeback**        | A customer asked their bank for the money back           |
| **Chargeback update** | Each step of it (evidence due, won, lost)                |
| **Alert**             | An early warning (Ethoca, CDRN, RDR) before a chargeback |

### History and connections

| Label                    | One record is                                                                         |
| ------------------------ | ------------------------------------------------------------------------------------- |
| **Event**                | One change, recorded once (_order 100245 approved_)                                   |
| **API call log**         | Every call to our API, in full, secrets hidden                                        |
| **Outgoing call log**    | Every call we make to the gateway, the card vault and others, in full, secrets hidden |
| **Incoming message log** | Every answer and notification we receive                                              |
| **Postback / try**       | One postback to fire, and each try with the full URL and answer                       |
| **Blocklist hit**        | Each time a blocklist entry matched, and what happened                                |
| **Outside id**           | Links an id in another CRM (a Sticky order number) to our record                      |
| **Import**               | One import run from another CRM, each record read, and how its values map to ours     |
| **Signal**               | A named data point about a customer or order (funnel time, VPN flag, fraud score)     |

## B4. Main details, with their labels

Every record also has an **ID**, a **Created** time, a **Last changed** time and, where it applies, a **Deactivated** time (we never delete). The exact API field names are in the API reference.

### Order

| Label                                                     | Meaning                                                |
| --------------------------------------------------------- | ------------------------------------------------------ |
| **Order number**                                          | The short number people read out: _100245_             |
| **Your order reference**                                  | Your own site's id for the order                       |
| **Order type**                                            | Straight sale, trial, subscription first order, rebill |
| **Status**                                                | See B5                                                 |
| **Customer**, **Campaign**, **Site**                      |                                                        |
| **Subscription**, **Billing cycle**                       | For rebills                                            |
| **Previous order**, **First order**                       | Links rebills back to the original sale                |
| **Lead**                                                  | The lead this order came from                          |
| **Affiliate**, **Sub-affiliate**                          | Matched from what the checkout sent                    |
| **Click id**, **Sub-ids**, **UTM tags**                   | Exactly as the checkout sent them                      |
| **Landing page**, **IP address**, **Browser**, **Device** |                                                        |
| **Billing address**, **Shipping address**                 | Frozen at the time of the order                        |
| **Subtotal**, **Shipping**, **Tax**, **Total**            |                                                        |
| **Marked as fraud**, **Hidden from reports**              |                                                        |
| **Order date**                                            |                                                        |
| **Created by**                                            | A team member or a system                              |

### Payment

| Label                                         | Meaning                                                                  |
| --------------------------------------------- | ------------------------------------------------------------------------ |
| **Type**                                      | Sale, Refund, Void, …                                                    |
| **Charge for**                                | **First purchase**, **Upsell** or **Rebill**                             |
| **Status**                                    | See B5                                                                   |
| **Amount**, **Currency**                      |                                                                          |
| **Attempt**, **Retry type**                   | _Attempt 2, Retry on another account_                                    |
| **Retry of**, **First attempt**               |                                                                          |
| **Refund/void of**                            | The sale this reverses                                                   |
| **Reason**                                    | Required for refunds and voids                                           |
| **Card**, **Brand**, **Last 4**, **BIN**      | Copied at the time of the payment                                        |
| **Statement name**                            | What the customer sees on their statement                                |
| **Started by**                                | **Customer** (checkout) or **Merchant** (rebill, refund)                 |
| **Came from**                                 | API, Scheduler, Agent, Partner, Import, …                                |
| **Blocked by**                                | Bank, Gateway rule, Fraud check, Payment system error, Timeout, Not sent |
| **Decline reason**, **Next-step advice**      | See B5                                                                   |
| **Bank code**, **Bank message**               | Exactly as the gateway sent them                                         |
| **Gateway transaction ID**, **Approval code** |                                                                          |
| **Address check**, **Security code check**    |                                                                          |
| **Sent at**, **Answered at**                  |                                                                          |
| **Done by**                                   | A team member or a system                                                |

### Subscription

| Label                                                 | Meaning                                                             |
| ----------------------------------------------------- | ------------------------------------------------------------------- |
| **Status**                                            | See B5                                                              |
| **Offer**, **Quantity**                               |                                                                     |
| **Started by order**                                  |                                                                     |
| **Card charged**                                      |                                                                     |
| **Current cycle**                                     |                                                                     |
| **Next bill date**, **Next amount**                   |                                                                     |
| **Original bill date**                                | Before anyone changed it                                            |
| **Billing plan**                                      | Frozen at purchase, so price changes don't hit existing subscribers |
| **Scheduled retry**                                   | The next planned retry after a declined rebill, if any              |
| **Paused on**, **Paused until**, **Pause reason**     |                                                                     |
| **Cancelled on**, **Cancel reason**, **Cancelled by** | Customer, Agent, System, Alert, Dispute, Blocklist                  |

### Customer and card

| Label                                                                | Meaning                                        |
| -------------------------------------------------------------------- | ---------------------------------------------- |
| **Customer number**                                                  | _C7F3A91B2_                                    |
| **Email**, **Phone**, **First name**, **Last name**                  |                                                |
| **Status**, **Block reason**                                         | Active, Blocked, Inactive                      |
| **Merged into**                                                      | When two customer records are joined           |
| **Card**                                                             | _Visa •4242_                                   |
| **Brand**, **Last 4**, **Expiry**, **BIN**, **Credit/debit/prepaid** |                                                |
| **Card bank**, **Bank country**                                      |                                                |
| **Card fingerprint**                                                 | Same card = same fingerprint, across customers |
| **Can be charged again**                                             | None, Yes, Not valid                           |

### Chargeback and alert

| Label                                                              | Meaning                                                      |
| ------------------------------------------------------------------ | ------------------------------------------------------------ |
| **Case number**, **Network case number**                           |                                                              |
| **Stage**                                                          | Inquiry, Chargeback, Pre-arbitration, Arbitration            |
| **Bank reason code**, **Reason**                                   | For example Visa 10.4 → Fraud                                |
| **Chargeback date**, **Reply by**                                  |                                                              |
| **Status**                                                         | See B5                                                       |
| **Alert from**, **Alert type**                                     | Ethoca, CDRN, RDR, … / Fraud, Dispute                        |
| **Already refunded by the network**                                | RDR alerts refund automatically, so we must not refund again |
| **ARN**, **BIN**, **Last 4**, **Payment date**, **Payment amount** | Used to find the payment it's about                          |
| **Payment**, **Order**, **Matched**                                | Matched, Unmatched, Needs review                             |

### Catalog, sites, affiliates, blocklist

| Label                                                          | Meaning                                                           |
| -------------------------------------------------------------- | ----------------------------------------------------------------- |
| **Offer type**                                                 | One-time, Trial then subscription, Subscription, Prepaid          |
| **Step**, **Price**, **Days until next charge**                | Step 0 = first charge                                             |
| **Campaign number**, **Site number**                           |                                                                   |
| **Brand**, **Support email**, **Terms page**, **Cancel page**  |                                                                   |
| **Statement name**, **Statement phone**, **Business category** |                                                                   |
| **Affiliate id**, **Payout per sale**                          |                                                                   |
| **Block by**, **Action**, **Applies to**                       | Email, IP, card, … / Block or Review / Initial, Upsell, Rebill, … |

## B5. Stored values and their labels

| Field               | Stored value                                                                                             | Label                                                                                          |
| ------------------- | -------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| Order status        | `pending` / `approved` / `declined`                                                                      | Pending / Approved / Declined                                                                  |
|                     | `partially_refunded` / `refunded` / `voided`                                                             | Partially refunded / Refunded / Voided                                                         |
|                     | `failed` / `cancelled` / `rejected`                                                                      | Failed / Cancelled / Rejected (refused before charging, e.g. blocklist)                        |
| Payment status      | `pending` / `processing`                                                                                 | Pending                                                                                        |
|                     | `requires_action`                                                                                        | Waiting for customer                                                                           |
|                     | `unknown`                                                                                                | Checking with bank                                                                             |
|                     | `approved` / `declined` / `failed` / `cancelled`                                                         | Approved / Declined / Failed / Cancelled                                                       |
| Retry type          | `cascade` / `customer_resubmit` / `dunning` / `reprocess` / `manual`                                     | Retry on another account / Customer tried again / Scheduled retry / Reprocessed / Manual retry |
| Item status         | `pending` / `paid` / `failed` / `refunded` / `cancelled`                                                 | Waiting for payment / Paid / Payment failed / Refunded / Cancelled                             |
| Subscription status | `active` / `paused` / `cancelled` / `failed` / `completed`                                               | Active / Paused / Cancelled / Stopped after failed payments / Completed                        |
| Consent status      | `pending` / `active` / `inactive` / `revoked`                                                            | Waiting / Active / Inactive / Withdrawn                                                        |
| Chargeback status   | `open` / `won` / `lost` / `accepted` / `expired`                                                         | Open / Won / Lost / Accepted / Expired                                                         |
| Alert status        | `new` / `in_progress` / `responded` / `expired` / `closed`                                               | New / In progress / Responded / Expired / Closed                                               |
| Lead status         | `open` / `converted` / `abandoned`                                                                       | Open / Became an order / Abandoned                                                             |
| Customer status     | `active` / `blocked` / `inactive`                                                                        | Active / Blocked / Inactive                                                                    |
| Team member role    | `owner` / `admin` / `agent` / `viewer`                                                                   | Owner / Admin / Agent / Viewer                                                                 |
| Team member status  | `invited` / `active` / `inactive`                                                                        | Invited / Active / Inactive                                                                    |
| Blocklist action    | `block` / `review`                                                                                       | Block / Send to review                                                                         |
| Postback event      | `initial_approved` / `upsell_approved` / `rebill_approved` / `refund` / `chargeback` / `cancel` / `lead` | First sale / Upsell / Rebill / Refund / Chargeback / Cancel / Lead                             |
| Item type           | `main` / `upsell`                                                                                        | Main offer / Upsell                                                                            |

### Decline reasons

| Code                      | Meaning                                                            | Needs new card |
| ------------------------- | ------------------------------------------------------------------ | -------------- |
| `generic_decline`         | The bank declined                                                  |                |
| `do_not_honor`            | The bank declined without a reason                                 |                |
| `insufficient_funds`      | Not enough funds or credit                                         |                |
| `over_limit`              | Over the card's limit                                              |                |
| `retry_later`             | The bank asked to retry in a few days                              |                |
| `call_issuer`             | The bank asked the cardholder to call it                           |                |
| `transaction_not_allowed` | This card can't be used for this payment                           |                |
| `invalid_card_data`       | Number, expiry or security code not valid                          | Yes            |
| `invalid_account`         | No such card or issuer                                             | Yes            |
| `expired_card`            | The card has expired                                               | Yes            |
| `update_card_data`        | The bank has newer card details                                    | Yes            |
| `lost_or_stolen_card`     | Pick up, lost, stolen or fraudulent card                           |                |
| `stop_recurring`          | The cardholder stopped recurring payments on this card             |                |
| `duplicate_transaction`   | Same card and amount a few minutes ago: blocked                    |                |
| `provider_error`          | The payment company had a problem, or the payment never reached it |                |

New codes may be added; treat an unknown one like `generic_decline`.

## B6. Rules that always hold

1. **Your data is yours alone.** Every record belongs to one client, and no client can read or link to another client's records.
2. **Nothing is deleted.** Records are deactivated, cancelled or reversed with a new record.
3. **Payments are a ledger.** A payment's result is filled in once and never edited. A refund is a new payment, and a refund larger than what's left is refused.
4. **History is never rewritten.** Events, call logs, imports, postback tries, blocklist hits and chargeback updates are only ever added to. New consent terms are a new record.
5. **A card is never charged twice.** If a charge gets no answer it stays _Checking with bank_ and is checked, never sent again.
6. **Retries follow the card networks.** A decline the bank says never to retry is never retried, and Visa and Mastercard retry limits are always respected.
7. **Money is exact.** It's stored in whole cents with its currency, never as a rounded number.
8. **Card numbers and CVVs are never stored**, only the vault's token and the safe details (brand, last 4, expiry, BIN).
9. **Every change is recorded** as an event, and every call in and out is logged in full, with secrets hidden.
10. **A blocked order creates no payment.** It's _Rejected_ before reaching the bank.

## B7. Terms

| Term                                 | Meaning                                                                                                          |
| ------------------------------------ | ---------------------------------------------------------------------------------------------------------------- |
| **Client**                           | Your company. Your own buyers are **customers**                                                                  |
| **Campaign**                         | A sales funnel: currency, MIDs and offers                                                                        |
| **Site**                             | A storefront (domain, brand, support details). Many sites can share one campaign                                 |
| **Offer**                            | A product plus how it bills                                                                                      |
| **Billing step**                     | One step of an offer's billing plan                                                                              |
| **Main offer / Upsell**              | The first product bought / an extra product offered right after                                                  |
| **Straight sale / Trial / Rebill**   | A one-time purchase / a low first price then a subscription / a later subscription charge                        |
| **Lead** (prospect)                  | Someone who started checkout but hasn't paid                                                                     |
| **Affiliate / Sub-id / Click id**    | A traffic source / its sub-source / the id of the click that brought the customer                                |
| **CPA**                              | What an affiliate is paid per sale                                                                               |
| **Postback**                         | A call we make to an affiliate network to report a sale, refund or chargeback                                    |
| **Blocklist**                        | Emails, cards, IPs, … we refuse                                                                                  |
| **Payment account**                  | An account with a payment company (one gateway login)                                                            |
| **MID**                              | A merchant account at the bank that payments are processed on                                                    |
| **Processor / Acquirer**             | The companies that move the money from the card network to your bank                                             |
| **Funding terms / Reserve**          | When a MID's money arrives / money the processor holds back for a while against chargebacks                      |
| **Gateway**                          | The service that sends the payment to the bank                                                                   |
| **Card vault / Token**               | The certified store that keeps real card numbers / its stand-in (`tok_…`)                                        |
| **BIN / Fingerprint**                | The first 6–8 digits of a card / a code that's the same for the same card, without revealing it                  |
| **Descriptor**                       | The name on the customer's card statement                                                                        |
| **Cascade**                          | After a decline the bank allows retrying, one automatic try on another MID. The customer is charged at most once |
| **Scheduled retry** (dunning)        | After a declined rebill, planned retries on later days, within the card networks' limits                         |
| **Checking with bank** (unknown)     | Sent, no answer yet. Never sent again; checked automatically                                                     |
| **Void / Refund / Settlement**       | Cancel before the money moves / return it after / when the money actually moves                                  |
| **Settlement batch**                 | A group of payments the gateway settled together                                                                 |
| **Card on file / Consent** (mandate) | A saved card the customer agreed can be charged again / the record of that agreement                             |
| **CIT / MIT**                        | A payment the **c**ustomer started (checkout) / the **m**erchant started (rebill)                                |
| **Chargeback / ARN**                 | The customer's bank takes the money back / the reference number the networks use to find the payment             |
| **Alert** (Ethoca, CDRN, RDR)        | An early warning before a chargeback, so you can refund first. RDR refunds automatically                         |
| **AVS / CVV check**                  | The bank's address and security-code checks                                                                      |
| **Idempotency key**                  | A one-time code on each request so a repeat never charges twice                                                  |
| **Event**                            | A recorded change                                                                                                |
| **Import / Outside id**              | Data read from another CRM / that CRM's id for a record, linked to ours                                          |
| **Signal**                           | A named data point about a customer or order (funnel time, fraud score)                                          |
| **Sandbox**                          | A full test copy with test cards and no real money                                                               |

---

## Coming later

These will be added without breaking anything you've built: paging on lists (`has_more`, `next_cursor`), `metadata` on orders, changing a subscription's bill date or card, webhooks to your system (`order.approved`, `refund.approved`, …), and affiliate endpoints.
