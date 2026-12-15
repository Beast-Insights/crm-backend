# Environments and deploys

| Env     | API / worker                                                 | Database              | Providers                                           |
| ------- | ------------------------------------------------------------ | --------------------- | --------------------------------------------------- |
| local   | `npm run dev` / `npm run worker`                             | `crm_dev`             | fakes, or the NMI and VGS sandboxes                 |
| sandbox | Azure Container Apps `crm-api-sandbox`, `crm-worker-sandbox` | `beast_crm_sandbox`   | NMI sandbox, VGS sandbox vault, routing test client |
| live    | `crm-api-live`, `crm-worker-live`                            | `beast_crm_live`      | NMI live, VGS live, routing                         |
| demo    | Vercel project, API as one function, jobs by Vercel Cron     | its own Neon database | NMI sandbox, VGS sandbox vault                      |

Sandbox doubles as staging, and it is what the client's developers test against, so keep it stable.

## CI/CD

- **Every PR** (`.github/workflows/ci.yml`): format, lint, typecheck, tests on Postgres 16, OpenAPI up to date, squawk on new migrations, merged migrations unchanged, build, oasdiff for breaking API changes, and the PR title in Conventional Commits.
- **Merge to `main`** (`deploy-sandbox.yml`, added once Azure is set up): build the image tagged with the commit SHA → migrate sandbox → deploy the API and worker → smoke test.
- **Until `deploy-sandbox.yml` exists, the sandbox is migrated by hand**, from a machine whose `.env` has `SANDBOX_DATABASE_URL` (the `crm_sandbox_owner` login):
  1. Check the target: the URL's database must be `beast_crm_sandbox`.
  2. `npm run db:migrate -- --env sandbox` (there is no sandbox rollback: fix forward).
  3. Optionally `npm run db:seed -- --env sandbox` for the demo client.
  4. Say in the PR which migrations you applied. A migration applied to the sandbox before its PR merges must not change afterwards; if review changes it, add a new migration instead.
- **Live** (`deploy-prod.yml`, January): the same image, after manual approval (Bhautik for any release with migrations).

## Secrets

- Only `.env.example` is in git. Real values go in your local `.env` and in Azure Key Vault (sandbox and live).
- The NMI security key, VGS credentials, routing key, DB passwords and webhook signing keys never go in chat, docs or code.

## Demo on Vercel

A copy anyone can try: the API, a docs page at `/docs`, and test orders with NMI test cards. Its **own database** (Neon, through the Vercel Marketplace), so public traffic never reaches the Beast database server. Test data only.

**How it runs**

- `api/index.js` is the one Vercel function. It exports the Express app from `src/vercel.ts`, built into `dist/` by `npm run build`. `vercel.json` sends every path to it.
- There is no long-running worker. Vercel Cron calls `GET /internal/jobs/run` with `Authorization: Bearer <CRON_SECRET>`, which runs every job in `src/worker/job-list.ts` once, as the worker login. On the Hobby plan that's once a day (06:00 UTC), so a payment with no answer, a due rebill or a planned retry waits until then. Run the jobs by hand any time with `curl -X POST -H "Authorization: Bearer $CRON_SECRET" https://<host>/internal/jobs/run`.
- `/docs` (Scalar) and `/openapi.yaml` are public: they hold no data. "Try it" calls the same host with the API key you enter.

**Environment variables (Vercel project settings, never in git)**

| Variable                                                                                                            | Value                                                          |
| ------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------- |
| `DATABASE_URL`                                                                                                      | The demo database, as `crm_demo_api`                           |
| `WORKER_DATABASE_URL`                                                                                               | The demo database, as `crm_demo_worker`                        |
| `DATABASE_POOL_MAX`                                                                                                 | `2`: each function instance has its own pool                   |
| `APP_ENV`, `NODE_ENV`                                                                                               | `sandbox`, `production`                                        |
| `CRON_SECRET`                                                                                                       | 32+ random characters. Vercel sends it to the cron path itself |
| `VGS_VAULT_ID`, `VGS_ENV`, `VGS_PROXY_USERNAME`, `VGS_PROXY_PASSWORD`, `VGS_CMP_CLIENT_ID`, `VGS_CMP_CLIENT_SECRET` | The VGS sandbox vault                                          |
| `NMI_SANDBOX_SECURITY_KEY`, `NMI_SANDBOX_WEBHOOK_SIGNING_KEY`                                                       | The NMI sandbox account                                        |

**Setting it up**

1. Create the Neon database from the Vercel project (Storage → Neon). Put its owner URL in your local `.env` as `DEMO_DATABASE_URL`.
2. `npm run db:migrate -- --env demo` (creates the group roles, then migrates). Then create the login users `crm_demo_api` (in `crm_app_rw`, `crm_app_auth`, `crm_app_webhook`) and `crm_demo_worker` (in `crm_app_worker`), like the sandbox's.
3. `npm run db:seed -- --env demo` for the demo client, catalog and API key (printed once).
4. Set the environment variables above, then deploy.
5. Point a VGS inbound route at the Vercel host (the card host for `POST /v1/orders`), and the NMI sandbox webhook at `https://<host>/v1/webhooks/nmi/<client id>/<token>`.
6. Check: `/health`, `/docs`, a `GET /v1/campaigns` with the demo key, and one test order through the card host.

Migrations after a merge: `npm run db:migrate -- --env demo`, like the sandbox.
