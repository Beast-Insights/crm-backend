# 0003: Card intake through the VGS inbound route

Date: 10 Dec 2026 · Status: accepted (tested in the sandbox, 9 Dec)

**Decision:**

- The client's checkout posts card data to the VGS inbound route. VGS swaps the number (persistent alias) and the CVV (volatile alias, about 1 hour) and forwards the request to our API.
- Our API looks up the card details (BIN-8, brand, funding, issuer, fingerprint) in the VGS card API.
- Charges go through the VGS outbound route to NMI, which reveals the aliases.

**Consequences:**

- Our systems never hold raw card data.
- Inbound filters must match content type by prefix and cover every card path.
- Our API rejects any non-alias card field.
- The outbound CVV filter has no classifier: `INCLUDE: cvv` blocked the reveal, and VGS has been asked why.
