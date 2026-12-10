# Beast CRM: how it works

A plain-language guide for clients. It explains what the CRM keeps, how an order goes through, and what each status on screen means. Your developers get the technical API guide separately. How all the pieces connect, and every term in simple words, is in _Beast CRM: how your data fits together_ (`CLIENT-DATA-OVERVIEW.md`).

---

## 1. The building blocks

| What you see              | What it is                                                                                                                                               |
| ------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Product**               | Something you sell, with its own SKU. Example: _Glow Serum 30 ml_                                                                                        |
| **Offer**                 | How a product is sold: the price, and whether it's a one-time purchase, a trial, or a subscription. Example: _Glow Serum, $49.99 one-time_               |
| **Campaign**              | One sales funnel or website. It holds the offers sold there, the currency, and the payment accounts used to charge                                       |
| **Customer**              | One person, recognised by their email. The same email is always the same customer, however many orders they place                                        |
| **Card**                  | A card saved on the customer. You only ever see the brand, the last 4 digits and the expiry (_Visa •4242, 12/29_). The full number is never stored by us |
| **Order**                 | One purchase: what was bought, by whom, for how much                                                                                                     |
| **Payment** (transaction) | One attempt to charge, refund or cancel money on a card. An order can have several (for example, a declined try and then a successful one)               |
| **Note**                  | A free-text comment your team adds to a customer, order or payment                                                                                       |

Every record has a reference you can read out on the phone: the **order number** (_#100245_) and the **customer number** (_C7F3A91B2_).

---

## 2. How an order goes through

1. **The customer checks out on your site.** Card details go straight to our secure card vault, never through your servers or ours in readable form.
2. **We create the order** and find (or create) the customer by email.
3. **We charge the card** through one of the campaign's payment accounts.
4. **If the bank declines**, we may try **once more on another payment account**, automatically. The customer is never charged twice.
5. **You get the result:** _Approved_, _Declined_ or _Pending_ (see below).

> **Pending is rare and safe.** It means the bank hasn't answered yet. We never charge again while we wait; the order updates on its own within minutes.

---

## 3. What the statuses mean

### Order status

| Label                  | Meaning                                                                                | What to do                                                          |
| ---------------------- | -------------------------------------------------------------------------------------- | ------------------------------------------------------------------- |
| **Pending**            | Waiting for the bank's answer                                                          | Nothing. It updates on its own. Don't ask the customer to pay again |
| **Approved**           | Paid                                                                                   | Ship it                                                             |
| **Declined**           | The bank said no                                                                       | Ask the customer for another card, or to contact their bank         |
| **Partially refunded** | Part of the money was given back                                                       |                                                                     |
| **Refunded**           | All the money was given back                                                           |                                                                     |
| **Voided**             | Cancelled before the money moved. It won't appear on the customer's statement          |                                                                     |
| **Failed**             | We couldn't send the payment (for example, the campaign has no payment account set up) | Contact us                                                          |
| **Cancelled**          | Stopped before it was paid                                                             |                                                                     |
| **Rejected**           | We refused it before charging (for example, a blocked customer)                        | Check the customer's record                                         |

### Payment status

| Label                                | Meaning                                                  |
| ------------------------------------ | -------------------------------------------------------- |
| **Approved**                         | The bank accepted it                                     |
| **Declined**                         | The bank refused it                                      |
| **Failed**                           | It was blocked before reaching the bank (see the reason) |
| **Pending** / **Checking with bank** | Sent, answer not received yet. We check it automatically |
| **Cancelled**                        | Stopped before it was sent                               |

### Payment type

| Label                        | Meaning                                                                            |
| ---------------------------- | ---------------------------------------------------------------------------------- |
| **Sale**                     | Money taken from the card                                                          |
| **Refund**                   | Money given back after it was taken                                                |
| **Void**                     | A sale cancelled the same day, before it settled. Faster and cheaper than a refund |
| **Retry on another account** | A second try after a decline, made automatically                                   |

### Item status (each product in an order)

| Label                   | Meaning |
| ----------------------- | ------- |
| **Waiting for payment** |         |
| **Paid**                |         |
| **Payment failed**      |         |
| **Refunded**            |         |
| **Cancelled**           |         |

---

## 4. Why a payment was declined

What you'll see, and what to tell the customer:

| Label                         | What it means                                                                                     | What to tell the customer                                                                     |
| ----------------------------- | ------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------- |
| **Declined by bank**          | The card's bank refused, usually without saying why                                               | "Your bank declined the payment. Please try another card or contact your bank."               |
| **Card details not valid**    | The number, expiry or security code was wrong                                                     | "Please check your card details and try again."                                               |
| **Duplicate payment blocked** | The same card and amount was just charged a moment ago, so it was blocked to protect the customer | "It looks like this order already went through. Please check your email before trying again." |
| **Payment system error**      | A problem on the payment side, not the card                                                       | "Something went wrong on our side. Please try again in a few minutes."                        |

We also show the **security checks** from the bank: whether the **address matched** and whether the **security code (CVV) matched**.

---

## 5. Refunds and voids

- **Void** a payment the same day if the customer wants to cancel. Nothing appears on their statement.
- **Refund** a payment afterwards, in full or in part. You can refund several times, but **never more than was paid**. The CRM stops you if you try.
- Every refund and void needs a **reason**. You pick one from a list, so reports can show _why_ money went back:

| Refund reasons                        | Void reasons                        |
| ------------------------------------- | ----------------------------------- |
| Customer asked for a refund           | Customer asked to cancel the charge |
| Product not received                  | Duplicate charge                    |
| Product not as described              | Suspected fraud                     |
| Customer did not recognize the charge | Other                               |
| Duplicate charge                      |                                     |
| Avoid a chargeback                    |                                     |
| Other                                 |                                     |

You can add your own reasons as well. Other actions have their own lists (cancel a subscription, pause, restart, change a date, block a customer).

---

## 6. Finding a customer or order

Search by any of these:

- **Email** (exact)
- **Phone number**
- **Last name**
- **Last 4 digits of the card**
- **Customer number** (_C7F3A91B2_) or **order number** (_100245_)
- **Your own order reference**, if your site sends one

---

## 7. Keeping cards safe

- Card numbers and security codes are stored in a **certified card vault** (PCI DSS Level 1), never in the CRM.
- Your team sees only **brand, last 4 digits and expiry**.
- The security code is used **once**, for the first payment, and then thrown away, as card rules require.
- Every action (who refunded what, when, and why) is **recorded and can't be edited**.

---

## 8. Sandbox: trying it safely

Your **sandbox** is a full copy of the CRM that uses test cards and moves no real money. It's marked **SANDBOX** at the top of every screen. Use it to train your team and test your website before going live.

Test cards that always work in the sandbox: **Visa 4111 1111 1111 1111**, any future expiry, any 3-digit code. To see a decline, use an amount under **$1.00**.

---

## 9. Words you'll see

| Word                | Meaning                                                                                         |
| ------------------- | ----------------------------------------------------------------------------------------------- |
| **Payment account** | Your merchant account with a payment company. A campaign can use several                        |
| **Descriptor**      | The name the customer sees on their card statement                                              |
| **Chargeback**      | The customer asked their bank to take the money back. Costly, so worth preventing with a refund |
| **Settled**         | The money has actually moved. After this, a void is no longer possible; use a refund            |
| **Card on file**    | A saved card the customer agreed can be charged again (for subscriptions)                       |
| **Upsell**          | An extra product offered right after the first purchase                                         |
