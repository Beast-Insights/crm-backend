import { OpenApiGeneratorV31, OpenAPIRegistry } from '@asteasolutions/zod-to-openapi';

// Every router registers its paths here, with the same Zod schemas it validates with.
// npm run openapi writes openapi/openapi.yaml from this registry.
export const registry = new OpenAPIRegistry();

registry.registerComponent('securitySchemes', 'apiKey', {
  type: 'http',
  scheme: 'bearer',
  description: 'API key: sk_test_… (sandbox) or sk_live_… (live)',
});

export function buildOpenApiDocument(): ReturnType<OpenApiGeneratorV31['generateDocument']> {
  return new OpenApiGeneratorV31(registry.definitions).generateDocument({
    openapi: '3.1.0',
    info: { title: 'Beast CRM API', version: '2026-12-01' },
    servers: [{ url: 'https://api-sandbox.crm.beastinsights.com' }],
    security: [{ apiKey: [] }],
  });
}
