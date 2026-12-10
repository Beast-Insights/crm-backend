import { AppError } from './errors.js';

// Provider credentials are stored as a pointer (credentials_secret_ref), never the secret.
//   env:NAME        → the NAME environment variable (local and sandbox)
//   keyvault:NAME   → Azure Key Vault (added with the Azure deploy)
export function resolveSecret(ref: string, env: NodeJS.ProcessEnv = process.env): string {
  const [kind, name] = ref.split(':', 2);
  if (kind === 'env' && name) {
    const value = env[name];
    if (value) {
      return value;
    }
    throw new AppError('SECRET_MISSING', 500, `Secret ${ref} is not set`);
  }
  throw new AppError('SECRET_UNSUPPORTED', 500, `Secret reference ${ref} is not supported yet`);
}
