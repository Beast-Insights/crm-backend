# Testing

| Level             | Where                                              | Runs on                                                                                                                          |
| ----------------- | -------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| Unit              | `src/**/*.test.ts` next to the code                | plain Node                                                                                                                       |
| Integration / API | `src/modules/**/router.test.ts`, `test/platform/*` | a **real Postgres 16**: every `npm test` creates `crm_test_<timestamp>`, applies roles + all migrations, and drops it at the end |
| Smoke             | `test/smoke/` (with deploys)                       | the deployed sandbox                                                                                                             |

- Tests connect as **`crm_test_app`**, a normal app role. A superuser skips RLS, so isolation can only be proven this way.
- `adminDb()` (superuser) is only for seeding data across clients.
- Use the factories in `test/setup/factories.ts` (`createClient`, `createApiKey`). Don't copy fixtures between tests.
- Outside services use fakes; CI never calls real providers. Payments: `test/setup/payments.ts` has a **fake NMI** (a local server that answers like the sandbox: approve, decline under $1.00, a void answering with the sale's id; or, per test, `DROP` for no answer and `GARBAGE` for an unreadable one), a **fake VGS** (fixed card details; the outbound "proxy" is the fake NMI itself) and `seedPaymentsClient` (an NMI account, MIDs A and B, one $49.99 offer).
- The money path is in `src/modules/orders/router.test.ts`: the charge (orderid = our id, CVV on attempt 1 only), cascade (once, no CVV, never on duplicates, provider errors, never-retry declines or past a network limit), unknown (no answer or unreadable: 202, never re-sent), idempotency, raw card rejected, refunds (partial, over-refund, repeat, unknown counts against the cap), voids, and another client's data. The provider sync is in `src/modules/provider-sync/provider-sync.test.ts`: the fake NMI also dates every action, answers date-range queries page by page, and rewrites a sale's `order_id` when a void is sent, as the sandbox does; tests change its ledger to make NMI disagree with us. The status checker is in `src/modules/orders/status-check.test.ts`: the fake NMI keeps a ledger of what it did (a `DROP`ped answer was still done; `NEVER_ARRIVED` was not) and answers `query.php` from it; every check asserts no money call was made.
- Name tests by behaviour: `it('rejects a refund above the remaining amount')`.
- Every module tests: the happy path, validation, idempotency, another client's data, and for money: decline, unknown result, duplicate, over-refund.

CI runs the same suite against a `postgres:16` service container.
