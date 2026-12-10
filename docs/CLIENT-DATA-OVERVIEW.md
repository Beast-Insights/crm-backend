# Beast CRM: how your data fits together

A plain-language overview for business owners and teams: what the CRM keeps, how the pieces connect, and what each word means. What each status means, why payments are declined and how refunds work are in the companion guide, _Beast CRM: how it works_.

---

## 1. The big picture

Everything in the CRM belongs to one of eight groups:

| Group                       | What it holds                                                                                         |
| --------------------------- | ----------------------------------------------------------------------------------------------------- |
| **Your account and team**   | Your company, the people who log in, and the keys your website and partners use to connect            |
| **Payment accounts**        | Your merchant accounts with payment companies, and where and when the money is paid out to you        |
| **What you sell**           | Products, how they're priced and billed, the funnels that sell them, and your websites                |
| **Customers**               | The people who buy, their saved cards, leads who haven't bought yet, and the affiliates who send them |
| **Orders and payments**     | Every purchase, and every charge, retry, refund and cancellation on it                                |
| **Subscriptions**           | Recurring plans, their billing dates, and the customer's agreement to be charged again                |
| **Disputes**                | Chargebacks, and early-warning alerts that come before them                                           |
| **History and connections** | A record of every change, and what we send to and receive from your other systems                     |

```mermaid
flowchart LR
  sell["What you sell<br/>products, offers, campaigns, websites"]
  pay["Payment accounts<br/>where cards are charged"]
  cust["Customers<br/>people, cards, leads, affiliates"]
  orders["Orders and payments"]
  subs["Subscriptions"]
  disp["Disputes"]
  hist["History and connections"]
  sell --> orders
  pay --> orders
  cust --> orders
  orders --> subs
  subs -->|"each billing date"| orders
  orders --> disp
  orders --> hist
```

---

## 2. How a sale ties everything together

1. A **customer** lands on one of your **websites**, often sent by an **affiliate**. If they start checkout, they're a **lead**.
2. They buy an **offer** (a product at a price) in a **campaign**. That's an **order**: first the **main offer**, then any **upsells** they add.
3. Their card is saved as a **saved card** on the customer. The full number goes to a certified card vault, never to us or to you.
4. We charge the card through one of the campaign's **payment accounts**. Each attempt is a **payment**. If the bank declines, we may **retry once on another payment account**.
5. If the offer is a subscription, the order starts a **subscription**, backed by the customer's **consent** to be charged again. Every billing date creates a **new order** for that cycle.
6. Later, a **refund** or **void** is a new payment on the same order, with a **reason**. A **chargeback** or **alert** from the bank is matched back to the payment it's about.
7. Every step is written to the **activity history**, sent to your systems by **webhook** if you want it, and reported to the affiliate by **postback**.

---

## 3. Every part, in simple words

### Your account and team

| Term               | What it is                                                                                              |
| ------------------ | ------------------------------------------------------------------------------------------------------- |
| **Your account**   | Your company in the CRM. Everything below belongs to it, and no other company can see it                |
| **Team member**    | A person who logs in. Each has a role: **Owner**, **Admin**, **Agent** (customer support) or **Viewer** |
| **Two-step login** | A code from an app, text or email, on top of the password                                               |
| **Invite**         | How you add a team member: they get a link by email                                                     |
| **API key**        | How your website, or a partner you allow, connects to the CRM. Each key is limited to what it needs     |
| **Connected CRM**  | Another CRM you're moving from. We can bring its customers and orders across                            |

### Payment accounts

| Term                | What it is                                                                                              |
| ------------------- | ------------------------------------------------------------------------------------------------------- |
| **Payment account** | Your account with a payment company (gateway). A campaign can use several                               |
| **MID**             | One merchant account at the bank that cards are charged through                                         |
| **Statement name**  | What the customer sees on their card statement for that MID. Also called the _descriptor_               |
| **Processor**       | The company that moves the money from the card networks to your bank                                    |
| **Bank account**    | Where the money is paid out. We keep only the last 4 digits                                             |
| **Payout terms**    | When each MID's money reaches you (for example two days later), its fees, and any **reserve** held back |

### What you sell

| Term                    | What it is                                                                                                                               |
| ----------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| **Product**             | Something you sell, with its own SKU. _Glow Serum 30 ml_                                                                                 |
| **Offer**               | A product plus how it's sold: **one-time**, **trial then subscription**, **subscription**, or **prepaid**. _Glow Serum, $49.99 one-time_ |
| **Billing plan**        | The steps of an offer: _today $4.95, then $49.99 after 14 days, then every 30 days_                                                      |
| **Campaign**            | One sales funnel: its currency, the offers sold in it, and the payment accounts it charges through                                       |
| **Main offer / Upsell** | The first thing bought / an extra offer shown right after                                                                                |
| **Website**             | A storefront with its brand, web address, support email and phone, and terms and cancel pages. Several can share one campaign            |

### Customers

| Term                          | What it is                                                                                                      |
| ----------------------------- | --------------------------------------------------------------------------------------------------------------- |
| **Customer**                  | One person. **The same email is always the same customer**, however many orders they place                      |
| **Customer number**           | A short reference you can read out on the phone: _C7F3A91B2_                                                    |
| **Address**                   | A billing or shipping address. Each order keeps a copy as it was on the day                                     |
| **Saved card**                | Brand, last 4 digits and expiry (_Visa •4242, 12/29_). The full number and security code are never stored by us |
| **Note**                      | A comment your team adds to a customer, order, subscription or payment                                          |
| **Lead**                      | Someone who started checkout but didn't pay. It links to their order if they buy later                          |
| **Affiliate / Sub-affiliate** | A traffic source that sends you customers, and a sub-source under it, with what they earn per sale              |
| **Blocklist**                 | Emails, phones, cards, IP addresses or addresses you refuse, or want to review before charging                  |
| **Postback**                  | How we tell an affiliate network about a sale, refund or chargeback, so their numbers match yours               |

### Orders and payments

| Term                         | What it is                                                                                                     |
| ---------------------------- | -------------------------------------------------------------------------------------------------------------- |
| **Order**                    | One purchase: what, by whom, for how much, from which website and affiliate                                    |
| **Order number**             | The short reference people use: _100245_                                                                       |
| **Order item**               | One product line in an order: the main offer or an upsell                                                      |
| **Payment**                  | One attempt to move money: a **sale**, a **refund**, a **void**, or a **retry**. An order can have several     |
| **Retry on another account** | After a decline, one automatic second try on a different payment account. The customer is charged at most once |
| **Scheduled retry**          | A later try planned for a failed subscription payment                                                          |
| **Reason**                   | Every refund, void, cancel, pause or block needs one, picked from a list you can extend                        |

### Subscriptions

| Term                       | What it is                                                                                                  |
| -------------------------- | ----------------------------------------------------------------------------------------------------------- |
| **Subscription**           | A recurring plan: its status, the next billing date and amount, and which cycle it's on                     |
| **Billing cycle / Rebill** | Each repeat charge. It creates its own order, linked back to the first one                                  |
| **Consent**                | The customer's agreement to be charged again: the terms, amount and how often, and when and how they agreed |
| **Price lock**             | A subscriber keeps the price they signed up at, even if you change the offer later                          |
| **Pause / Cancel**         | Stops billing for a while, or for good, always with a reason and who did it                                 |

### Disputes

| Term                  | What it is                                                                                                               |
| --------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| **Chargeback**        | The customer asked their bank for the money back. Its stage (inquiry, chargeback, arbitration), reason and reply-by date |
| **Chargeback update** | Each step it goes through, until it's won, lost or accepted                                                              |
| **Alert**             | An early warning (Ethoca, CDRN, RDR) before a chargeback, so you can refund first. **RDR** refunds on its own            |

### History and connections

| Term                         | What it is                                                                                               |
| ---------------------------- | -------------------------------------------------------------------------------------------------------- |
| **Activity history**         | Every change, recorded once with who made it and when: _order 100245 approved_, _refund of $10 by Maria_ |
| **Webhook**                  | We call your system the moment something happens, so it stays in step                                    |
| **Payment company's record** | The payment company's own copy of each payment. We check ours against it, so nothing is missed           |
| **Settlement**               | When money actually moves. The payment company settles payments in daily batches                         |
| **Import**                   | Data brought across from another CRM. We keep the original as received, as evidence                      |
| **Signals**                  | Facts about a customer or order (time in the funnel, a VPN, a fraud score) used by Beast Insights        |

---

## 4. What the CRM always guarantees

1. **Your data is yours alone.** No other company can see or link to it.
2. **Nothing is deleted.** Records are cancelled, deactivated or reversed with a new entry, so the history is always complete.
3. **Every change is recorded**, with who made it and when.
4. **A customer is never charged twice by mistake.** A payment without an answer is never sent again; we check it with the bank instead.
5. **You can't refund more than was paid**, even if two people try at once.
6. **Card numbers and security codes never reach the CRM.** They stay in a certified card vault (PCI DSS Level 1).
7. **Money is exact.** Amounts are kept to the cent, always with their currency.
8. **A blocked customer is refused before any charge.**

---

## 5. Coming later

Shipping and returns, 3-D Secure checks, messages to customers, your own custom fields, and matching payouts to your bank statements.

---

## 6. Words A–Z

| Word                   | Meaning                                                                                          |
| ---------------------- | ------------------------------------------------------------------------------------------------ |
| **Acquirer**           | The bank that holds your merchant account                                                        |
| **Affiliate**          | A partner who sends you customers, usually paid per sale                                         |
| **Alert**              | An early warning before a chargeback                                                             |
| **BIN**                | The first 6 to 8 digits of a card. Tells us the card's bank and country, without the full number |
| **Campaign**           | A sales funnel: currency, offers and payment accounts                                            |
| **Card on file**       | A saved card the customer agreed can be charged again                                            |
| **Cascade**            | Our automatic retry on another payment account after a decline                                   |
| **Chargeback**         | The customer's bank takes the money back                                                         |
| **Checking with bank** | We sent a payment and are waiting for the answer. It's never sent twice                          |
| **Consent**            | The customer's agreement to repeat charges                                                       |
| **CPA**                | What an affiliate earns per sale                                                                 |
| **CVV**                | The 3 or 4 digit security code. Used once, never stored                                          |
| **Descriptor**         | The name on the customer's card statement                                                        |
| **Gateway**            | The service that sends payments to the bank                                                      |
| **Lead**               | Someone who started checkout but hasn't paid                                                     |
| **MID**                | A merchant account that cards are charged through                                                |
| **Postback**           | Our report to an affiliate network about a sale, refund or chargeback                            |
| **Rebill**             | A later subscription charge                                                                      |
| **Refund**             | Money given back after the payment settled                                                       |
| **Reserve**            | Money the processor holds back for a while, against chargebacks                                  |
| **Sandbox**            | A full test copy with test cards and no real money                                               |
| **Settlement**         | When the money actually moves                                                                    |
| **Straight sale**      | A one-time purchase, with no subscription                                                        |
| **Token**              | The card vault's stand-in for a card number. Useless to anyone else                              |
| **Trial**              | A low first price before a subscription starts                                                   |
| **Upsell**             | An extra offer shown right after the first purchase                                              |
| **Void**               | Cancelling a payment the same day, before the money moves                                        |
| **Webhook**            | Our call to your system when something happens                                                   |
