import type { Ctx } from '../../platform/context.js';
import { type Db, type Tx, withClient } from '../../platform/db.js';
import { AppError } from '../../platform/errors.js';
import { fromMinorUnits } from '../../platform/money.js';
import { toPublicId } from '../../platform/public-id.js';
import {
  findActiveCampaigns,
  findCampaign,
  findCampaignMids,
  findCampaignOffers,
  findMid,
  findOfferCycles,
  findProviderAccount,
} from './repo.js';
import type { CampaignResponse } from './schemas.js';

// The catalog module's public interface: campaigns, offers, products, MIDs.
// Functions ending in InTx run inside the caller's transaction (used by orders).

export type MidChoice = {
  midId: string;
  midName: string;
  processorId: string | null;
  descriptor: string;
  providerAccountId: string;
  providerCode: string;
  apiBaseUrl: string | null;
  credentialsSecretRef: string | null;
};

export type OrderPlan = {
  campaignId: string;
  currency: string;
  duplicateOrderWindowSeconds: number; // 0 = no duplicate-checkout check
  campaignOfferId: string;
  offerId: string;
  offerCycleId: string;
  offerKind: string;
  productId: string;
  productName: string;
  unitPriceAmount: number;
  // in the order to try them. Sandbox: gateway_no order. Live: Beast routing decides.
  mids: MidChoice[];
};

export async function listCampaigns(db: Db, ctx: Ctx): Promise<CampaignResponse[]> {
  return withClient(db, ctx.clientId, async (tx) => {
    const campaigns = await findActiveCampaigns(tx);
    const offers = await findCampaignOffers(
      tx,
      campaigns.map((c) => c.id),
    );
    return campaigns.map((campaign) => ({
      object: 'campaign' as const,
      id: toPublicId('campaign', campaign.id),
      campaign_no: campaign.campaign_no,
      name: campaign.name,
      currency: campaign.currency,
      offers: offers
        .filter((o) => o.campaign_id === campaign.id)
        .map((o) => ({
          offer_id: toPublicId('offer', o.offer_id),
          name: o.offer_name,
          role: o.role as 'main' | 'upsell',
          position: o.position,
          product_name: o.product_name,
          price_amount: fromMinorUnits(o.price_amount, o.currency),
          currency: o.currency,
        })),
    }));
  });
}

// Everything an order needs from the catalog, checked: the campaign, its main offer, the
// first-cycle price and product, and the MIDs to charge on.
export async function planOrderInTx(
  tx: Tx,
  campaignId: string,
  offerId: string,
): Promise<OrderPlan> {
  const campaign = await findCampaign(tx, campaignId);
  if (campaign?.status !== 'active') {
    throw new AppError('CAMPAIGN_NOT_FOUND', 404, 'Campaign not found', { field: 'campaign_id' });
  }
  const offer = (await findCampaignOffers(tx, [campaignId])).find((o) => o.offer_id === offerId);
  if (offer?.role !== 'main') {
    throw new AppError(
      'OFFER_NOT_ALLOWED',
      400,
      'This offer is not the main offer of the campaign',
      {
        field: 'items.0.offer_id',
      },
    );
  }
  const mids = await findCampaignMids(tx, campaignId);
  return {
    campaignId,
    currency: campaign.currency,
    duplicateOrderWindowSeconds: campaign.duplicate_order_window_seconds,
    campaignOfferId: offer.campaign_offer_id,
    offerId: offer.offer_id,
    offerCycleId: offer.offer_cycle_id,
    offerKind: offer.offer_kind,
    productId: offer.product_id,
    productName: offer.product_name,
    unitPriceAmount: offer.price_amount,
    mids: mids.map((m) => ({
      midId: m.mid_id,
      midName: m.mid_name,
      processorId: m.external_ref,
      descriptor: m.descriptor,
      providerAccountId: m.provider_account_id,
      providerCode: m.provider_code,
      apiBaseUrl: m.api_base_url,
      credentialsSecretRef: m.credentials_secret_ref,
    })),
  };
}

export async function providerAccountInTx(tx: Tx, providerAccountId: string) {
  const account = await findProviderAccount(tx, providerAccountId);
  if (!account) {
    throw new AppError('PROVIDER_ACCOUNT_NOT_FOUND', 500, 'Provider account not found');
  }
  return account;
}

export type UpsellPlan = {
  campaignOfferId: string;
  offerId: string;
  offerCycleId: string;
  productId: string;
  unitPriceAmount: number;
  currency: string;
};

// An upsell offer of the campaign, with its first-cycle price
export async function planUpsellInTx(
  tx: Tx,
  campaignId: string,
  offerId: string,
): Promise<UpsellPlan> {
  const offer = (await findCampaignOffers(tx, [campaignId])).find((o) => o.offer_id === offerId);
  if (offer?.role !== 'upsell') {
    throw new AppError('OFFER_NOT_ALLOWED', 400, 'This offer is not an upsell of the campaign', {
      field: 'offer_id',
    });
  }
  return {
    campaignOfferId: offer.campaign_offer_id,
    offerId: offer.offer_id,
    offerCycleId: offer.offer_cycle_id,
    productId: offer.product_id,
    unitPriceAmount: offer.price_amount,
    currency: offer.currency,
  };
}

// The MID an earlier sale used, if it can still take charges
export async function activeMidInTx(tx: Tx, midId: string): Promise<MidChoice> {
  const mid = await findMid(tx, midId);
  if (mid?.status !== 'active' || mid.account_status !== 'active') {
    throw new AppError('MID_UNAVAILABLE', 409, 'The payment account of this order is not active');
  }
  return {
    midId: mid.mid_id,
    midName: mid.mid_name,
    processorId: mid.external_ref,
    descriptor: mid.descriptor,
    providerAccountId: mid.provider_account_id,
    providerCode: mid.provider_code,
    apiBaseUrl: mid.api_base_url,
    credentialsSecretRef: mid.credentials_secret_ref,
  };
}

// An offer's billing plan, as a subscription freezes it at purchase (offer_snapshot)
export type BillingCycle = {
  cycleNo: number;
  offerCycleId: string;
  productId: string;
  priceAmount: number;
  currency: string;
  daysToNext: number | null; // null: the last cycle
  isRepeating: boolean; // bill this cycle again and again until cancelled
  isTrial: boolean;
  isShippable: boolean;
};
export type BillingPlan = { offerKind: string; cycles: BillingCycle[] };

export async function billingPlanInTx(tx: Tx, offerId: string): Promise<BillingPlan> {
  const rows = await findOfferCycles(tx, offerId);
  return {
    offerKind: rows[0]?.offer_kind ?? 'one_time',
    cycles: rows.map((c) => ({
      cycleNo: c.cycle_no,
      offerCycleId: c.id,
      productId: c.product_id,
      priceAmount: c.price_amount,
      currency: c.currency,
      daysToNext: c.days_to_next,
      isRepeating: c.is_repeating,
      isTrial: c.is_trial,
      isShippable: c.is_shippable,
    })),
  };
}

// The MID a rebill charges on. A stand-in for Beast routing, which will pick the MID for
// every attempt (decided 12 Dec): the subscription's last MID while it can take charges,
// else the campaign's first active MID. Only MIDs on the first sale's NMI account: the
// stored-card link (initial_transaction_id) is that account's own transaction id.
export async function rebillMidInTx(
  tx: Tx,
  input: { lastMidId: string | null; campaignId: string; providerAccountId: string },
): Promise<MidChoice | null> {
  if (input.lastMidId) {
    const last = await findMid(tx, input.lastMidId);
    if (
      last?.status === 'active' &&
      last.account_status === 'active' &&
      last.provider_account_id === input.providerAccountId
    ) {
      return midChoice(last);
    }
  }
  const mids = await findCampaignMids(tx, input.campaignId);
  const same = mids.find((m) => m.provider_account_id === input.providerAccountId);
  return same ? midChoice(same) : null;
}

function midChoice(m: {
  mid_id: string;
  mid_name: string;
  external_ref: string | null;
  descriptor: string;
  provider_account_id: string;
  provider_code: string;
  api_base_url: string | null;
  credentials_secret_ref: string | null;
}): MidChoice {
  return {
    midId: m.mid_id,
    midName: m.mid_name,
    processorId: m.external_ref,
    descriptor: m.descriptor,
    providerAccountId: m.provider_account_id,
    providerCode: m.provider_code,
    apiBaseUrl: m.api_base_url,
    credentialsSecretRef: m.credentials_secret_ref,
  };
}
