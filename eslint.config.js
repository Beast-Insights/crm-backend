import { defineConfig } from 'eslint/config';
import boundaries from 'eslint-plugin-boundaries';
import simpleImportSort from 'eslint-plugin-simple-import-sort';
import unicorn from 'eslint-plugin-unicorn';
import tseslint from 'typescript-eslint';

const el = (type) => ({ element: { type } });
const to = (...types) => types.map((type) => ({ to: el(type) }));

export default defineConfig(
  { ignores: ['dist', 'coverage', 'node_modules', 'templates', 'src/platform/db-types.ts'] },
  tseslint.configs.strictTypeChecked,
  tseslint.configs.stylisticTypeChecked,
  {
    languageOptions: { parserOptions: { projectService: true } },
    plugins: { 'simple-import-sort': simpleImportSort, unicorn, boundaries },
    settings: {
      'import/resolver': { typescript: { alwaysTryTypes: true } },
      'boundaries/elements': [
        { type: 'platform', pattern: 'src/platform' },
        { type: 'adapter', pattern: 'src/adapters/*', capture: ['name'] },
        { type: 'module', pattern: 'src/modules/*', capture: ['name'] },
        { type: 'api', pattern: 'src/api' },
        { type: 'worker', pattern: 'src/worker' },
      ],
    },
    rules: {
      'simple-import-sort/imports': 'error',
      'simple-import-sort/exports': 'error',
      'unicorn/filename-case': ['error', { case: 'kebabCase' }],
      '@typescript-eslint/consistent-type-imports': 'error',
      '@typescript-eslint/consistent-type-definitions': ['error', 'type'],
      '@typescript-eslint/restrict-template-expressions': ['error', { allowNumber: true }],
      'no-restricted-exports': ['error', { restrictDefaultExports: { direct: true } }],
      eqeqeq: ['error', 'always'],
      curly: ['error', 'all'],
      'prefer-const': 'error',
      'no-console': 'error',
      '@typescript-eslint/no-explicit-any': 'error',
      '@typescript-eslint/no-floating-promises': 'error',
      '@typescript-eslint/no-misused-promises': 'error',
      '@typescript-eslint/switch-exhaustiveness-check': 'error',
      '@typescript-eslint/no-unused-vars': ['error', { argsIgnorePattern: '^_' }],
      // which layer may import which (platform ← adapters ← modules ← api/worker)
      'boundaries/dependencies': [
        'error',
        {
          default: 'disallow',
          policies: [
            { from: el('platform'), allow: to('platform') },
            { from: el('adapter'), allow: to('platform', 'adapter') },
            { from: el('module'), allow: to('platform', 'adapter', 'module', 'api') },
            { from: el('api'), allow: to('platform', 'module', 'api', 'adapter') },
            { from: el('worker'), allow: to('platform', 'module', 'worker', 'adapter') },
          ],
        },
      ],
      'no-restricted-imports': [
        'error',
        {
          patterns: [
            {
              group: [
                '**/modules/*/repo*',
                '../*/repo*',
                '**/modules/*/workflows*',
                '../*/workflows*',
              ],
              message: "Import another module's service.ts, never its repo.ts or workflows.ts.",
            },
            {
              group: ['undici'],
              importNames: ['fetch', 'request'],
              message: 'Call outside services with callProvider (src/platform/provider-http.ts).',
            },
          ],
        },
      ],
    },
  },
  {
    // every outside call goes through callProvider, so it is logged (SCHEMA-V4-CHANGES §8)
    files: ['src/**/*.ts'],
    ignores: ['src/platform/provider-http.ts'],
    rules: {
      'no-restricted-globals': [
        'error',
        {
          name: 'fetch',
          message: 'Call outside services with callProvider (src/platform/provider-http.ts).',
        },
      ],
    },
  },
  {
    // the one file allowed to send HTTP requests to outside services
    files: ['src/platform/provider-http.ts'],
    rules: { 'no-restricted-imports': 'off' },
  },
  {
    // tests read untyped HTTP response bodies (supertest)
    files: ['**/*.test.ts'],
    rules: {
      '@typescript-eslint/no-unsafe-member-access': 'off',
      '@typescript-eslint/no-unsafe-assignment': 'off',
      '@typescript-eslint/no-unsafe-call': 'off',
      '@typescript-eslint/no-unsafe-argument': 'off',
      '@typescript-eslint/non-nullable-type-assertion-style': 'off',
    },
  },
  {
    // config files, scripts and Vercel function entries (api/) are allowed default exports and console output
    files: ['*.config.{js,ts}', 'scripts/**', 'eslint.config.js', 'api/**'],
    rules: { 'no-restricted-exports': 'off', 'no-console': 'off' },
  },
  {
    files: ['**/*.{js,mjs}'],
    extends: [tseslint.configs.disableTypeChecked],
  },
);
