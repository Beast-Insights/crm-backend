# Public API rules

Every endpoint, field by field: `docs/API-REFERENCE.md`. Full rules: `docs/API-DESIGN.md` (and `beast-crm-docs/ORDERS-API.md` part A1). In short:

| Rule          | Detail                                                                                                                                                                     |
| ------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Versioning    | Paths start with `/v1`. Date-based `api_version` per API key; additive changes only within a version                                                                       |
| Auth          | `Authorization: Bearer sk_test_…` (sandbox) / `sk_live_…` (live)                                                                                                           |
| Idempotency   | `Idempotency-Key` is required on every POST. Same key + same body → the first result (`Idempotent-Replayed: true`). Same key + different body → `409 IDEMPOTENCY_CONFLICT` |
| Errors        | `{ "error": { "code": "UPPER_SNAKE", "message": "…", "details": …, "request_id": "req_…" } }`                                                                              |
| Validation    | Unknown fields are rejected (`400 VALIDATION_FAILED`), so a typo is never silently dropped                                                                                 |
| Money         | Decimal strings in the API (`"54.04"`), plus a `currency`                                                                                                                  |
| Times         | ISO 8601 in UTC                                                                                                                                                            |
| Ids           | Prefixed, e.g. `ord_01a2…` (`src/platform/public-id.ts`); UUIDs inside                                                                                                     |
| Field names   | snake_case                                                                                                                                                                 |
| No DELETE     | Deactivate or cancel endpoints instead                                                                                                                                     |
| Never exposed | `mid_id`, `gateway_no`, routing ids, or why a MID was chosen (product rule 1)                                                                                              |
| Request-Id    | Every response has a `Request-Id` header. Quote it in support requests                                                                                                     |

**Contract:** `openapi/openapi.yaml` is generated from the route schemas (`npm run openapi`). CI fails if it's out of date, and oasdiff fails on breaking changes. `crm-frontend` builds its types from this file.
