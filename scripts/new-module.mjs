// npm run new:module <name> [singular]   e.g.  npm run new:module refunds refund
// Copies templates/module into src/modules/<name> with the names filled in,
// then tells you the two lines to add to src/api/app.ts and scripts/openapi.ts.
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';

const [name, singularArg] = process.argv.slice(2);
if (!name || !/^[a-z][a-z-]*$/.test(name)) {
  console.error('Usage: npm run new:module <name-in-kebab-case> [singular]');
  process.exit(1);
}
const singular = singularArg ?? name.replace(/s$/, '');
const pascal = (s) =>
  s
    .split('-')
    .map((p) => p[0].toUpperCase() + p.slice(1))
    .join('');
const camel = (s) => pascal(s)[0].toLowerCase() + pascal(s).slice(1);

const target = `src/modules/${name}`;
if (existsSync(target)) {
  console.error(`${target} already exists`);
  process.exit(1);
}
mkdirSync(target, { recursive: true });
for (const file of readdirSync('templates/module')) {
  const text = readFileSync(`templates/module/${file}`, 'utf8')
    .replaceAll('__Singular__', pascal(singular))
    .replaceAll('__singular__', singular.replaceAll('-', '_'))
    .replaceAll('__Name__', pascal(name))
    .replaceAll('__camel__', camel(name))
    .replaceAll('__name__', name);
  writeFileSync(`${target}/${file.replace(/\.tpl$/, '')}`, text);
}
console.log(`created ${target}/
Next:
  1. src/api/app.ts:       app.use(${camel(name)}Router(db));
  2. scripts/openapi.ts:   import '../src/modules/${name}/router.js';
  3. npm run db:new create_${name.replaceAll('-', '_')}   (the migration)
  4. Open a contract PR first: schemas.ts + router.ts paths + the migration + service.ts signatures.`);
