## What and why

<!-- One paragraph. Link the spec section or issue. -->

## Checklist

- [ ] Follows docs/CONVENTIONS.md (names, module shape, no default exports)
- [ ] Tests added or updated; money paths test decline, unknown result, duplicate
- [ ] Migration is additive and squawk passes; no merged migration edited
- [ ] API change: `npm run openapi` run and `openapi/openapi.yaml` committed; no breaking change
- [ ] No card data, CVV alias or secrets in logs, events or responses
- [ ] `npm run lint && npm run typecheck && npm test` pass locally
