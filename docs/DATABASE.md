# Database

Postgres 16 on the Beast Insights Azure server. Each environment has its own database:

| Env     | Database                                                            | Migrated by               |
| ------- | ------------------------------------------------------------------- | ------------------------- |
| local   | `crm_dev` on your machine                                           | you: `npm run db:migrate` |
| tests   | `crm_test_<timestamp>`, created and dropped by every `npm test` run | the test setup            |
| sandbox | `beast_crm_sandbox`                                                 | CI, on merge to `main`    |
| live    | `beast_crm_live` (later)                                            | CI, with manual approval  |

Source of truth for tables: `beast-crm-docs/SCHEMA-SPEC.md` + `SCHEMA-V4-CHANGES.md`. The whole launch schema (86 tables) is built; what each kind of record is, in plain words (no table names), and what is deliberately not built: `docs/DATA-MODEL.md`.

## Migrations (dbmate)

- `npm run db:new <name>` creates `db/migrations/<timestamp>_<name>.sql` with `-- migrate:up` and `-- migrate:down`.
- Start every `up` with:
  ```sql
  SET LOCAL lock_timeout = '5s';
  SET LOCAL statement_timeout = '60s';
  ```
- **Additive only.** Never edit or delete a merged migration. CI blocks both. Fix forward with a new migration.
- Name every constraint and index: `<table>_<cols>_{pkey|key|fkey|idx|check}`.
- After migrating, run `npm run db:types` and commit `src/platform/db-types.ts` and `db/schema.sql`.
- CI runs squawk on the `up` part of new migrations.

## Client isolation (RLS)

- Every client table: `client_id bigint NOT NULL`, primary key `(client_id, id)`, and foreign keys `(client_id, x_id)`, so a row can't point at another client's row.
- `SELECT platform.enable_client_rls('schema.table');` adds `ENABLE` + `FORCE` RLS and the `client_isolation` policy.
- The app sets the client per transaction through `withClient()` (`set_config('app.client_id', …, true)`). With no client set, reads return nothing and writes fail. This is tested in `test/platform/rls.test.ts`.
- Exceptions (documented in their migration): `access.clients` and `access.api_keys` are not FORCE, so the `platform.find_api_key` lookup can run before the client is known. `platform.signal_keys` and `ref.reason_codes` have global rows (`client_id` null) readable by every client.
- `test/platform/schema-rules.test.ts` checks these rules against the live catalog: RLS and `client_id` on every client table, `client_id` in every foreign key, no DELETE grants, every partitioned table in the partition job with a default partition. A new table that breaks one fails CI.
- **Before launch**, migrations that alter existing tables may add validated constraints in one step (`-- squawk-ignore-file …` with the reason). **After launch**, use `NOT VALID` then `VALIDATE` in separate migrations.

## Helpers (from the foundation migration)

| Helper                                       | Use                                                                                                                          |
| -------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| `platform.enable_client_rls(tbl)`            | Client isolation on a new table                                                                                              |
| `platform.make_insert_only(tbl)`             | Insert-only table: UPDATE and DELETE fail                                                                                    |
| `platform.set_updated_at()`                  | `BEFORE UPDATE` trigger for mutable tables                                                                                   |
| `platform.create_monthly_partitions(tbl, n)` | Monthly partitions. Every partitioned table also gets a `DEFAULT` partition and is listed in `src/worker/jobs/partitions.ts` |
| `platform.check_reason_code()`               | Trigger for any table with `reason_code_id`: blocks pointing at another client's reason code (foreign keys skip RLS)         |
| `platform.check_reason_code_columns(cols…)`  | The same check for reason columns with other names, e.g. `('pause_reason_code_id', 'cancel_reason_code_id')`                 |
| `platform.active_client_ids()`               | Client ids for worker jobs, which then run per client under RLS                                                              |

## Shared reference data (`ref`)

- `ref.currencies` (ISO 4217, with `minor_units`) and `ref.countries` (ISO 3166 + `XK`): changed by migration only; app roles can read, not write.
- `ref.reason_codes`: the reasons picked on every state change. Global rows (`client_id` NULL) are offered to every client; a client can add its own. RLS: global rows are readable by all, a client's rows only by that client.

## Demo data

`npm run db:seed` (local) or `npm run db:seed -- --env sandbox` creates the demo client `999001` and a demo API key, printed once. Re-running updates the key's scopes; `--new-key` issues another. Never run against live.

## The owner and RLS

`access.clients` and `access.api_keys` use RLS **without FORCE**: the SECURITY DEFINER lookups (`find_api_key`, `active_client_ids`) run as the database owner and must see every client. Every other client table uses FORCE. Locally the owner is a superuser and bypasses RLS anyway, so a mistake here only shows on the sandbox: check SECURITY DEFINER functions there.

## Roles

Group roles (NOLOGIN), shared by every CRM database on the server (`db/roles.sql`):

| Role               | Used by                                                     |
| ------------------ | ----------------------------------------------------------- |
| `crm_app_rw`       | API                                                         |
| `crm_app_auth`     | API-key and login lookups (SECURITY DEFINER functions only) |
| `crm_app_webhook`  | Inbound webhooks, before the client is known                |
| `crm_app_worker`   | Worker                                                      |
| `crm_ops_readonly` | People reading data                                         |

Login users are per environment (`crm_sandbox_api`, `crm_sandbox_worker`, `crm_sandbox_owner`, …). Each database grants CONNECT only to its own environment's users, so a sandbox login can't open the live database.

App roles get SELECT, INSERT and UPDATE, **never DELETE**. The only exceptions are listed plumbing tables, e.g. the worker deletes `platform.idempotency_keys` after 7 days.

## Server facts (checked 10 Dec 2026)

- **Connect to `beastinsights-database.postgres.database.azure.com` from the app, with `sslmode=verify-full`.** `db.beastinsights.com` is an alias that the server's certificate doesn't cover; psql and DataGrip connect anyway (they don't check the hostname with `require`), but the Node driver refuses.

- PostgreSQL 16.15, Azure Flexible Server.
- Allowed extensions: `pgcrypto`, `uuid-ossp` only. No `pg_partman`, no `btree_gist`. `pg_cron` runs only from the `postgres` database, so we don't use it.
- Shared with the 1 TB Beast database: keep migrations and queries light.
