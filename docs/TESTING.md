# Testing

| Level             | Where                                              | Runs on                                                                                                                          |
| ----------------- | -------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| Unit              | `src/**/*.test.ts` next to the code                | plain Node                                                                                                                       |
| Integration / API | `src/modules/**/router.test.ts`, `test/platform/*` | a **real Postgres 16**: every `npm test` creates `crm_test_<timestamp>`, applies roles + all migrations, and drops it at the end |
| Smoke             | `test/smoke/` (with deploys)                       | the deployed sandbox                                                                                                             |

- Tests connect as **`crm_test_app`**, a normal app role. A superuser skips RLS, so isolation can only be proven this way.
- `adminDb()` (superuser) is only for seeding data across clients.
- Use the factories in `test/setup/factories.ts` (`createClient`, `createApiKey`). Don't copy fixtures between tests.
- Outside services (NMI, VGS, routing) use the fakes in `src/adapters/*/fake.ts`. CI never calls real providers.
- Name tests by behaviour: `it('rejects a refund above the remaining amount')`.
- Every module tests: the happy path, validation, idempotency, another client's data, and for money: decline, unknown result, duplicate, over-refund.

CI runs the same suite against a `postgres:16` service container.
