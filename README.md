# crm-backend

The Beast CRM API, background worker and database migrations.
Product and design docs live in [`beast-crm-docs`](https://github.com/Beast-Insights/beast-crm-docs).

## Run it locally

You need Node 22 (`nvm use`) and Postgres 16 on port 5432 (`brew install postgresql@16 && brew services start postgresql@16`).

```sh
npm ci
cp .env.example .env          # local defaults work as they are
npm run db:migrate            # creates crm_dev, the roles, and applies every migration
npm run db:seed               # demo client 999001 + a demo API key (printed once)
npm test                      # unit + integration tests (each run uses a fresh database)
npm run dev                   # API on http://localhost:3000
```

## Everyday commands

| Command                                                 | What it does                                            |
| ------------------------------------------------------- | ------------------------------------------------------- |
| `npm run dev` / `npm run worker`                        | Run the API / the worker with reload                    |
| `npm test`                                              | All tests. Each run creates and drops its own database  |
| `npm run lint` · `npm run typecheck` · `npm run format` | The same checks CI runs                                 |
| `npm run db:new <name>`                                 | New timestamped migration in `db/migrations/`           |
| `npm run db:migrate` · `npm run db:rollback`            | Apply / undo migrations on your local database          |
| `npm run db:types`                                      | Regenerate `src/platform/db-types.ts` after a migration |
| `npm run db:seed [-- --env sandbox] [--new-key]`        | Demo client and API key (local or sandbox, never live)  |
| `npm run openapi`                                       | Regenerate `openapi/openapi.yaml` after a route change  |
| `npm run new:module <name> [singular]`                  | New module from the template                            |

## Read before your first PR

1. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): how the pieces fit
2. [docs/CONVENTIONS.md](docs/CONVENTIONS.md): how code is written here (enforced by lint and CI)
3. [docs/DATABASE.md](docs/DATABASE.md): migrations, client isolation, roles
4. [docs/API-GUIDE.md](docs/API-GUIDE.md): the public API rules
5. [docs/PAYMENTS.md](docs/PAYMENTS.md): before touching anything that moves money
6. [docs/LOGGING.md](docs/LOGGING.md), [docs/TESTING.md](docs/TESTING.md), [docs/DEPLOY.md](docs/DEPLOY.md)

`src/modules/notes` is the sample module. Every module copies its shape.
