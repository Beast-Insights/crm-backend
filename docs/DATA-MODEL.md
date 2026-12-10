# Beast CRM data model: high-level design and terms

What the CRM stores, how it fits together, and the plain-language name for every table, field and value. The same names are used in the screens (`crm-frontend/src/lib/labels.ts`) and in the client guide (`CLIENT-GUIDE.md`).

- **Built**: the table exists in the sandbox database today.
- **Planned**: designed (schema v4, `beast-crm-docs/SCHEMA-SPEC.v2.md` + `SCHEMA-V4-CHANGES.md`), not built yet.

---

## 1. The big picture

The database is split into **10 areas**. Each area is a Postgres schema that owns one kind of data. An area may point to the areas above it, never below. Beast Insights and other systems read **events**, never these tables.

```mermaid
flowchart TB
  access["Access<br/>clients, users, keys"]
  ref["Reference lists<br/>types, reasons, codes"]
  merchant["Payment accounts<br/>provider accounts, MIDs"]
  catalog["Catalog<br/>products, offers, campaigns"]
  crm["Customers<br/>people, addresses, cards, notes"]
  sales["Sales<br/>orders, items, payments, subscriptions"]
  gateway["Gateway records<br/>NMI's own copy, settlements"]
  disputes["Disputes<br/>chargebacks, alerts"]
  platform["Platform<br/>event log, call logs, webhooks"]
  access --> merchant --> catalog --> crm --> sales
  ref -.-> sales
  sales --> gateway
  sales --> disputes
  sales --> platform
```

| #   | Area (label)         | Database schema | Holds                                                                                  | Status                            |
| --- | -------------------- | --------------- | -------------------------------------------------------------------------------------- | --------------------------------- |
| 1   | **Access**           | `access`        | Your company account, your team's logins, API keys                                     | Built (users planned)             |
| 2   | **Reference lists**  | `ref`           | Fixed lists: order types, payment types, reasons, decline codes, currencies, countries | Built                             |
| 3   | **Payment accounts** | `merchant`      | Your accounts with payment companies, and the MIDs inside them                         | Built                             |
| 4   | **Catalog**          | `catalog`       | What you sell, at what price, through which funnel                                     | Built                             |
| 5   | **Customers**        | `crm`           | People, addresses, saved cards, notes; later leads and affiliates                      | Built (leads, affiliates planned) |
| 6   | **Sales**            | `sales`         | Orders, what's in them, every payment; later subscriptions and retries                 | Built (subscriptions planned)     |
| 7   | **Gateway records**  | `gateway`       | NMI's own record of each payment, to check ours against                                | Planned                           |
| 8   | **Disputes**         | `disputes`      | Chargebacks and pre-chargeback alerts                                                  | Planned                           |
| 9   | **Platform**         | `platform`      | The event log, a full log of every call in and out, webhooks, duplicate protection     | Built                             |

---

## 2. How the main records connect

> A **customer** places an **order** on a **campaign**. The order has one or more **order items** (the main offer, then upsells). Each item is paid by one or more **payments**, charged on a saved **card** through a **MID**. A refund or void is a new payment that points to the sale it reverses. A subscription creates a new order each billing cycle.

```mermaid
erDiagram
  CAMPAIGN ||--o{ CAMPAIGN_OFFER : sells
  OFFER ||--o{ CAMPAIGN_OFFER : "offered in"
  OFFER ||--|{ BILLING_STEP : "bills in"
  PRODUCT ||--o{ BILLING_STEP : "billed as"
  CAMPAIGN ||--o{ CAMPAIGN_MID : "charges on"
  MID ||--o{ CAMPAIGN_MID : "used in"
  PAYMENT_ACCOUNT ||--o{ MID : contains
  CUSTOMER ||--o{ ADDRESS : has
  CUSTOMER ||--o{ CARD : saves
  CUSTOMER ||--o{ ORDER : places
  CAMPAIGN ||--o{ ORDER : "sold through"
  ORDER ||--|{ ORDER_ITEM : contains
  ORDER ||--o{ PAYMENT : "charged by"
  CARD ||--o{ PAYMENT : charged
  MID ||--o{ PAYMENT : "processed on"
  PAYMENT ||--o{ PAYMENT : "retry, refund or void of"
```

---

## 3. Every table, with its label

### Access (`access`)

| Label           | Table             | One row is                                                                                                                        | Status  |
| --------------- | ----------------- | --------------------------------------------------------------------------------------------------------------------------------- | ------- |
| **Client**      | `access.clients`  | One company using the CRM. Every other row belongs to exactly one client, and the database stops one client seeing another's data | Built   |
| **Team member** | `access.users`    | One person who logs in, with a role (admin, agent, viewer)                                                                        | Planned |
| **API key**     | `access.api_keys` | One key a system uses to call the API, with its permissions (scopes)                                                              | Built   |

### Reference lists (`ref`)

A new type is a **new row** here, never a database change.

| Label                 | Table                   | Examples                                                                                          |
| --------------------- | ----------------------- | ------------------------------------------------------------------------------------------------- |
| **Currencies**        | `ref.currencies`        | USD (2 decimals), JPY (0), KWD (3)                                                                |
| **Countries**         | `ref.countries`         | US, GB, IN                                                                                        |
| **Payment companies** | `ref.providers`         | NMI (card processing), VGS (card vault)                                                           |
| **Order types**       | `ref.order_types`       | Straight sale, Trial, Subscription first order, Rebill, Upsell order                              |
| **Payment types**     | `ref.transaction_types` | Sale, Authorization, Capture, Void, Refund, Credit                                                |
| **Reasons**           | `ref.reason_codes`      | Why a refund, void, cancel, pause, date change or block happened. Global list + each client's own |
| **Decline reasons**   | `ref.decline_codes`     | Declined by bank, Card details not valid, Duplicate payment blocked, Payment system error         |
| **Event types**       | `ref.event_types`       | order.approved, refund.approved, … (planned)                                                      |

### Payment accounts (`merchant`)

| Label               | Table                        | One row is                                                                                                          | Status |
| ------------------- | ---------------------------- | ------------------------------------------------------------------------------------------------------------------- | ------ |
| **Payment account** | `merchant.provider_accounts` | Your account with a payment company (one NMI login). Its key is kept in the secret store, never in the table        | Built  |
| **MID**             | `merchant.mids`              | One merchant account at the bank, inside a payment account. Has the **descriptor** customers see on their statement | Built  |

### Catalog (`catalog`)

| Label              | Table                     | One row is                                                                                   | Status |
| ------------------ | ------------------------- | -------------------------------------------------------------------------------------------- | ------ |
| **Product**        | `catalog.products`        | One thing you sell (SKU, name, shippable or not)                                             | Built  |
| **Offer**          | `catalog.offers`          | How a product is sold: one-time, trial then subscription, subscription, or prepaid           | Built  |
| **Billing step**   | `catalog.offer_cycles`    | One step of an offer: _step 0 = today's price, step 1 = after 14 days, repeat every 30 days_ | Built  |
| **Campaign**       | `catalog.campaigns`       | One funnel or site: its currency and what's sold there                                       | Built  |
| **Campaign offer** | `catalog.campaign_offers` | An offer placed in a campaign, as the **main offer** or an **upsell**, in order              | Built  |
| **Campaign MID**   | `catalog.campaign_mids`   | A MID this campaign may charge on                                                            | Built  |

### Customers (`crm`)

| Label                             | Table                                  | One row is                                                                                               | Status  |
| --------------------------------- | -------------------------------------- | -------------------------------------------------------------------------------------------------------- | ------- |
| **Customer**                      | `crm.customers`                        | One person. **The same email is the same customer**                                                      | Built   |
| **Address**                       | `crm.addresses`                        | A billing or shipping address. Orders keep a frozen copy, so editing it later never changes an old order | Built   |
| **Card** (payment method)         | `crm.payment_methods`                  | A saved card: brand, last 4, expiry, BIN, bank. **Never the full number or CVV**                         | Built   |
| **Card token**                    | `crm.payment_method_tokens`            | The vault's stand-in for the card number (`tok_…`), used to charge it                                    | Built   |
| **Note**                          | `crm.notes`                            | A comment on a customer, order, subscription or payment                                                  | Built   |
| **Lead**                          | `crm.prospects`                        | Someone who started checkout but hasn't paid                                                             | Planned |
| **Affiliate** / **Sub-affiliate** | `crm.affiliates`, `crm.affiliate_subs` | A traffic source and its sub-ids                                                                         | Planned |

### Sales (`sales`)

| Label                     | Table                                                | One row is                                                                                                        | Status  |
| ------------------------- | ---------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------- | ------- |
| **Order**                 | `sales.orders`                                       | One purchase, and one per subscription billing cycle                                                              | Built   |
| **Order item**            | `sales.order_items`                                  | One product line in an order: the main offer or an upsell                                                         | Built   |
| **Payment** (transaction) | `sales.transactions`                                 | **One call to the bank**: a sale, a retry, a refund or a void. Never edited after the result is in, never deleted | Built   |
| **Order number counter**  | `sales.order_counters`                               | Hands out the next order number per client                                                                        | Built   |
| **Subscription**          | `sales.subscriptions`                                | A recurring plan: next bill date, cycle, status                                                                   | Planned |
| **Card-on-file consent**  | `sales.mandates`, `sales.payment_method_cof_anchors` | The customer's agreement to be charged again, and the first payment that proves it                                | Planned |
| **Scheduled retry**       | `sales.retry_schedules`                              | A planned future retry of a declined rebill                                                                       | Planned |

### Gateway records (`gateway`), planned

| Label                | Table                            | One row is                                     |
| -------------------- | -------------------------------- | ---------------------------------------------- |
| **Gateway record**   | `gateway.gateway_records`        | NMI's own record of a payment, matched to ours |
| **Gateway action**   | `gateway.gateway_record_actions` | Something NMI did to it (settle, refund, …)    |
| **Settlement batch** | `gateway.settlement_batches`     | One day's batch of money actually moving       |
| **Sync position**    | `gateway.gateway_sync_cursors`   | How far we've read NMI's records               |

### Disputes (`disputes`), planned

| Label                 | Table                      | One row is                                                |
| --------------------- | -------------------------- | --------------------------------------------------------- |
| **Chargeback**        | `disputes.disputes`        | A customer asked their bank for the money back            |
| **Chargeback update** | `disputes.dispute_updates` | Each step of it (evidence sent, won, lost)                |
| **Alert**             | `disputes.alerts`          | An early warning (Ethoca, Verifi/RDR) before a chargeback |

### Platform (`platform`)

| Label                                             | Table                                                                                             | One row is                                                                                         | Status                  |
| ------------------------------------------------- | ------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- | ----------------------- |
| **Event**                                         | `platform.events`                                                                                 | One change, recorded once (_order 100245 approved_). Beast Insights and webhooks are fed from here | Built                   |
| **Event reader position**                         | `platform.event_consumers`                                                                        | How far each internal reader has got                                                               | Built                   |
| **API call log**                                  | `platform.api_requests`                                                                           | Every call to our API, in full, secrets hidden                                                     | Built                   |
| **Outgoing call log**                             | `platform.outbound_requests`                                                                      | Every call we make to NMI, VGS and others, in full                                                 | Built                   |
| **Incoming message log**                          | `platform.inbound_messages`, `platform.inbound_receipts`                                          | Every answer and webhook we receive, stored before anything else is done                           | Built                   |
| **Duplicate guard**                               | `platform.idempotency_keys`                                                                       | Remembers each request's key so a repeat never runs twice                                          | Built                   |
| **Webhook endpoint** / **delivery** / **attempt** | `platform.webhook_endpoints`, `platform.webhook_deliveries`, `platform.webhook_delivery_attempts` | Where we send your events, each event sent, each try                                               | Built (sending planned) |

---

## 4. Main fields, with their labels

Fields every table has, not repeated below: `client_id` (**Client**), `id` (**ID**), `created_at` (**Created**), `updated_at` (**Last changed**), `version` (**Version**: bumps on every change, so two people can't overwrite each other), `deactivated_at` (**Deactivated**: we never delete), `extras` (**Extra details**).

### Order (`sales.orders`)

| Field                                                              | Label                                                 | Meaning                                                |
| ------------------------------------------------------------------ | ----------------------------------------------------- | ------------------------------------------------------ |
| `order_no`                                                         | **Order number**                                      | The short number people read out: _100245_             |
| `client_order_ref`                                                 | **Your order reference**                              | Your own site's id for the order                       |
| `order_type`                                                       | **Order type**                                        | Straight sale, trial, subscription first order, rebill |
| `status`                                                           | **Status**                                            | See §5                                                 |
| `customer_id`                                                      | **Customer**                                          |                                                        |
| `campaign_id`                                                      | **Campaign**                                          |                                                        |
| `subscription_id`, `cycle_no`                                      | **Subscription**, **Billing cycle**                   | For rebills: which subscription and which cycle        |
| `parent_order_id`, `root_order_id`                                 | **Previous order**, **First order**                   | Links rebills back to the original sale                |
| `affiliate_ref_raw`, `sub_id_raw`, `click_id`, `utm`               | **Affiliate**, **Sub-id**, **Click id**, **UTM tags** | Where the customer came from                           |
| `landing_url`, `ip`, `user_agent`                                  | **Landing page**, **IP address**, **Browser**         |                                                        |
| `billing_address_snapshot`, `shipping_address_snapshot`            | **Billing address**, **Shipping address**             | Frozen at the time of the order                        |
| `subtotal_amount`, `shipping_amount`, `tax_amount`, `total_amount` | **Subtotal**, **Shipping**, **Tax**, **Total**        | Stored in cents                                        |
| `currency`                                                         | **Currency**                                          |                                                        |
| `is_fraud`, `is_excluded_from_reporting`                           | **Marked as fraud**, **Hidden from reports**          |                                                        |
| `placed_at`                                                        | **Order date**                                        |                                                        |
| `created_by_user_id`, `created_by_api_key_id`                      | **Created by**                                        | A team member or a system                              |

### Order item (`sales.order_items`)

| Field                                           | Label                                        | Meaning                                                        |
| ----------------------------------------------- | -------------------------------------------- | -------------------------------------------------------------- |
| `role`                                          | **Type**                                     | **Main offer** or **Upsell**                                   |
| `product_id`, `offer_id`, `offer_cycle_id`      | **Product**, **Offer**, **Billing step**     |                                                                |
| `quantity`, `unit_price_amount`, `total_amount` | **Quantity**, **Unit price**, **Line total** |                                                                |
| `status`                                        | **Status**                                   | Waiting for payment, Paid, Payment failed, Refunded, Cancelled |

### Payment (`sales.transactions`)

| Field                                            | Label                                      | Meaning                                                                  |
| ------------------------------------------------ | ------------------------------------------ | ------------------------------------------------------------------------ |
| `transaction_type`                               | **Type**                                   | Sale, Refund, Void, …                                                    |
| `charge_role`                                    | **Charge for**                             | **First purchase**, **Upsell** or **Rebill**                             |
| `status`                                         | **Status**                                 | See §5                                                                   |
| `amount`, `currency`                             | **Amount**, **Currency**                   |                                                                          |
| `attempt_no`, `retry_kind`                       | **Attempt**, **Retry type**                | _Attempt 2, Retry on another account_                                    |
| `retry_of_transaction_id`, `root_transaction_id` | **Retry of**, **First attempt**            |                                                                          |
| `parent_transaction_id`                          | **Refund/void of**                         | The sale this reverses                                                   |
| `reason_code_id`                                 | **Reason**                                 | Required for refunds and voids                                           |
| `payment_method_id`                              | **Card**                                   |                                                                          |
| `card_brand`, `card_last4`, `card_bin`           | **Brand**, **Last 4**, **BIN**             | Copied at the time of the payment                                        |
| `provider_account_id`, `mid_id`                  | **Payment account**, **MID**               | Internal; never shown to clients' customers                              |
| `descriptor_sent`                                | **Statement name**                         | What the customer sees on their statement                                |
| `initiated_by`                                   | **Started by**                             | **Customer** (at checkout) or **Merchant** (rebill, refund)              |
| `cof_type`                                       | **Card-on-file type**                      | First use, saved card, recurring, … (card network rules)                 |
| `is_cvv_sent`                                    | **Security code sent**                     | Only on the first customer payment                                       |
| `source`                                         | **Came from**                              | API, Scheduler, Agent, Partner, Import, …                                |
| `failure_source`                                 | **Blocked by**                             | Bank, Gateway rule, Fraud check, Payment system error, Timeout, Not sent |
| `decline_code`                                   | **Decline reason**                         | See §5                                                                   |
| `raw_response_code`, `raw_response_text`         | **Bank code**, **Bank message**            | Exactly as NMI sent it                                                   |
| `provider_txn_id`                                | **NMI transaction ID**                     |                                                                          |
| `auth_code`                                      | **Approval code**                          |                                                                          |
| `avs_result_raw`, `cvv_result_raw`               | **Address check**, **Security code check** |                                                                          |
| `requested_at`, `processed_at`                   | **Sent at**, **Answered at**               |                                                                          |
| `actor_user_id`, `actor_api_key_id`              | **Done by**                                | Who did it                                                               |

### Customer (`crm.customers`) and card (`crm.payment_methods`)

| Field                                                      | Label                                                                | Meaning                                                                         |
| ---------------------------------------------------------- | -------------------------------------------------------------------- | ------------------------------------------------------------------------------- |
| `customer_no`                                              | **Customer number**                                                  | _C7F3A91B2_                                                                     |
| `email`, `phone`, `first_name`, `last_name`                | **Email**, **Phone**, **First name**, **Last name**                  |                                                                                 |
| `status`, `block_reason_code_id`                           | **Status**, **Block reason**                                         | Active, Blocked, Inactive                                                       |
| `merged_into_customer_id`                                  | **Merged into**                                                      | When two customer records are joined                                            |
| `display_label`                                            | **Card**                                                             | _Visa •4242_                                                                    |
| `brand`, `last4`, `exp_month`/`exp_year`, `bin`, `funding` | **Brand**, **Last 4**, **Expiry**, **BIN**, **Credit/debit/prepaid** |                                                                                 |
| `issuer_name`, `issuer_country`                            | **Card bank**, **Bank country**                                      |                                                                                 |
| `fingerprint`                                              | **Card fingerprint**                                                 | Same card = same fingerprint, across customers. Used for fraud and retry limits |
| `cof_status`                                               | **Can be charged again**                                             | None, Yes (established), Not valid                                              |
| `status`                                                   | **Card status**                                                      | Active, Expired, Replaced, Closed, Revoked, Inactive                            |

### Catalog and MIDs

| Field                                   | Label                                   | Meaning                                                  |
| --------------------------------------- | --------------------------------------- | -------------------------------------------------------- |
| `offers.offer_kind`                     | **Offer type**                          | One-time, Trial then subscription, Subscription, Prepaid |
| `offer_cycles.cycle_no`                 | **Step**                                | 0 = first charge                                         |
| `offer_cycles.price_amount`             | **Price**                               |                                                          |
| `offer_cycles.days_to_next`             | **Days until next charge**              |                                                          |
| `offer_cycles.is_trial`, `is_repeating` | **Trial**, **Repeats**                  |                                                          |
| `campaigns.campaign_no`                 | **Campaign number**                     |                                                          |
| `campaign_offers.role`, `position`      | **Main or upsell**, **Order shown**     |                                                          |
| `mids.name`, `alias`                    | **MID name**, **Short name**            |                                                          |
| `mids.descriptor`, `descriptor_phone`   | **Statement name**, **Statement phone** |                                                          |
| `mids.mcc`                              | **Business category (MCC)**             |                                                          |
| `mids.gateway_no`                       | **Gateway number**                      | Internal ordering; never shown to clients                |
| `mids.status`                           | **MID status**                          | Active, Inactive, Closed                                 |

---

## 5. Stored values and their labels

| Field           | Stored value                                             | Label                                                              |
| --------------- | -------------------------------------------------------- | ------------------------------------------------------------------ |
| Order status    | `pending`                                                | Pending                                                            |
|                 | `approved`                                               | Approved                                                           |
|                 | `declined`                                               | Declined                                                           |
|                 | `partially_refunded`                                     | Partially refunded                                                 |
|                 | `refunded`                                               | Refunded                                                           |
|                 | `voided`                                                 | Voided                                                             |
|                 | `failed`                                                 | Failed                                                             |
|                 | `cancelled`                                              | Cancelled                                                          |
|                 | `rejected`                                               | Rejected (we refused it before charging, e.g. a blocked customer)  |
| Payment status  | `pending` / `processing`                                 | Pending                                                            |
|                 | `requires_action`                                        | Waiting for customer                                               |
|                 | `unknown`                                                | Checking with bank                                                 |
|                 | `approved` / `declined` / `failed` / `cancelled`         | Approved / Declined / Failed / Cancelled                           |
| Decline reason  | `generic_decline`                                        | Declined by bank                                                   |
|                 | `invalid_card_data`                                      | Card details not valid                                             |
|                 | `duplicate_transaction`                                  | Duplicate payment blocked                                          |
|                 | `provider_error`                                         | Payment system error                                               |
| Retry type      | `cascade`                                                | Retry on another account                                           |
|                 | `customer_resubmit`                                      | Customer tried again                                               |
|                 | `dunning`                                                | Scheduled retry                                                    |
|                 | `reprocess`                                              | Reprocessed                                                        |
|                 | `manual`                                                 | Manual retry                                                       |
| Item status     | `pending` / `paid` / `failed` / `refunded` / `cancelled` | Waiting for payment / Paid / Payment failed / Refunded / Cancelled |
| Customer status | `active` / `blocked` / `inactive`                        | Active / Blocked / Inactive                                        |
| Item type       | `main` / `upsell`                                        | Main offer / Upsell                                                |

A value not in this list (we may add some) is shown with its first letter capitalised and `_` as spaces.

---

## 6. Rules that hold everywhere

1. **Every row belongs to one client**, and the database itself blocks reading another client's rows.
2. **Nothing is deleted.** Records are deactivated, cancelled or reversed with a new row.
3. **Payments are a ledger.** A payment's result is never edited; a refund is a new payment. The database refuses a refund larger than what's left.
4. **Money is stored in cents** (whole numbers), with its currency.
5. **Card numbers and CVVs are never stored**, only the vault's token and the safe details (brand, last 4, expiry, BIN).
6. **Every change writes an event**, in the same step as the change.
7. **Every call in and out is logged in full**, with secrets hidden.
8. **Routing stays internal.** Which MID was used is stored; how it was chosen is never shown to clients.

---

## 7. Terms

| Term                             | Meaning                                                                                   |
| -------------------------------- | ----------------------------------------------------------------------------------------- |
| **Client**                       | A company using the CRM (our customer). Its own buyers are **customers**                  |
| **Campaign**                     | One funnel or site that sells offers                                                      |
| **Offer**                        | A product plus how it bills (price, trial, recurring)                                     |
| **Billing step** (offer cycle)   | One step of an offer's billing plan                                                       |
| **Main offer / Upsell**          | The first product bought / an extra product offered right after                           |
| **Straight sale**                | A one-time purchase, no subscription                                                      |
| **Trial**                        | A low first price, then a subscription starts                                             |
| **Rebill**                       | A later subscription charge, as its own order                                             |
| **Payment account**              | An account with a payment company (one NMI login)                                         |
| **MID**                          | A merchant account at the bank that payments are processed on. A campaign can use several |
| **Gateway**                      | The service that sends the payment to the bank (NMI)                                      |
| **Card vault**                   | The certified store that keeps real card numbers (VGS). We only hold its tokens           |
| **Token / alias**                | The vault's stand-in for a card number (`tok_…`)                                          |
| **BIN**                          | The first 6–8 digits of a card; identifies the bank and card type                         |
| **Fingerprint**                  | A code that's the same for the same card, without revealing it                            |
| **Descriptor**                   | The name on the customer's card statement                                                 |
| **Cascade**                      | After a decline, one automatic try on another MID. The customer is charged at most once   |
| **Unknown / Checking with bank** | Sent, no answer yet. Never sent again; checked automatically                              |
| **Void**                         | Cancel a payment before it settles                                                        |
| **Refund**                       | Return money after it settled                                                             |
| **Settlement**                   | When the money actually moves                                                             |
| **Chargeback**                   | The customer's bank takes the money back                                                  |
| **Alert**                        | An early warning before a chargeback, so you can refund first                             |
| **Card on file (COF)**           | A saved card the customer agreed can be charged again                                     |
| **CIT / MIT**                    | A payment the **c**ustomer started (checkout) / the **m**erchant started (rebill)         |
| **AVS / CVV check**              | The bank's address and security-code checks                                               |
| **Idempotency key**              | A one-time code on each request so a repeat never charges twice                           |
| **Event**                        | A recorded change (_order approved_), sent to reports and webhooks                        |
| **Webhook**                      | We call your system when an event happens                                                 |
| **Sandbox**                      | A full test copy with test cards and no real money                                        |
