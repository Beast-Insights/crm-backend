import type { Tx } from '../../platform/db.js';

// SQL for catalog and merchant tables. Only service.ts calls these.

export async function findActiveCampaigns(tx: Tx) {
  return tx
    .selectFrom('catalog.campaigns')
    .select(['id', 'campaign_no', 'name', 'currency'])
    .where('status', '=', 'active')
    .orderBy('campaign_no')
    .execute();
}

export async function findCampaignOffers(tx: Tx, campaignIds: string[]) {
  if (campaignIds.length === 0) {
    return [];
  }
  return tx
    .selectFrom('catalog.campaign_offers as co')
    .innerJoin('catalog.offers as o', (j) =>
      j.onRef('o.client_id', '=', 'co.client_id').onRef('o.id', '=', 'co.offer_id'),
    )
    .innerJoin('catalog.offer_cycles as c', (j) =>
      j
        .onRef('c.client_id', '=', 'o.client_id')
        .onRef('c.offer_id', '=', 'o.id')
        .on('c.cycle_no', '=', 0),
    )
    .innerJoin('catalog.products as p', (j) =>
      j.onRef('p.client_id', '=', 'c.client_id').onRef('p.id', '=', 'c.product_id'),
    )
    .select([
      'co.id as campaign_offer_id',
      'co.campaign_id',
      'co.role',
      'co.position',
      'o.id as offer_id',
      'o.name as offer_name',
      'o.offer_kind',
      'c.id as offer_cycle_id',
      'c.price_amount',
      'c.currency',
      'p.id as product_id',
      'p.name as product_name',
    ])
    .where('co.campaign_id', 'in', campaignIds)
    .where('co.status', '=', 'active')
    .where('o.status', '=', 'active')
    .orderBy('co.position')
    .execute();
}

export async function findCampaign(tx: Tx, campaignId: string) {
  return tx
    .selectFrom('catalog.campaigns')
    .select(['id', 'name', 'currency', 'status', 'duplicate_order_window_seconds'])
    .where('id', '=', campaignId)
    .executeTakeFirst();
}

// The campaign's active MIDs with their provider account, in gateway_no order.
export async function findCampaignMids(tx: Tx, campaignId: string) {
  return tx
    .selectFrom('catalog.campaign_mids as cm')
    .innerJoin('merchant.mids as m', (j) =>
      j.onRef('m.client_id', '=', 'cm.client_id').onRef('m.id', '=', 'cm.mid_id'),
    )
    .innerJoin('merchant.provider_accounts as a', (j) =>
      j.onRef('a.client_id', '=', 'm.client_id').onRef('a.id', '=', 'm.provider_account_id'),
    )
    .select([
      'm.id as mid_id',
      'm.name as mid_name',
      'm.external_ref',
      'm.descriptor',
      'a.id as provider_account_id',
      'a.provider_code',
      'a.api_base_url',
      'a.credentials_secret_ref',
    ])
    .where('cm.campaign_id', '=', campaignId)
    .where('cm.status', '=', 'active')
    .where('m.status', '=', 'active')
    .where('a.status', '=', 'active')
    .orderBy('m.gateway_no')
    .execute();
}

export async function findProviderAccount(tx: Tx, providerAccountId: string) {
  return tx
    .selectFrom('merchant.provider_accounts')
    .select(['id', 'provider_code', 'api_base_url', 'credentials_secret_ref'])
    .where('id', '=', providerAccountId)
    .executeTakeFirst();
}

// One MID with its provider account (for a charge on the MID an earlier sale used)
export async function findMid(tx: Tx, midId: string) {
  return tx
    .selectFrom('merchant.mids as m')
    .innerJoin('merchant.provider_accounts as a', (j) =>
      j.onRef('a.client_id', '=', 'm.client_id').onRef('a.id', '=', 'm.provider_account_id'),
    )
    .select([
      'm.id as mid_id',
      'm.name as mid_name',
      'm.external_ref',
      'm.descriptor',
      'm.status',
      'a.id as provider_account_id',
      'a.provider_code',
      'a.api_base_url',
      'a.credentials_secret_ref',
      'a.status as account_status',
    ])
    .where('m.id', '=', midId)
    .executeTakeFirst();
}

// Every billing cycle of an offer, first (0) to last
export async function findOfferCycles(tx: Tx, offerId: string) {
  return tx
    .selectFrom('catalog.offer_cycles as c')
    .innerJoin('catalog.offers as o', (j) =>
      j.onRef('o.client_id', '=', 'c.client_id').onRef('o.id', '=', 'c.offer_id'),
    )
    .select([
      'o.offer_kind',
      'c.id',
      'c.cycle_no',
      'c.product_id',
      'c.price_amount',
      'c.currency',
      'c.days_to_next',
      'c.is_repeating',
      'c.is_trial',
      'c.is_shippable',
    ])
    .where('c.offer_id', '=', offerId)
    .orderBy('c.cycle_no')
    .execute();
}
