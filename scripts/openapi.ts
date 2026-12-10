// Importing the routers registers their paths in the OpenAPI registry.
import '../src/modules/notes/router.js';

import { writeFileSync } from 'node:fs';

import { stringify } from 'yaml';

import { buildOpenApiDocument } from '../src/api/openapi.js';

writeFileSync('openapi/openapi.yaml', stringify(buildOpenApiDocument()));
console.log('wrote openapi/openapi.yaml');
