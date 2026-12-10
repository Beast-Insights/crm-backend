# 0001: Stack

Date: 10 Dec 2026 · Status: accepted

**Decision:** Node 22 + TypeScript, **Express 5** + Zod + `@asteasolutions/zod-to-openapi`, **Kysely** + `pg`, dbmate SQL migrations, Vitest, npm, GitHub Actions. Hosting on Azure Container Apps.

**Why:**

- Express is known by the team. One Zod schema per route drives validation, types, `openapi.yaml`, the frontend client and the mocks.
- Kysely over Prisma: RLS needs `set_config` in every transaction (`withClient`). Partitioned tables, triggers, roles and deferrable foreign keys are SQL that Prisma can't model. `FOR UPDATE`, `SKIP LOCKED` and expression upserts are typed in Kysely but raw SQL in Prisma.
- npm is the team standard.

**Not chosen:**

- Fastify: better built-in schemas, but new to the team.
- NestJS: heavy, and our `modules/` rule already gives structure.
- Hono: new to the team.
- Prisma: see above.
- pnpm: npm is the standard.
