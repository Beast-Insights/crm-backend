# Rules for AI-written code in crm-backend

Read `docs/CONVENTIONS.md` first. These are the rules most often broken. Never break them:

1. **Module shape:** `src/modules/<name>/{router,schemas,service,repo}.ts` + tests. Start a module with `npm run new:module`. Other modules call only `service.ts`.
2. **Every query on client data goes through `withClient(db, ctx.clientId, tx => …)`.** Never query client tables on bare `db`. SQL lives only in `repo.ts`.
3. **Every change writes an event** with `writeEvent(tx, ctx, …)` in the same transaction.
4. **Money is integer cents.** Convert only at the API edge with `src/platform/money.ts`. Never floats.
5. **Never charge twice.** Never retry or re-send a charge whose result is unknown. A money step that crashed goes to `unknown`, not back to the queue. See `docs/PAYMENTS.md`.
6. **Never log, store or return** card numbers, CVVs, the CVV alias (`tok_…` in a cvv field), secrets, passwords or 2FA codes. Use the logger (`ctx.log`), never `console`.
7. **No DELETE anywhere.** Deactivate instead. Insert-only tables get corrections as new rows.
8. **Migrations are additive** and never edited after merge. Start them with the `SET LOCAL lock_timeout/statement_timeout` lines. Run `npm run db:types` after.
9. **Validation:** Zod schemas in `schemas.ts`, `z.strictObject` for request bodies, named `<Action><Thing><Body|Query|Response>`.
10. **Style:** named exports only, `type` not `interface`, kebab-case files, `AppError` for errors, async/await only.
11. **Tests** cover the failure paths (validation, another client's data, idempotency; for money: decline, unknown, duplicate, over-refund).
12. **Outside calls only through `callProvider`** (`src/platform/provider-http.ts`), so every request and answer is logged. Webhooks are logged with `logInboundMessage` before the signature check.
13. Before finishing: `npm run format && npm run lint && npm run typecheck && npm test`, and `npm run openapi` if routes changed.
