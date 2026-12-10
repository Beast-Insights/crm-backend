# Conventions

How code is written in `crm-backend` and `crm-frontend`. The config files below are committed at the repo root.

**Rule:** consistency is enforced by tools, not by memory. Anything that can be checked automatically is checked:

- on save (editor)
- on commit (pre-commit hook)
- on every PR (CI)

A PR that fails any check can't merge.

| Layer     | Tool                                                         | Enforces                                                                 |
| --------- | ------------------------------------------------------------ | ------------------------------------------------------------------------ |
| Editor    | `.editorconfig`, `.vscode/settings.json`                     | Indentation, line endings, format on save                                |
| Format    | **Prettier**                                                 | One code format, no debates                                              |
| Lint      | **ESLint** (typescript-eslint, strict, type-checked)         | Code style, unsafe patterns, import order, file names, module boundaries |
| Types     | **TypeScript strict**                                        | No `any`, no unchecked nulls                                             |
| Commits   | **husky + lint-staged + commitlint**                         | Format and lint changed files before each commit; commit message format  |
| Structure | **Generators** (`npm run new:module`, `npm run new:feature`) | Every module and feature starts from the same template                   |
| AI        | `CLAUDE.md` in each repo                                     | AI assistants follow the same rules                                      |
| CI        | GitHub Actions                                               | All of the above, plus tests                                             |

---

## 1. Config files (identical in both repos unless noted)

### `.editorconfig`

```ini
root = true

[*]
charset = utf-8
end_of_line = lf
indent_style = space
indent_size = 2
insert_final_newline = true
trim_trailing_whitespace = true

[*.md]
trim_trailing_whitespace = false
```

### `.prettierrc.json`

```json
{
  "semi": true,
  "singleQuote": true,
  "trailingComma": "all",
  "printWidth": 100,
  "tabWidth": 2,
  "arrowParens": "always",
  "endOfLine": "lf"
}
```

Frontend adds `"plugins": ["prettier-plugin-tailwindcss"]`, which sorts Tailwind classes.

`.prettierignore`: `node_modules`, `dist`, `.next`, `coverage`, `db/schema.sql`, `openapi/openapi.yaml`, `src/platform/db-types.ts`, `src/lib/api/schema.d.ts` (generated files).

### `tsconfig.json` (backend)

```json
{
  "compilerOptions": {
    "target": "ES2023",
    "module": "NodeNext",
    "moduleResolution": "NodeNext",
    "strict": true,
    "noUncheckedIndexedAccess": true,
    "noImplicitOverride": true,
    "noFallthroughCasesInSwitch": true,
    "noUnusedLocals": true,
    "noUnusedParameters": true,
    "verbatimModuleSyntax": true,
    "forceConsistentCasingInFileNames": true,
    "skipLibCheck": true,
    "outDir": "dist",
    "rootDir": "src"
  },
  "include": ["src"]
}
```

The frontend uses Next.js's generated `tsconfig.json`, with the same strict flags added.

### `eslint.config.js` (backend; the frontend uses the same rules plus `next/core-web-vitals`)

```js
import tseslint from 'typescript-eslint';
import simpleImportSort from 'eslint-plugin-simple-import-sort';
import unicorn from 'eslint-plugin-unicorn';
import boundaries from 'eslint-plugin-boundaries';

export default tseslint.config(
  { ignores: ['dist', 'coverage', 'src/platform/db-types.ts'] },
  ...tseslint.configs.strictTypeChecked,
  ...tseslint.configs.stylisticTypeChecked,
  {
    languageOptions: { parserOptions: { projectService: true } },
    plugins: { 'simple-import-sort': simpleImportSort, unicorn, boundaries },
    settings: {
      'boundaries/elements': [
        { type: 'platform', pattern: 'src/platform/*' },
        { type: 'adapter', pattern: 'src/adapters/*', capture: ['name'] },
        { type: 'module', pattern: 'src/modules/*', capture: ['name'] },
        { type: 'api', pattern: 'src/api/*' },
        { type: 'worker', pattern: 'src/worker/*' },
      ],
    },
    rules: {
      // style
      'simple-import-sort/imports': 'error',
      'simple-import-sort/exports': 'error',
      'unicorn/filename-case': ['error', { case: 'kebabCase' }],
      '@typescript-eslint/consistent-type-imports': 'error',
      '@typescript-eslint/consistent-type-definitions': ['error', 'type'],
      'no-restricted-exports': ['error', { restrictDefaultExports: { direct: true } }],
      eqeqeq: ['error', 'always'],
      curly: ['error', 'all'],
      'prefer-const': 'error',
      // safety
      '@typescript-eslint/no-explicit-any': 'error',
      '@typescript-eslint/no-floating-promises': 'error',
      '@typescript-eslint/no-misused-promises': 'error',
      '@typescript-eslint/switch-exhaustiveness-check': 'error',
      'no-console': 'error', // use the logger
      // structure: a module may use platform, adapters and other modules' service.ts only
      'boundaries/element-types': [
        'error',
        {
          default: 'disallow',
          rules: [
            { from: 'module', allow: ['platform', 'adapter', 'module'] },
            { from: 'api', allow: ['platform', 'module'] },
            { from: 'worker', allow: ['platform', 'module'] },
            { from: 'adapter', allow: ['platform'] },
          ],
        },
      ],
      'no-restricted-imports': [
        'error',
        {
          patterns: [
            {
              group: ['**/modules/*/repo*', '**/modules/*/schemas*'],
              message: "Import another module's service.ts, never its repo or schemas.",
            },
          ],
        },
      ],
    },
  },
);
```

The `no-restricted-imports` rule blocks _other_ modules' `repo.ts`. A module's own files import each other with relative paths (`./repo.js`), which the pattern doesn't match.

### Commit hooks

```json
// package.json (excerpt)
{
  "scripts": {
    "format": "prettier --write .",
    "format:check": "prettier --check .",
    "lint": "eslint . --max-warnings 0",
    "typecheck": "tsc --noEmit",
    "prepare": "husky"
  },
  "lint-staged": {
    "*.{ts,tsx,js}": ["eslint --fix --max-warnings 0", "prettier --write"],
    "*.{json,md,yml,yaml,css}": ["prettier --write"]
  }
}
```

- `.husky/pre-commit`: `npx lint-staged`
- `.husky/commit-msg`: `npx --no -- commitlint --edit "$1"`
- `commitlint.config.js`: `export default { extends: ['@commitlint/config-conventional'] };`

### `.vscode/settings.json` and `.vscode/extensions.json` (committed)

```json
{
  "editor.formatOnSave": true,
  "editor.defaultFormatter": "esbenp.prettier-vscode",
  "editor.codeActionsOnSave": { "source.fixAll.eslint": "explicit" },
  "typescript.tsdk": "node_modules/typescript/lib"
}
```

```json
{
  "recommendations": [
    "esbenp.prettier-vscode",
    "dbaeumer.vscode-eslint",
    "bradlc.vscode-tailwindcss",
    "editorconfig.editorconfig"
  ]
}
```

### `.nvmrc`

`22`, plus `"engines": { "node": ">=22 <23" }` in `package.json`.

---

## 2. Naming

| Thing                 | Rule                                                                                                             | Example                                               |
| --------------------- | ---------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------- |
| Files and folders     | kebab-case                                                                                                       | `confirm-money-dialog.tsx`, `decline-codes.ts`        |
| Variables, functions  | camelCase, functions start with a verb                                                                           | `createOrder`, `findCustomerByEmail`                  |
| Types                 | PascalCase, `type` not `interface`                                                                               | `type Order = …`                                      |
| React components      | PascalCase in a kebab-case file                                                                                  | `CustomerHeader` in `customer-header.tsx`             |
| Zod schemas           | PascalCase + role suffix                                                                                         | `CreateOrderBody`, `OrderResponse`, `ListOrdersQuery` |
| Constants             | UPPER_SNAKE only for true constants                                                                              | `MAX_REFUND_ATTEMPTS`                                 |
| Booleans              | `is` / `has` / `can`                                                                                             | `isTest`, `hasCof`                                    |
| DB columns            | snake_case, as in the spec; Kysely types keep snake_case                                                         | `order.total_amount`                                  |
| API JSON fields       | snake_case (the public API convention in `ORDERS-API.md`)                                                        | `next_bill_at`                                        |
| Money                 | always `…Amount` in **cents (bigint/number)** inside code; `"54.04"` strings only at the API edge via `money.ts` | `totalAmount`                                         |
| Times                 | `…At` (UTC `Date`), `…On` (date)                                                                                 | `requestedAt`                                         |
| Errors                | `UPPER_SNAKE` codes                                                                                              | `IDEMPOTENCY_CONFLICT`, `ALREADY_SETTLED`             |
| Branches              | `feat/<module>-<thing>`, `fix/<module>-<thing>`, `chore/…`                                                       | `feat/orders-cascade`                                 |
| Commits and PR titles | Conventional Commits, module as scope                                                                            | `feat(orders): retry on next MID after decline`       |

---

## 3. How code is written (backend)

**Exports:** named exports only, no default exports (except where Next.js requires them).

**Services are plain functions,** not classes. Dependencies are passed in, so tests can swap fakes:

```ts
export async function refundCharge(
  ctx: Ctx,                      // { clientId, actor, requestId, log }
  input: RefundInput,
  deps: { gateway: PaymentGateway } = defaultDeps,
): Promise<Refund> { … }
```

**Database:**

- Only through `withClient(ctx.clientId, async (tx) => …)`.
- Never a bare `db` query.
- SQL lives in `repo.ts` only.

**Errors:**

- Throw `AppError` with a code and an HTTP status: `throw new AppError('ALREADY_SETTLED', 409, 'Use a refund after settlement')`.
- Never throw strings. Never swallow an error.

**Validation:** at the edge only, with Zod in `schemas.ts`. Inside the service, types are trusted.

**Logging:**

- `ctx.log.info({ orderId, transactionId }, 'charge sent')`: fields first, then a short lowercase message.
- Never `console.log`.
- Never log card data, `tok_cvv` or secrets. `redact.ts` handles the payloads.

**Async:**

- `async/await` only: no `.then()` chains, and no floating promises (lint enforced).

**Money and time:**

- Money: only through `money.ts`.
- Time: only `new Date()` in UTC and `ids.ts` for ids. No local time anywhere.

**Null handling:**

- `undefined` for "not provided".
- `null` only where the DB column is nullable.

**Comments:** explain **why**, not what. Every money rule links its source, e.g. `// never charge again while unknown: ORDERS-API B1.11`.

**Size limits** (review rule): functions up to about 50 lines, files up to about 300 lines; split when bigger.

## 4. How code is written (frontend)

**Server vs client components:**

- Server components by default.
- `'use client'` only for interaction (forms, dialogs, tables with state).

**Data:**

- Only through the typed client in `lib/api` + TanStack Query hooks in `features/<module>/queries.ts`.
- No `fetch` in components.

**Forms:** react-hook-form + the Zod schema, with types taken from the API contract.

**Components:**

- Use `components/ui` (shadcn) and `components/shared` first.
- A new shared component goes in `shared/`, not inside a feature.

**UI rules** (from `beast-crm-docs/UI-STRUCTURE.md`):

- every money action uses `ConfirmMoneyDialog`
- every state change uses `ReasonDialog`
- no delete buttons
- never show routing

**Formatting:**

- Money, dates and card numbers only through `lib/format.ts`.
- Card numbers are shown as "Visa •4242" only.

**Permissions:** menus and actions are checked through `lib/permissions.ts`. The API enforces them too.

## 5. Tests

| Rule             | Detail                                                                                                                         |
| ---------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| Location         | `*.test.ts` next to the code. Cross-module and platform tests in `test/`                                                       |
| Names            | `describe('refundCharge')` → `it('rejects a refund above the remaining amount')`: behaviour, not implementation                |
| Data             | Factories from `test/setup/factories.ts`. No hand-written fixtures copied between tests                                        |
| Database         | Integration tests run on real Postgres 16 (a fresh throwaway database per run; local Postgres or the CI service), never mocked |
| Outside services | Fakes from `src/adapters/*/fake.ts`                                                                                            |
| Required per PR  | New service functions have tests. Money paths test the failure cases (decline, timeout/unknown, duplicate, over-refund)        |
| Coverage         | Measured, not gated. Reviewers check that the risky paths are tested                                                           |

## 6. Same structure every time: generators

- **`crm-backend`:** `npm run new:module <name>` copies `templates/module/`, a cleaned copy of `notes` (`router.ts`, `schemas.ts`, `service.ts`, `repo.ts`, `service.test.ts`), and registers the router.
- **`crm-frontend`:** `npm run new:feature <name>` creates `features/<name>/` (`components/`, `queries.ts`, `forms.ts`) and an `app/(app)/<name>/page.tsx`.
- **Migrations:** `npm run db:new <name>` (dbmate) creates a timestamped migration with the header comment template.

Implement the generators with plop, or a 30-line Node script.

## 7. PR checklist (`.github/pull_request_template.md`)

```md
## What and why

<!-- one paragraph; link the spec section or issue -->

## Checklist

- [ ] Follows docs/CONVENTIONS.md (names, module shape, no default exports)
- [ ] Tests added/updated; money paths test decline, unknown, duplicate
- [ ] Migration is additive; squawk passes
- [ ] API change: openapi.yaml updated; no breaking change (oasdiff)
- [ ] No card data, CVV alias or secrets logged
- [ ] Screens: reasons on state changes, confirm on money, no delete
```

## 8. CI gates (both repos, every PR)

1. `npm ci`
2. `npm run format:check`
3. `npm run lint` (zero warnings)
4. `npm run typecheck`
5. `npm test` (+ backend integration on PG16, squawk, oasdiff; frontend Playwright on mocks)
6. PR title checked with commitlint

**Branch protection on `main`:**

- all checks must pass
- 1 approval
- CODEOWNERS approval for `db/`, `src/platform/`, `src/api/middleware/`
- squash merge only

## 9. `CLAUDE.md` (in each repo, for AI-written code)

Short and strict. It points to `docs/CONVENTIONS.md` and repeats the rules AI most often breaks:

- the module shape
- `withClient` for every query
- no default exports
- named Zod schemas
- money in cents through `money.ts`
- never retry a charge whose result is unknown
- never log card data, `tok_cvv` or secrets
- write tests for failure paths
- run `npm run lint && npm run typecheck && npm test` before finishing

This keeps AI-written code in the same style as hand-written code.
