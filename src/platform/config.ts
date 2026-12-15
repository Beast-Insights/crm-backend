import { z } from 'zod';

const ConfigSchema = z.object({
  NODE_ENV: z.enum(['development', 'test', 'production']).default('development'),
  PORT: z.coerce.number().int().positive().default(3000),
  LOG_LEVEL: z.enum(['fatal', 'error', 'warn', 'info', 'debug', 'trace', 'silent']).default('info'),
  DATABASE_URL: z.string().min(1),
  DATABASE_POOL_MAX: z.coerce.number().int().positive().default(10),
  APP_ENV: z.enum(['local', 'sandbox', 'live']).default('local'),

  // VGS (card vault). Needed by the payment paths only; tests use fakes.
  VGS_VAULT_ID: z.string().optional(),
  VGS_ENV: z.enum(['sandbox', 'live']).default('sandbox'),
  VGS_PROXY_USERNAME: z.string().optional(),
  VGS_PROXY_PASSWORD: z.string().optional(),
  // the CA VGS signs proxied connections with (public; certs/vgs-sandbox-ca.pem for sandbox)
  VGS_CA_PATH: z.string().default('certs/vgs-sandbox-ca.pem'),
  VGS_CMP_CLIENT_ID: z.string().optional(),
  VGS_CMP_CLIENT_SECRET: z.string().optional(),

  // Vercel only (docs/DEPLOY.md): there is no long-running worker, so Vercel Cron calls
  // /internal/jobs/run with this secret, and the jobs connect as the worker login.
  CRON_SECRET: z.string().min(32).optional(),
  WORKER_DATABASE_URL: z.string().min(1).optional(),
});

export type Config = z.infer<typeof ConfigSchema>;

export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  const parsed = ConfigSchema.safeParse(env);
  if (!parsed.success) {
    const fields = parsed.error.issues.map((issue) => issue.path.join('.')).join(', ');
    throw new Error(`Invalid configuration: ${fields}`);
  }
  return parsed.data;
}
