import { z } from 'zod';

import { idOut } from '../../platform/public-id.js';

export const CampaignOfferResponse = z.object({
  offer_id: idOut('offer'),
  name: z.string(),
  role: z.enum(['main', 'upsell']),
  position: z.number().int(),
  product_name: z.string(),
  price_amount: z.string(),
  currency: z.string(),
});

export const CampaignResponse = z.object({
  object: z.literal('campaign'),
  id: idOut('campaign'),
  campaign_no: z.number().int(),
  name: z.string(),
  currency: z.string(),
  offers: z.array(CampaignOfferResponse),
});
export type CampaignResponse = z.infer<typeof CampaignResponse>;

export const CampaignListResponse = z.object({
  object: z.literal('list'),
  data: z.array(CampaignResponse),
});
