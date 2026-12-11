# VGS: how card data reaches us (sandbox)

Card numbers and CVVs never reach our servers. A checkout sends the card to the **VGS inbound host**, VGS swaps the number and CVV for aliases (`tok_…`) and forwards the request to our API. When we charge, our call to NMI goes through the **VGS outbound proxy**, which swaps the aliases back on the way out. See ADR 0003 and `docs/PAYMENTS.md`.

```
checkout ──card──▶ VGS inbound host ──aliases──▶ our API (POST /v1/orders)
                                                     │
our API ──aliases──▶ VGS outbound proxy ──card──▶ NMI (transact.php) / VGS card API (/cards)
```

## Vault settings (sandbox vault, dashboard → Vault → Routes)

### 1. Inbound route: checkout → our API

| Setting       | Value                                                                     |
| ------------- | ------------------------------------------------------------------------- |
| Upstream host | The API's public URL: the ngrok URL locally, the sandbox API URL in Azure |
| Filter 1      | `POST`, path `/v1/orders`, content type `application/json`                |
|               | Field `$.payment.card.number` → **Redact**, storage **Persistent**        |
|               | Field `$.payment.card.cvv` → **Redact**, storage **Volatile**             |

- The CVV must be **Volatile**: storing it persistently breaks PCI rules, and the outbound reveal (Volatile) then fails to match it.
- Volatile aliases last about **1 hour** (crm-spikes V4). The API never sends a CVV alias older than 55 minutes.

### 2. Outbound route: our API → NMI

| Setting       | Value                                                                        |
| ------------- | ---------------------------------------------------------------------------- |
| Upstream host | `sandbox.nmi.com`                                                            |
| Filter        | `POST`, content type `application/x-www-form-urlencoded`, operation **Form** |
|               | Fields `ccnumber` and `cvv` → **Reveal**                                     |

- **No classifier tag on the `cvv` field.** With `Tags to include: cvv` VGS doesn't reveal it, and NMI answers 300 "CVV must be 3 or 4 digits" (crm-spikes, 10 Dec retest).

### 3. Outbound route: our API → VGS card API

The API asks VGS's card API for the card's BIN, last 4, brand and fingerprint. It sends the alias, and this route reveals it.

| Setting       | Value                                                          |
| ------------- | -------------------------------------------------------------- |
| Upstream host | `sandbox.vgsapi.com`                                           |
| Filter        | `POST`, path `/cards`, content type `application/vnd.api+json` |
|               | Field `$.data.attributes.pan` → **Reveal**                     |

### Credentials (local `.env`, never committed)

| Variable                                      | From                                                           |
| --------------------------------------------- | -------------------------------------------------------------- |
| `VGS_VAULT_ID`                                | Vault id (`tnt…`)                                              |
| `VGS_PROXY_USERNAME` / `VGS_PROXY_PASSWORD`   | Routes → Access credentials (outbound proxy login)             |
| `VGS_CMP_CLIENT_ID` / `VGS_CMP_CLIENT_SECRET` | Service account with `cards:create` and `cards:read`           |
| `VGS_CA_PATH`                                 | The sandbox certificate, `certs/vgs-sandbox-ca.pem` by default |

## Try it

1. `npm run db:seed -- --env sandbox` (demo catalog, NMI sandbox account, MIDs A and B).
2. Start the API (on the sandbox database), then `ngrok http 4100`. Set the inbound route's upstream to the ngrok URL.
3. `npm run demo:order`: sends NMI's public test Visa through the inbound host. Expect **201, Approved**. Add `--upsell` to then charge the $19.99 upsell on the saved card (sent straight to the API, no card details): expect the upsell item `paid`, and at NMI a second sale on the same processor with `stored_credential_indicator=used` and `initial_transaction_id` set.
4. `npm run demo:order -- --decline`: $0.50, which the NMI sandbox declines. Expect **201, Declined**, after one cascade try on MID B **without the CVV**.

If the API logs show a raw card number anywhere, stop: the inbound route isn't redacting. Check the field paths above.
