import type { Ctx } from '../../platform/context.js';
import { type Db, withClient } from '../../platform/db.js';
import { writeEvent } from '../../platform/events.js';
import { uuidv7 } from '../../platform/ids.js';
import { toPublicId } from '../../platform/public-id.js';
import { insert__Singular__ } from './repo.js';
import type { Create__Singular__Body, __Singular__Response } from './schemas.js';

// The __name__ module's public interface. Other modules call these functions only.
export async function create__Singular__(
  db: Db,
  ctx: Ctx,
  input: Create__Singular__Body,
): Promise<__Singular__Response> {
  const id = uuidv7();
  await withClient(db, ctx.clientId, async (tx) => {
    await insert__Singular__(tx, { client_id: ctx.clientId, id, input });
    await writeEvent(tx, ctx, { eventType: '__singular__.created', entityType: '__singular__', entityId: id });
  });
  return { object: '__singular__', id: toPublicId('__singular__', id), created_at: new Date().toISOString() };
}
