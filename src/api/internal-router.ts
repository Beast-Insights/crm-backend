import { createHash, timingSafeEqual } from 'node:crypto';

import { type RequestHandler, Router } from 'express';

// Runs every worker job once. For hosts without a long-running worker (Vercel): Vercel Cron
// calls it with `Authorization: Bearer <CRON_SECRET>`. Without a secret the route doesn't exist.
export type JobsRunner = { secret: string; run: () => Promise<unknown> };

function sameSecret(given: string, expected: string): boolean {
  // hashed first, so the comparison takes the same time whatever the lengths
  const a = createHash('sha256').update(given).digest();
  const b = createHash('sha256').update(expected).digest();
  return timingSafeEqual(a, b);
}

export function jobsRouter(jobs: JobsRunner | undefined): Router {
  const router = Router();
  if (!jobs) {
    return router;
  }
  const handler: RequestHandler = async (req, res) => {
    const header = req.get('authorization') ?? '';
    const given = header.startsWith('Bearer ') ? header.slice('Bearer '.length) : '';
    if (!given || !sameSecret(given, jobs.secret)) {
      res.status(401).json({
        error: {
          code: 'UNAUTHENTICATED',
          message: 'A valid cron secret is required',
          details: null,
          request_id: req.requestId,
        },
      });
      return;
    }
    const results = await jobs.run();
    res.json({ object: 'job_run', jobs: results });
  };
  // Vercel Cron sends GET; POST is for a run by hand
  router.get('/internal/jobs/run', handler);
  router.post('/internal/jobs/run', handler);
  return router;
}

// The API docs page and the OpenAPI file it reads. Public: they hold no data.
export function docsRouter(openapiYaml: string | undefined): Router {
  const router = Router();
  if (!openapiYaml) {
    return router;
  }
  router.get('/openapi.yaml', (_req, res) => {
    res.type('application/yaml').send(openapiYaml);
  });
  router.get('/docs', (_req, res) => {
    res.type('html').send(DOCS_PAGE);
  });
  return router;
}

// Scalar renders the OpenAPI file, with "Try it" pointed at this host.
const DOCS_PAGE = `<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>Beast CRM API</title>
  </head>
  <body>
    <div id="app"></div>
    <script src="https://cdn.jsdelivr.net/npm/@scalar/api-reference@1"></script>
    <script>
      Scalar.createApiReference('#app', {
        url: '/openapi.yaml',
        servers: [{ url: window.location.origin, description: 'This server' }],
        hideClientButton: true,
      });
    </script>
  </body>
</html>
`;
