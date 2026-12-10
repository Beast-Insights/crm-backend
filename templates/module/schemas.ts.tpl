import { z } from 'zod';

import { idOut } from '../../platform/public-id.js';

// Request and response schemas for __name__. Named <Action><Thing><Role>.
export const Create__Singular__Body = z.strictObject({
  // fields
});
export type Create__Singular__Body = z.infer<typeof Create__Singular__Body>;

export const __Singular__Response = z.object({
  object: z.literal('__singular__'),
  // add '__singular__' and its prefix to ID_PREFIX in src/platform/public-id.ts
  id: idOut('__singular__'),
  created_at: z.iso.datetime(),
});
export type __Singular__Response = z.infer<typeof __Singular__Response>;
