# Beast CRM data model: high-level design and terms

> **Internal: for the team.** It describes the data in plain words, with the field names and their labels; it doesn't name database tables (the migrations in `db/migrations` do). For clients, use `CLIENT-DATA-OVERVIEW.md` (plain words, no field names) and `CLIENT-GUIDE.md`.

What the CRM stores, how it fits together, and the plain-language name for every table, field and value. The same words are used on screens (`crm-frontend/src/lib/labels.ts`) and in the client guide (`CLIENT-GUIDE.md`). Column-level detail: `beast-crm-docs/SCHEMA-SPEC.md` (v3.1) + `SCHEMA-V4-CHANGES.md`; the migrations in `db/migrations` are the final word.

**Status:** everything planned for launch is built: **86 tables** (migrations `20261211*` and `20261212*`). Not built, on purpose:

| Not built                                                                             | Why                                                                                                                                         |
| ------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
| Fulfillment (shipments, returns), 3D Secure records, customer messages, custom fields | Deferred until after launch by SCHEMA-V4-CHANGES §4 (approved). Their design stays in the spec; adding them later changes no existing table |
| Reconciliation (deposits, fees, reserves, bank lines)                                 | Not in the launch scope (v4 §4). Built once we have real processor and bank files to parse                                                  |
| MID caps                                                                              | Caps live in the Beast routing database; the CRM reads them through the routing API (v4 §5 Q3)                                              |

---

## 1. The big picture

The database is split into **9 areas**. Each area owns one kind of data. An area may point to the areas above it, never below. Beast Insights and other systems read **events**, never the database directly.

```mermaid
flowchart TB
  ref["Reference lists<br/>types, reasons, codes"]
  access["Access<br/>clients, team, keys, outside CRMs"]
  merchant["Payment accounts<br/>provider accounts, MIDs, funding"]
  catalog["Catalog<br/>products, offers, campaigns, sites"]
  crm["Customers<br/>people, cards, leads, affiliates, blocklist"]
  sales["Sales<br/>orders, payments, subscriptions, retries"]
  provider["Provider records<br/>NMI's own copy, settlements"]
  disputes["Disputes<br/>chargebacks, alerts"]
  platform["Platform<br/>events, logs, webhooks, postbacks, workflows, imports, signals"]
  ref -.-> access
  access --> merchant --> catalog --> crm --> sales
  sales --> provider
  sales --> disputes
  sales --> platform
```

| #   | Area (label)         | Holds                                                                                               | Tables |
| --- | -------------------- | --------------------------------------------------------------------------------------------------- | ------ |
| 1   | **Reference lists**  | Fixed lists: types, reasons, decline and advice codes, currencies, countries, event names           | 16     |
| 2   | **Access**           | Your company account, your team's logins and 2FA, API keys, logins to outside CRMs                  | 7      |
| 3   | **Payment accounts** | Accounts with payment companies, the MIDs inside them, where the money lands and when               | 6      |
| 4   | **Catalog**          | What you sell, how it bills, which funnel and website sells it                                      | 9      |
| 5   | **Customers**        | People, addresses, saved cards, notes, leads, affiliates, blocklist, postback setup                 | 11     |
| 6   | **Sales**            | Orders, their items, every payment, subscriptions, consent, planned retries                         | 8      |
| 7   | **Provider records** | NMI's own record of each payment and settlement, to check ours against                              | 4      |
| 8   | **Disputes**         | Chargebacks, their updates, pre-chargeback alerts                                                   | 3      |
| 9   | **Platform**         | The event log, full logs of every call in and out, webhooks, postbacks, workflows, imports, signals | 22     |

---

## 2. How the main records connect

> A **customer** places an **order** on a **campaign**, through a **site**, often sent by an **affiliate**. The order has **order items** (the main offer, then upsells). Each item is paid by **payments** on a saved **card** through a **MID**. A refund or void is a new payment pointing to the sale. A subscription item starts a **subscription**, backed by the customer's **consent** (mandate); each billing cycle creates a new order. A **chargeback** or **alert** is matched back to the payment it's about.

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
  PAYMENT ||--o{ PROVIDER_RECORD : "matched to"
  PAYMENT ||--o{ CHARGEBACK : "disputed by"
  PAYMENT ||--o{ ALERT : "alert on"
```

---

## 3. Every table, with its label

### Reference lists

Global lists; a new type is a **new row**, never a database change. The app can't edit them (migrations only), except reasons, where a client may add its own.

| Label                       | Holds                                                                                                                    |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| **Currencies**              | ISO codes with their decimals: USD 2, JPY 0, KWD 3                                                                       |
| **Countries**               | ISO codes: US, GB, IN                                                                                                    |
| **Payment companies**       | NMI, VGS, Ethoca, Verifi, RocketMetrics, Everflow, Sticky, Konnektive, VRIO, Checkout Champ, PostHog, and what each does |
| **Payment method families** | Card, Wallet, Bank debit, Pay later, Crypto, …                                                                           |
| **Payment method types**    | Card today; Apple Pay, ACH, SEPA, Klarna, … are new rows later                                                           |
| **Order types**             | Straight sale, Trial, Subscription first order, Rebill, Upsell order                                                     |
| **Payment types**           | Sale, Authorization, Capture, Void, Refund, Credit, Return, …                                                            |
| **Reasons**                 | Why a refund, void, cancel, pause, restart, date change, block or reject happened                                        |
| **Decline reasons**         | Declined by bank, Card details not valid, Duplicate payment blocked, Payment system error                                |
| **Next-step advice**        | What the network says to do: Don't try again, Retry after 24 hours, Get updated card, …                                  |
| **Code translations**       | Turns each provider's raw code (NMI 200, 300, …) into our decline reason and advice                                      |
| **Network retry limits**    | Visa / Mastercard caps on retries, as data                                                                               |
| **Event names**             | order.approved, refund.approved, subscription.cancelled, … (44 names)                                                    |
| **Money line types**        | Sale, Refund, Chargeback, fees, reserve holds and releases (for reconciliation)                                          |
| **Money line translations** | Turns a processor's raw line type into ours                                                                              |
| **Provider currency rules** | Where a provider's API uses different decimals from ISO                                                                  |

### Access

| Label                 | One row is                                                                                    |
| --------------------- | --------------------------------------------------------------------------------------------- |
| **Client**            | One company using the CRM. Every other row belongs to exactly one client                      |
| **Team member**       | One person who logs in: Owner, Admin, Agent or Viewer                                         |
| **Login session**     | One signed-in browser                                                                         |
| **2FA method**        | An authenticator app, SMS or email code for a team member (the secret is in the secret store) |
| **Invite**            | An invitation link sent to a new team member                                                  |
| **API key**           | One key a system uses to call the API: Client, Partner, Provider or Internal                  |
| **Outside CRM login** | A connection to another CRM we import from (Sticky, Konnektive, …)                            |

### Payment accounts

| Label                 | One row is                                                                        |
| --------------------- | --------------------------------------------------------------------------------- |
| **Payment account**   | An account with a payment company (one NMI login). Its key is in the secret store |
| **MID**               | One merchant account at the bank, with the **statement name** customers see       |
| **Processor account** | Who sends the money (an acquirer or processor relationship, one portal login)     |
| **Bank account**      | Where the money lands. Only the last 4 digits are stored                          |
| **Funding terms**     | When a MID's money arrives (T+2), fees, reserves. Dated; periods can't overlap    |
| **MID identifiers**   | The numbers processor and bank files use for a MID, so we can match them          |

### Catalog

| Label              | One row is                                                                                          |
| ------------------ | --------------------------------------------------------------------------------------------------- |
| **Product**        | One thing you sell (SKU, name, shippable or not)                                                    |
| **Offer**          | How a product is sold: one-time, trial then subscription, subscription, or prepaid                  |
| **Billing step**   | One step of an offer: _step 0 = today's price, step 1 = after 14 days, repeat every 30 days_        |
| **Campaign**       | One sales bucket: its currency, MIDs and offers                                                     |
| **Campaign offer** | An offer placed in a campaign, as the **main offer** or an **upsell**, in order                     |
| **Campaign MID**   | A MID this campaign may charge on                                                                   |
| **Site**           | A storefront: brand, support contacts, terms and cancel pages. A new white-label skin is a new site |
| **Site domain**    | A web address for a site                                                                            |
| **Site MID**       | A MID a site may use (only if acquirers approve MIDs per website)                                   |

### Customers

| Label               | One row is                                                                       |
| ------------------- | -------------------------------------------------------------------------------- |
| **Customer**        | One person. **The same email is the same customer**                              |
| **Address**         | A billing or shipping address. Orders keep a frozen copy                         |
| **Card**            | A saved card: brand, last 4, expiry, BIN, bank. **Never the full number or CVV** |
| **Card token**      | The vault's stand-in for the card number (`tok_…`), used to charge it            |
| **Note**            | A comment on a customer, order, subscription or payment                          |
| **Lead**            | Someone who started checkout but hasn't paid: Open, Converted or Abandoned       |
| **Affiliate**       | A traffic source, with its payout (CPA) and network                              |
| **Sub-affiliate**   | A sub-id under an affiliate                                                      |
| **Affiliate site**  | A site an affiliate sends to (or owns, if exclusive)                             |
| **Blocklist entry** | An email, phone, IP, card, BIN, address or customer we refuse (or review)        |
| **Postback setup**  | When and how to tell an affiliate network about a sale, refund or chargeback     |

### Sales

| Label                     | One row is                                                                                          |
| ------------------------- | --------------------------------------------------------------------------------------------------- |
| **Order**                 | One purchase, and one per subscription billing cycle                                                |
| **Order item**            | One product line in an order: the main offer or an upsell                                           |
| **Payment** (transaction) | **One call to the bank**: sale, retry, refund or void. Never edited after the result, never deleted |
| **Order number counter**  | Hands out the next order number per client                                                          |
| **Subscription**          | A recurring plan: status, next bill date and amount, current cycle                                  |
| **Consent** (mandate)     | The customer's agreement to be charged again: terms, amount, interval, when and how they agreed     |
| **Card-on-file link**     | The first customer payment per payment account, which later automatic charges point back to         |
| **Scheduled retry**       | A planned future retry of a declined payment                                                        |

### Provider records

| Label                | One row is                                                |
| -------------------- | --------------------------------------------------------- |
| **Provider record**  | NMI's own record of a payment, matched to ours            |
| **Provider action**  | Something NMI did to it: sale, settle, refund, chargeback |
| **Settlement batch** | One batch of payments NMI settled, with totals            |
| **Sync position**    | How far we've read each payment account's records         |

### Disputes

| Label                 | One row is                                               |
| --------------------- | -------------------------------------------------------- |
| **Chargeback**        | A customer asked their bank for the money back           |
| **Chargeback update** | Each step of it (evidence due, won, lost)                |
| **Alert**             | An early warning (Ethoca, CDRN, RDR) before a chargeback |

### Platform

| Label                               | One row is                                                                                     |
| ----------------------------------- | ---------------------------------------------------------------------------------------------- |
| **Event**                           | One change, recorded once (_order 100245 approved_). Feeds Beast Insights, webhooks, postbacks |
| **Event reader position**           | How far each internal reader has got, per client                                               |
| **API call log**                    | Every call to our API, in full, secrets hidden                                                 |
| **Outgoing call log**               | Every call we make to NMI, VGS and others, in full                                             |
| **Incoming message log**            | Every answer and webhook we receive, stored before anything else                               |
| **Webhook receipt**                 | One provider webhook, so a repeat is processed once                                            |
| **Duplicate guard**                 | Each request's key, so a repeat never runs twice                                               |
| **Webhook endpoint**                | Where we send a client's events                                                                |
| **Webhook delivery / try**          | One event sent to an endpoint, and each try with its full request and answer                   |
| **Postback job / try**              | One postback to fire, and each try with the full URL and answer                                |
| **Blocklist hit**                   | Each time a blocklist entry matched, and what happened                                         |
| **Workflow run / step**             | A background job (rebill, retry, reminder) and its steps                                       |
| **Outside id**                      | Links an id in another CRM (a Sticky order number) to our record                               |
| **Import batch / record / mapping** | One import run, each record read (kept as evidence), and how their values map to ours          |
| **Identity link**                   | An outside identity (PostHog id, Everflow transaction id) linked to a customer or order        |
| **Signal name / signal**            | A named data point (funnel time, VPN flag, fraud score) and each value observed                |

---

## 4. Main fields, with their labels

Fields most tables have, not repeated below: `client_id` (**Client**), `id` (**ID**), `created_at` (**Created**), `updated_at` (**Last changed**), `version` (**Version**: bumps on every change, so two people can't overwrite each other), `deactivated_at` (**Deactivated**: we never delete), `extras` (**Extra details**), `origin` (**Created here or imported**), `source_account_id` / `import_record_id` (**Imported from**).

### Order

| Field                                                              | Label                                                                        | Meaning                                                |
| ------------------------------------------------------------------ | ---------------------------------------------------------------------------- | ------------------------------------------------------ |
| `order_no`                                                         | **Order number**                                                             | The short number people read out: _100245_             |
| `client_order_ref`                                                 | **Your order reference**                                                     | Your own site's id for the order                       |
| `order_type`                                                       | **Order type**                                                               | Straight sale, trial, subscription first order, rebill |
| `status`                                                           | **Status**                                                                   | See §5                                                 |
| `customer_id`, `campaign_id`, `site_id`                            | **Customer**, **Campaign**, **Site**                                         |                                                        |
| `subscription_id`, `cycle_no`                                      | **Subscription**, **Billing cycle**                                          | For rebills                                            |
| `parent_order_id`, `root_order_id`                                 | **Previous order**, **First order**                                          | Links rebills back to the original sale                |
| `prospect_id`                                                      | **Lead**                                                                     | The lead this order came from                          |
| `affiliate_id`, `affiliate_sub_id`                                 | **Affiliate**, **Sub-affiliate**                                             | Matched from what the checkout sent                    |
| `affiliate_ref_raw`, `sub_id_raw`, `click_id`, `sub_ids`, `utm`    | **Affiliate (as sent)**, **Sub-id**, **Click id**, **Sub-ids**, **UTM tags** | Exactly as the checkout sent them                      |
| `landing_url`, `ip`, `user_agent`, `device_id`                     | **Landing page**, **IP address**, **Browser**, **Device**                    |                                                        |
| `billing_address_snapshot`, `shipping_address_snapshot`            | **Billing address**, **Shipping address**                                    | Frozen at the time of the order                        |
| `subtotal_amount`, `shipping_amount`, `tax_amount`, `total_amount` | **Subtotal**, **Shipping**, **Tax**, **Total**                               | Stored in cents                                        |
| `is_fraud`, `is_excluded_from_reporting`                           | **Marked as fraud**, **Hidden from reports**                                 |                                                        |
| `placed_at`                                                        | **Order date**                                                               |                                                        |
| `created_by_user_id`, `created_by_api_key_id`                      | **Created by**                                                               | A team member or a system                              |

### Payment

| Field                                                                           | Label                                                          | Meaning                                                                  |
| ------------------------------------------------------------------------------- | -------------------------------------------------------------- | ------------------------------------------------------------------------ |
| `transaction_type`                                                              | **Type**                                                       | Sale, Refund, Void, …                                                    |
| `charge_role`                                                                   | **Charge for**                                                 | **First purchase**, **Upsell** or **Rebill**                             |
| `status`                                                                        | **Status**                                                     | See §5                                                                   |
| `amount`, `currency`                                                            | **Amount**, **Currency**                                       |                                                                          |
| `attempt_no`, `retry_kind`                                                      | **Attempt**, **Retry type**                                    | _Attempt 2, Retry on another account_                                    |
| `retry_of_transaction_id`, `root_transaction_id`                                | **Retry of**, **First attempt**                                |                                                                          |
| `parent_transaction_id`                                                         | **Refund/void of**                                             | The sale this reverses                                                   |
| `reason_code_id`                                                                | **Reason**                                                     | Required for refunds and voids                                           |
| `payment_method_id`, `card_brand`, `card_last4`, `card_bin`, `card_fingerprint` | **Card**, **Brand**, **Last 4**, **BIN**, **Card fingerprint** | Copied at the time of the payment                                        |
| `provider_account_id`, `mid_id`                                                 | **Payment account**, **MID**                                   | Internal; never shown to customers                                       |
| `descriptor_sent`                                                               | **Statement name**                                             | What the customer sees on their statement                                |
| `initiated_by`                                                                  | **Started by**                                                 | **Customer** (checkout) or **Merchant** (rebill, refund)                 |
| `cof_type`, `cof_anchor_id`, `mandate_id`                                       | **Card-on-file type**, **First payment link**, **Consent**     | Card network rules for saved-card charges                                |
| `is_cvv_sent`                                                                   | **Security code sent**                                         | Only on the first customer payment                                       |
| `source`                                                                        | **Came from**                                                  | API, Scheduler, Agent, Partner, Import, …                                |
| `failure_source`                                                                | **Blocked by**                                                 | Bank, Gateway rule, Fraud check, Payment system error, Timeout, Not sent |
| `decline_code`, `advice_code`                                                   | **Decline reason**, **Next-step advice**                       | See §5                                                                   |
| `raw_response_code`, `raw_response_text`                                        | **Bank code**, **Bank message**                                | Exactly as NMI sent it                                                   |
| `provider_txn_id`, `auth_code`                                                  | **NMI transaction ID**, **Approval code**                      |                                                                          |
| `avs_result_raw`, `cvv_result_raw`                                              | **Address check**, **Security code check**                     |                                                                          |
| `requested_at`, `processed_at`                                                  | **Sent at**, **Answered at**                                   |                                                                          |
| `actor_user_id`, `actor_api_key_id`                                             | **Done by**                                                    |                                                                          |

### Subscription

| Field                                                   | Label                                                 | Meaning                                                             |
| ------------------------------------------------------- | ----------------------------------------------------- | ------------------------------------------------------------------- |
| `status`                                                | **Status**                                            | See §5                                                              |
| `offer_id`, `quantity`                                  | **Offer**, **Quantity**                               |                                                                     |
| `origin_order_id`                                       | **Started by order**                                  |                                                                     |
| `payment_method_id`                                     | **Card charged**                                      |                                                                     |
| `current_cycle_no`                                      | **Current cycle**                                     |                                                                     |
| `next_bill_at`, `next_amount`                           | **Next bill date**, **Next amount**                   |                                                                     |
| `original_next_bill_at`                                 | **Original bill date**                                | Before anyone changed it                                            |
| `offer_snapshot`                                        | **Billing plan**                                      | Frozen at purchase, so price changes don't hit existing subscribers |
| `paused_at`, `paused_until`, `pause_reason_code_id`     | **Paused on**, **Paused until**, **Pause reason**     |                                                                     |
| `cancelled_at`, `cancel_reason_code_id`, `cancelled_by` | **Cancelled on**, **Cancel reason**, **Cancelled by** | Customer, Agent, System, Alert, Dispute, Blocklist                  |

### Customer and card

| Field                                                      | Label                                                                | Meaning                                        |
| ---------------------------------------------------------- | -------------------------------------------------------------------- | ---------------------------------------------- |
| `customer_no`                                              | **Customer number**                                                  | _C7F3A91B2_                                    |
| `email`, `phone`, `first_name`, `last_name`                | **Email**, **Phone**, **First name**, **Last name**                  |                                                |
| `status`, `block_reason_code_id`                           | **Status**, **Block reason**                                         | Active, Blocked, Inactive                      |
| `merged_into_customer_id`                                  | **Merged into**                                                      | When two customer records are joined           |
| `display_label`                                            | **Card**                                                             | _Visa •4242_                                   |
| `brand`, `last4`, `exp_month`/`exp_year`, `bin`, `funding` | **Brand**, **Last 4**, **Expiry**, **BIN**, **Credit/debit/prepaid** |                                                |
| `issuer_name`, `issuer_country`                            | **Card bank**, **Bank country**                                      |                                                |
| `fingerprint`                                              | **Card fingerprint**                                                 | Same card = same fingerprint, across customers |
| `cof_status`                                               | **Can be charged again**                                             | None, Yes, Not valid                           |

### Chargeback and alert

| Field                                                   | Label                                                              | Meaning                                                      |
| ------------------------------------------------------- | ------------------------------------------------------------------ | ------------------------------------------------------------ |
| `provider_case_id`, `network_case_id`                   | **Case number**, **Network case number**                           |                                                              |
| `case_type`                                             | **Stage**                                                          | Inquiry, Chargeback, Pre-arbitration, Arbitration            |
| `reason_code`, `reason_normalized`                      | **Bank reason code**, **Reason**                                   | e.g. Visa 10.4 → Fraud                                       |
| `chargeback_on`, `response_due_at`                      | **Chargeback date**, **Reply by**                                  |                                                              |
| `status`                                                | **Status**                                                         | See §5                                                       |
| `alert_source`, `alert_type`                            | **Alert from**, **Alert type**                                     | Ethoca, CDRN, RDR, … / Fraud, Dispute                        |
| `respond_by`, `is_refunded_by_network`                  | **Reply by**, **Already refunded by the network**                  | RDR alerts refund automatically, so we must not refund again |
| `arn`, `card_bin`, `card_last4`, `txn_on`, `txn_amount` | **ARN**, **BIN**, **Last 4**, **Payment date**, **Payment amount** | Used to find the payment it's about                          |
| `transaction_id`, `order_id`, `match_status`            | **Payment**, **Order**, **Matched**                                | Matched, Unmatched, Needs review                             |

### Catalog, sites, MIDs, affiliates

| Field                                                    | Label                                                          | Meaning                                                           |
| -------------------------------------------------------- | -------------------------------------------------------------- | ----------------------------------------------------------------- |
| `offer_kind`                                             | **Offer type**                                                 | One-time, Trial then subscription, Subscription, Prepaid          |
| `cycle_no`, `price_amount`, `days_to_next`               | **Step**, **Price**, **Days until next charge**                | 0 = first charge                                                  |
| `campaign_no`, `site_no`                                 | **Campaign number**, **Site number**                           |                                                                   |
| `brand_name`, `support_email`, `terms_url`, `cancel_url` | **Brand**, **Support email**, **Terms page**, **Cancel page**  |                                                                   |
| `descriptor`, `descriptor_phone`, `mcc`                  | **Statement name**, **Statement phone**, **Business category** |                                                                   |
| `gateway_no`                                             | **Gateway number**                                             | Internal; never shown to clients                                  |
| `external_ref`, `cpa_amount`                             | **Affiliate id**, **Payout per sale**                          |                                                                   |
| `match_type`, `action`, `applies_to`                     | **Block by**, **Action**, **Applies to**                       | Email, IP, card, … / Block or Review / Initial, Upsell, Rebill, … |

---

## 5. Stored values and their labels

| Field               | Stored value                                                                                             | Label                                                                                          |
| ------------------- | -------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| Order status        | `pending` / `approved` / `declined`                                                                      | Pending / Approved / Declined                                                                  |
|                     | `partially_refunded` / `refunded` / `voided`                                                             | Partially refunded / Refunded / Voided                                                         |
|                     | `failed` / `cancelled` / `rejected`                                                                      | Failed / Cancelled / Rejected (refused before charging, e.g. blocklist)                        |
| Payment status      | `pending` / `processing`                                                                                 | Pending                                                                                        |
|                     | `requires_action`                                                                                        | Waiting for customer                                                                           |
|                     | `unknown`                                                                                                | Checking with bank                                                                             |
|                     | `approved` / `declined` / `failed` / `cancelled`                                                         | Approved / Declined / Failed / Cancelled                                                       |
| Decline reason      | `generic_decline` / `invalid_card_data` / `duplicate_transaction` / `provider_error`                     | Declined by bank / Card details not valid / Duplicate payment blocked / Payment system error   |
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

A value not in this list (we may add some) is shown with its first letter capitalised and `_` as spaces.

---

## 6. Rules that hold everywhere

These are enforced by the database itself, and `test/platform/schema-rules.test.ts` fails if a new table breaks one.

1. **Every row belongs to one client.** Row-level security blocks reading another client's rows, and every link between tables includes the client, so a row can't point at another client's data.
2. **Nothing is deleted.** Records are deactivated, cancelled or reversed with a new row. The app has no DELETE right anywhere except the 7-day duplicate guard.
3. **Payments are a ledger.** A payment's result is filled once and never edited; a refund is a new payment; the database refuses a refund larger than what's left.
4. **Logs and evidence are insert-only:** events, call logs, imports, signals, postback and webhook tries, blocklist hits, chargeback updates, provider actions. Consent records change only forward (new terms = a new row).
5. **A money step is never re-run.** If a charge has no answer it stays _Checking with bank_; a workflow's money step can't be retried.
6. **Money is stored in cents** (whole numbers), with its currency.
7. **Card numbers and CVVs are never stored**, only the vault's token and the safe details.
8. **Every change writes an event**, in the same step as the change. **Every call in and out is logged in full**, with secrets hidden.
9. **A blocked order creates no payment**: it's _Rejected_ before reaching the bank.
10. **Routing stays internal.** Which MID was used is stored; how it was chosen is never shown to clients.

---

## 7. Terms

| Term                                 | Meaning                                                                                                          |
| ------------------------------------ | ---------------------------------------------------------------------------------------------------------------- |
| **Client**                           | A company using the CRM (our customer). Its own buyers are **customers**                                         |
| **Campaign**                         | A sales bucket: currency, MIDs and offers                                                                        |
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
| **Payment account**                  | An account with a payment company (one NMI login)                                                                |
| **MID**                              | A merchant account at the bank that payments are processed on                                                    |
| **Processor / Acquirer**             | The companies that move the money from the card network to the merchant's bank                                   |
| **Funding terms / Reserve**          | When a MID's money arrives / money the processor holds back for a while against chargebacks                      |
| **Gateway**                          | The service that sends the payment to the bank (NMI)                                                             |
| **Card vault / Token**               | The certified store that keeps real card numbers (VGS) / its stand-in (`tok_…`)                                  |
| **BIN / Fingerprint**                | The first 6–8 digits of a card / a code that's the same for the same card, without revealing it                  |
| **Descriptor**                       | The name on the customer's card statement                                                                        |
| **Cascade**                          | After a decline the bank allows retrying, one automatic try on another MID. The customer is charged at most once |
| **Checking with bank** (unknown)     | Sent, no answer yet. Never sent again; checked automatically                                                     |
| **Void / Refund / Settlement**       | Cancel before the money moves / return it after / when the money actually moves                                  |
| **Settlement batch**                 | A group of payments the gateway settled together                                                                 |
| **Card on file / Consent** (mandate) | A saved card the customer agreed can be charged again / the record of that agreement                             |
| **CIT / MIT**                        | A payment the **c**ustomer started (checkout) / the **m**erchant started (rebill)                                |
| **Chargeback / ARN**                 | The customer's bank takes the money back / the reference number the networks use to find the payment             |
| **Alert** (Ethoca, CDRN, RDR)        | An early warning before a chargeback, so you can refund first. RDR refunds automatically                         |
| **AVS / CVV check**                  | The bank's address and security-code checks                                                                      |
| **Idempotency key**                  | A one-time code on each request so a repeat never charges twice                                                  |
| **Event / Webhook**                  | A recorded change / our call to your system when one happens                                                     |
| **Workflow**                         | A background job (rebill, retry, reminder), with each step recorded                                              |
| **Import / Outside id**              | Data read from another CRM / that CRM's id for a record, linked to ours                                          |
| **Signal**                           | A named data point about a customer or order (funnel time, fraud score), for Beast AI                            |
| **Sandbox**                          | A full test copy with test cards and no real money                                                               |
