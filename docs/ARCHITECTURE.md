# Architecture

A **modular monolith**: one codebase, one Docker image, two processes.

```
            ┌───────────── crm-backend image ─────────────┐
client ───► │ API (Express)          Worker                │ ───► NMI (through VGS outbound)
checkout    │  request pipeline       workflow runner       │ ───► Beast routing API
 (via VGS)  │  module routers         jobs (partitions, …)  │ ───► VGS card API, email
            └──────────────┬──────────────────┬────────────┘
                           ▼                  ▼
                 Postgres 16 (one DB per environment, RLS per client)
                           │
                           └── platform.events (outbox) ──► ClickHouse feed, client webhooks
```

## Layers

| Folder                 | Holds                                                                              | May import                                                         |
| ---------------------- | ---------------------------------------------------------------------------------- | ------------------------------------------------------------------ |
| `src/platform/`        | db + `withClient`, events, redaction, logger, ids, money, config, errors           | platform only                                                      |
| `src/adapters/<name>/` | Clients for NMI, VGS, routing, email. Each has a `fake.ts` with the same interface | platform                                                           |
| `src/modules/<name>/`  | One business area: router, schemas, service, repo, workflows                       | platform, adapters, other modules' `service.ts`, `src/api` helpers |
| `src/api/`             | Express app and the request pipeline                                               | platform, modules, adapters                                        |
| `src/worker/`          | Workflow runner and jobs                                                           | platform, modules, adapters                                        |

Enforced by ESLint (`boundaries/dependencies` and `no-restricted-imports`).

## The request pipeline (`src/api/app.ts`)

1. **request-id:** `Request-Id` header, child logger.
2. **request-log:** writes every call to `platform.api_requests` with full, redacted bodies and headers, including rejected calls.
3. **JSON body**, limited to 1 MB.
4. **auth:** `Authorization: Bearer sk_test_…`, looked up by hash through `platform.find_api_key`.
5. **idempotency:** `Idempotency-Key` is required on every POST. The same key and body replays the first answer; the same key with a different body returns 409.
6. **Module routers:** `validate()` (Zod), then the service.
7. **errors:** one format, `{ error: { code, message, details?, request_id } }`.

## Data rules

- Every client table has `client_id`, composite keys `(client_id, id)`, and RLS. See DATABASE.md.
- Ids are UUIDv7, made by the app (`platform/ids.ts`).
- Every change writes a `platform.events` row in the same transaction (the outbox). Publishers read events; other systems never read CRM tables.

## Background work

The worker runs our own workflows on `platform.workflow_runs`. It claims rows with `SKIP LOCKED` and serves one client at a time. **A money step is never re-run automatically.** After a crash or timeout it goes to `unknown` and waits for the resolver. Partitions are created ahead by the worker, because `pg_partman` isn't allowed on Azure.

Worker jobs (`src/worker/main.ts`, each with its interval):

| Job                   | Every | What                                                                                                                                                                                                                                             |
| --------------------- | ----- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `event-consumers`     | 2 s   | Hands new `platform.events` to each consumer in `src/worker/consumers.ts`, client by client, in commit order. A consumer's position is in `platform.event_consumers`; delivery is at-least-once, so consumers use the event id to ignore repeats |
| `partitions`          | 1 h   | Keeps the current month + 3 created for every partitioned table                                                                                                                                                                                  |
| `idempotency-cleanup` | 1 h   | Deletes idempotency keys older than 7 days (a listed delete exception)                                                                                                                                                                           |

A module that reacts to events (feed, webhooks, postbacks) adds a `Consumer` to `src/worker/consumers.ts`.
