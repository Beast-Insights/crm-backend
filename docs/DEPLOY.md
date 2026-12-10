# Environments and deploys

| Env     | API / worker                                                 | Database            | Providers                                           |
| ------- | ------------------------------------------------------------ | ------------------- | --------------------------------------------------- |
| local   | `npm run dev` / `npm run worker`                             | `crm_dev`           | fakes, or the NMI and VGS sandboxes                 |
| sandbox | Azure Container Apps `crm-api-sandbox`, `crm-worker-sandbox` | `beast_crm_sandbox` | NMI sandbox, VGS sandbox vault, routing test client |
| live    | `crm-api-live`, `crm-worker-live`                            | `beast_crm_live`    | NMI live, VGS live, routing                         |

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
