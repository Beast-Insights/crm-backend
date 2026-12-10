import { z } from 'zod';

// Request and response schemas for __name__. Named <Action><Thing><Role>.
export const Create__Singular__Body = z.strictObject({
  // fields
});
export type Create__Singular__Body = z.infer<typeof Create__Singular__Body>;

export const __Singular__Response = z.object({
  object: z.literal('__singular__'),
  id: z.uuid(),
  created_at: z.iso.datetime(),
});
export type __Singular__Response = z.infer<typeof __Singular__Response>;
