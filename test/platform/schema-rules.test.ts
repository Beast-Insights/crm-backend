import { sql } from 'kysely';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

import { type Db, withClient } from '../../src/platform/db.js';
import { uuidv7 } from '../../src/platform/ids.js';
import { PARTITIONED_TABLES } from '../../src/worker/jobs/partitions.js';
import { adminDb, appDb, createClient } from '../setup/factories.js';

// The rules every table follows (SCHEMA-SPEC §0.4, docs/DATA-MODEL.md §6), checked against
// the real catalog, so a new table that breaks one fails here.

const CLIENT_SCHEMAS = [
  'access',
  'merchant',
  'catalog',
  'crm',
  'sales',
  'provider',
  'disputes',
  'platform',
];
// tables without client_id, on purpose
const GLOBAL_TABLES = new Set([
  'access.clients',
  'platform.event_consumers',
  'platform.signal_keys',
]);

describe('schema rules', () => {
  let admin: Db;

  beforeAll(() => {
    admin = adminDb();
  });
  afterAll(async () => {
    await admin.destroy();
  });

  const tables = async () => {
    const { rows } = await sql<{
      name: string;
      rls: boolean;
      forced: boolean;
      has_client: boolean;
      kind: string;
    }>`
      SELECT n.nspname || '.' || c.relname AS name, c.relrowsecurity AS rls, c.relforcerowsecurity AS forced,
             c.relkind AS kind,
             EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attname = 'client_id'
                       AND NOT a.attisdropped) AS has_client
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
       WHERE n.nspname = ANY(${CLIENT_SCHEMAS}) AND c.relkind IN ('r', 'p') AND NOT c.relispartition
       ORDER BY 1`.execute(admin);
    return rows;
  };

  it('puts client_id and row-level security on every client table', async () => {
    const broken = (await tables())
      .filter((t) => !GLOBAL_TABLES.has(t.name) && !(t.has_client && t.rls))
      .map((t) => t.name);
    expect(broken).toEqual([]);
  });

  it('forces RLS everywhere except the lookups that run before a client is known', async () => {
    // access.clients and access.api_keys are read by SECURITY DEFINER lookups (find_api_key)
    const notForced = (await tables())
      .filter((t) => t.rls && !t.forced)
      .map((t) => t.name)
      .sort();
    expect(notForced).toEqual(['access.api_keys', 'access.clients']);
  });

  it('includes client_id in every foreign key between client tables', async () => {
    const { rows } = await sql<{ name: string; from_table: string; to_table: string }>`
      SELECT con.conname AS name, con.conrelid::regclass::text AS from_table, con.confrelid::regclass::text AS to_table
        FROM pg_constraint con
        JOIN pg_class f ON f.oid = con.confrelid JOIN pg_namespace fn ON fn.oid = f.relnamespace
       WHERE con.contype = 'f' AND fn.nspname = ANY(${CLIENT_SCHEMAS})
         AND con.confrelid::regclass::text <> 'access.clients'
         AND NOT con.conislocal = false
         AND NOT EXISTS (
           SELECT 1 FROM unnest(con.conkey) k JOIN pg_attribute a
             ON a.attrelid = con.conrelid AND a.attnum = k WHERE a.attname = 'client_id')`.execute(
      admin,
    );
    // signals -> signal_keys: a global registry row may be used by any client
    expect(rows.filter((r) => r.name !== 'signals_key_fkey')).toEqual([]);
  });

  it('lists every partitioned table in the partition job, each with a default partition', async () => {
    const partitioned = (await tables())
      .filter((t) => t.kind === 'p')
      .map((t) => t.name)
      .sort();
    expect(partitioned).toEqual([...PARTITIONED_TABLES].sort());
    const { rows } = await sql<{ parent: string }>`
      SELECT i.inhparent::regclass::text AS parent
        FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
       WHERE pg_get_expr(c.relpartbound, c.oid) = 'DEFAULT'`.execute(admin);
    const withDefault = new Set(rows.map((r) => r.parent));
    expect(partitioned.filter((t) => !withDefault.has(t))).toEqual([]);
  });

  it('gives the app roles no DELETE on any table except the listed plumbing', async () => {
    const { rows } = await sql<{ name: string }>`
      SELECT DISTINCT table_schema || '.' || table_name AS name
        FROM information_schema.role_table_grants
       WHERE privilege_type = 'DELETE' AND grantee IN ('crm_app_rw', 'crm_app_worker', 'crm_app_webhook')
       ORDER BY 1`.execute(admin);
    expect(rows.map((r) => r.name)).toEqual(['platform.idempotency_keys']);
  });
});

describe('new table behaviour', () => {
  let app: Db;
  let admin: Db;
  let clientId: number;
  let otherClientId: number;

  beforeAll(async () => {
    app = appDb();
    admin = adminDb();
    clientId = await createClient(admin);
    otherClientId = await createClient(admin);
  });
  afterAll(async () => {
    await app.destroy();
    await admin.destroy();
  });

  // Minimal catalog + order + card for one client, written as the app (RLS on)
  let seq = 0;
  async function seedOrder(client: number) {
    seq += 1;
    const n = seq;
    const ids = {
      provider: uuidv7(),
      mid: uuidv7(),
      product: uuidv7(),
      offer: uuidv7(),
      cycle: uuidv7(),
      campaign: uuidv7(),
      campaignOffer: uuidv7(),
      customer: uuidv7(),
      address: uuidv7(),
      card: uuidv7(),
      order: uuidv7(),
      item: uuidv7(),
      sale: uuidv7(),
    };
    await withClient(app, client, async (tx) => {
      await tx
        .insertInto('merchant.provider_accounts')
        .values({
          client_id: client,
          id: ids.provider,
          provider_code: 'nmi',
          connector_type: 'payment_processor',
          name: 'NMI',
          environment: 'test',
          credentials_secret_ref: 'env:X',
        })
        .execute();
      await tx
        .insertInto('merchant.mids')
        .values({
          client_id: client,
          id: ids.mid,
          provider_account_id: ids.provider,
          gateway_no: n,
          external_ref: `p${n}`,
          name: 'MID A',
          descriptor: 'DEMO',
          settlement_currency: 'USD',
        })
        .execute();
      await tx
        .insertInto('catalog.products')
        .values({
          client_id: client,
          id: ids.product,
          product_no: n,
          sku: `SKU${n}`,
          name: 'Serum',
          default_price_amount: 4999,
          currency: 'USD',
        })
        .execute();
      await tx
        .insertInto('catalog.offers')
        .values({
          client_id: client,
          id: ids.offer,
          name: 'Serum monthly',
          offer_kind: 'recurring',
        })
        .execute();
      await tx
        .insertInto('catalog.offer_cycles')
        .values({
          client_id: client,
          id: ids.cycle,
          offer_id: ids.offer,
          cycle_no: 0,
          product_id: ids.product,
          price_amount: 4999,
          currency: 'USD',
          days_to_next: 30,
          is_repeating: true,
        })
        .execute();
      await tx
        .insertInto('catalog.campaigns')
        .values({
          client_id: client,
          id: ids.campaign,
          campaign_no: n,
          name: 'Demo',
          currency: 'USD',
        })
        .execute();
      await tx
        .insertInto('catalog.campaign_offers')
        .values({
          client_id: client,
          id: ids.campaignOffer,
          campaign_id: ids.campaign,
          offer_id: ids.offer,
          role: 'main',
          position: 0,
        })
        .execute();
      await tx
        .insertInto('crm.customers')
        .values({
          client_id: client,
          id: ids.customer,
          customer_no: `C${ids.customer.slice(-8)}`,
          email: `${ids.customer}@x.test`,
        })
        .execute();
      await tx
        .insertInto('crm.addresses')
        .values({
          client_id: client,
          id: ids.address,
          customer_id: ids.customer,
          address_type: 'billing',
          line1: '1 Main',
          city: 'Austin',
          postal_code: '78701',
          country_code: 'US',
        })
        .execute();
      await tx
        .insertInto('crm.payment_methods')
        .values({
          client_id: client,
          id: ids.card,
          customer_id: ids.customer,
          method_type: 'card',
          method_family: 'card',
          display_label: 'Visa •1111',
          bin: '41111111',
          last4: '1111',
          brand: 'visa',
          exp_month: 12,
          exp_year: 2030,
          billing_address_id: ids.address,
        })
        .execute();
      await tx
        .insertInto('sales.orders')
        .values({
          client_id: client,
          id: ids.order,
          order_no: Math.floor(Math.random() * 1e9),
          order_type: 'subscription_initial',
          customer_id: ids.customer,
          campaign_id: ids.campaign,
          root_order_id: ids.order,
          currency: 'USD',
          subtotal_amount: 4999,
          total_amount: 4999,
        })
        .execute();
      await tx
        .insertInto('sales.order_items')
        .values({
          client_id: client,
          id: ids.item,
          order_id: ids.order,
          campaign_offer_id: ids.campaignOffer,
          offer_id: ids.offer,
          offer_cycle_id: ids.cycle,
          product_id: ids.product,
          role: 'main',
          position: 0,
          quantity: 1,
          unit_price_amount: 4999,
          total_amount: 4999,
          currency: 'USD',
        })
        .execute();
    });
    return ids;
  }

  async function addSubscription(
    client: number,
    ids: Awaited<ReturnType<typeof seedOrder>>,
    extra = {},
  ) {
    const id = uuidv7();
    await withClient(app, client, (tx) =>
      tx
        .insertInto('sales.subscriptions')
        .values({
          client_id: client,
          id,
          customer_id: ids.customer,
          campaign_id: ids.campaign,
          offer_id: ids.offer,
          origin_order_id: ids.order,
          origin_order_item_id: ids.item,
          payment_method_id: ids.card,
          currency: 'USD',
          next_bill_at: new Date(Date.now() + 30 * 86_400_000),
          next_amount: 4999,
          offer_snapshot: JSON.stringify({ cycles: [] }),
          ...extra,
        })
        .execute(),
    );
    return id;
  }

  it('creates a subscription with its mandate in one transaction (circular keys checked at commit)', async () => {
    const ids = await seedOrder(clientId);
    const subscriptionId = uuidv7();
    const mandateId = uuidv7();
    await withClient(app, clientId, async (tx) => {
      await tx
        .insertInto('sales.subscriptions')
        .values({
          client_id: clientId,
          id: subscriptionId,
          customer_id: ids.customer,
          campaign_id: ids.campaign,
          offer_id: ids.offer,
          origin_order_id: ids.order,
          origin_order_item_id: ids.item,
          payment_method_id: ids.card,
          mandate_id: mandateId,
          currency: 'USD',
          offer_snapshot: JSON.stringify({ cycles: [] }),
        })
        .execute();
      await tx
        .insertInto('sales.mandates')
        .values({
          client_id: clientId,
          id: mandateId,
          subscription_id: subscriptionId,
          payment_method_id: ids.card,
          scheme: 'card_network',
          mandate_type: 'recurring',
          amount_type: 'fixed',
          consent_text_version: 'v1',
          consent_text_sha256: 'a'.repeat(64),
          consent_captured_at: new Date(),
          consent_channel: 'web',
          amount: 4999,
          currency: 'USD',
          interval_days: 30,
        })
        .execute();
    });

    // new terms are a new row; only status moves, and only forward
    await expect(
      withClient(app, clientId, (tx) =>
        tx.updateTable('sales.mandates').set({ amount: 1 }).where('id', '=', mandateId).execute(),
      ),
    ).rejects.toThrow(/new terms are a new row/);
    await withClient(app, clientId, (tx) =>
      tx
        .updateTable('sales.mandates')
        .set({ status: 'revoked', revoked_at: new Date() })
        .where('id', '=', mandateId)
        .execute(),
    );
    await expect(
      withClient(app, clientId, (tx) =>
        tx
          .updateTable('sales.mandates')
          .set({ status: 'active' })
          .where('id', '=', mandateId)
          .execute(),
      ),
    ).rejects.toThrow(/cannot move/);
  });

  it("rejects another client's reason code on a subscription", async () => {
    const ids = await seedOrder(clientId);
    const otherReason = uuidv7();
    await admin
      .insertInto('ref.reason_codes')
      .values({
        id: otherReason,
        client_id: otherClientId,
        category: 'cancel',
        code: `other_${Date.now()}`,
        name: 'x',
      })
      .execute();
    await expect(
      addSubscription(clientId, ids, {
        status: 'cancelled',
        cancelled_at: new Date(),
        next_bill_at: null,
        cancel_reason_code_id: otherReason,
      }),
    ).rejects.toThrow(/not available to client/);
  });

  it('allows one subscription per order item', async () => {
    const ids = await seedOrder(clientId);
    await addSubscription(clientId, ids);
    await expect(addSubscription(clientId, ids)).rejects.toThrow(/subscriptions_origin_item_key/);
  });

  it('lets two customers save the same card (the vault gives it one alias), once each', async () => {
    const first = await seedOrder(clientId);
    const second = await seedOrder(clientId);
    const alias = `tok_sandbox_shared_${uuidv7().replace(/-/g, '')}`;
    const addToken = (card: string) =>
      withClient(app, clientId, (tx) =>
        tx
          .insertInto('crm.payment_method_tokens')
          .values({
            client_id: clientId,
            id: uuidv7(),
            payment_method_id: card,
            token_kind: 'vault',
            provider_code: 'vgs',
            token: alias,
          })
          .execute(),
      );
    await addToken(first.card);
    await addToken(second.card);
    await expect(addToken(first.card)).rejects.toThrow(/payment_method_tokens_token_key/);
  });

  it("can't point at another client's rows", async () => {
    const mine = await seedOrder(clientId);
    const theirs = await seedOrder(otherClientId);
    await expect(addSubscription(clientId, { ...mine, card: theirs.card })).rejects.toThrow(
      /foreign key/,
    );
  });

  it('rejects overlapping funding terms for one MID', async () => {
    const ids = await seedOrder(clientId);
    const processor = uuidv7();
    const bank = uuidv7();
    const terms = (from: string, to: string | null) => ({
      client_id: clientId,
      id: uuidv7(),
      mid_id: ids.mid,
      processor_account_id: processor,
      bank_account_id: bank,
      funding_delay_days: 2,
      fee_settlement: 'daily_net',
      currency: 'USD',
      effective_on: from,
      ended_on: to,
    });
    await withClient(app, clientId, async (tx) => {
      await tx
        .insertInto('merchant.processor_accounts')
        .values({
          client_id: clientId,
          id: processor,
          provider_code: 'nmi',
          name: 'Acquirer',
          ingest_method: 'api',
        })
        .execute();
      await tx
        .insertInto('merchant.bank_accounts')
        .values({
          client_id: clientId,
          id: bank,
          bank_name: 'Chase',
          account_last4: '6789',
          currency: 'USD',
        })
        .execute();
      await tx
        .insertInto('merchant.mid_funding_terms')
        .values(terms('2026-01-01', '2026-07-01'))
        .execute();
      await tx.insertInto('merchant.mid_funding_terms').values(terms('2026-07-01', null)).execute();
    });
    await expect(
      withClient(app, clientId, (tx) =>
        tx.insertInto('merchant.mid_funding_terms').values(terms('2026-06-01', null)).execute(),
      ),
    ).rejects.toThrow(/overlap/);
  });

  it('checks a blocklist entry has the value its match type needs', async () => {
    const reason = await admin
      .selectFrom('ref.reason_codes')
      .select('id')
      .where('category', '=', 'block')
      .where('code', '=', 'fraud')
      .where('client_id', 'is', null)
      .executeTakeFirstOrThrow();
    const entry = (extra: object) => ({
      client_id: clientId,
      id: uuidv7(),
      match_type: 'email',
      reason_code_id: reason.id,
      source: 'agent',
      ...extra,
    });
    await expect(
      withClient(app, clientId, (tx) =>
        tx.insertInto('crm.blocklist_entries').values(entry({})).execute(),
      ),
    ).rejects.toThrow(/blocklist_entries_value_check/);
    await withClient(app, clientId, (tx) =>
      tx
        .insertInto('crm.blocklist_entries')
        .values(entry({ value_normalized: 'fraud@x.test' }))
        .execute(),
    );
  });

  it('lets a void carry the sale’s provider id, but records one approved row per id and type', async () => {
    const ids = await seedOrder(clientId);
    const providerTxnId = `nmi-${uuidv7()}`;
    const voidReason = await admin
      .selectFrom('ref.reason_codes')
      .select('id')
      .where('client_id', 'is', null)
      .where('category', '=', 'void')
      .where('code', '=', 'customer_request')
      .executeTakeFirstOrThrow();
    const sale = uuidv7();
    const row = (id: string, type: 'sale' | 'void', status: 'approved' | 'failed') => ({
      client_id: clientId,
      id,
      order_id: ids.order,
      transaction_type: type,
      charge_role: 'initial',
      root_transaction_id: type === 'sale' ? id : sale,
      parent_transaction_id: type === 'sale' ? null : sale,
      reason_code_id: type === 'sale' ? null : voidReason.id,
      attempt_no: 1,
      method_type: 'card',
      method_family: 'card',
      provider_account_id: ids.provider,
      mid_id: ids.mid,
      amount: 4999,
      currency: 'USD',
      initiated_by: type === 'sale' ? 'customer' : 'merchant',
      cof_type: 'cit_first_store',
      source: 'api',
      card_bin: '41111111',
      card_last4: '1111',
      card_brand: 'visa',
      status,
      failure_source: status === 'failed' ? 'provider_error' : null,
      provider_txn_id: providerTxnId,
      processed_at: new Date(),
    });
    const insert = (values: ReturnType<typeof row>) =>
      withClient(app, clientId, (tx) =>
        tx.insertInto('sales.transactions').values(values).execute(),
      );

    await insert(row(sale, 'sale', 'approved'));
    await insert(row(uuidv7(), 'void', 'failed')); // a refused void carries the sale's id
    await insert(row(uuidv7(), 'void', 'approved')); // and so does the approved one
    // the same approved result can't be recorded twice
    await expect(insert(row(uuidv7(), 'sale', 'approved'))).rejects.toThrow(
      /transactions_provider_txn_approved_key/,
    );
  });

  it('keeps alerts that the network refunded from getting our refund too', async () => {
    const ids = await seedOrder(clientId);
    const sale = uuidv7();
    await withClient(app, clientId, (tx) =>
      tx
        .insertInto('sales.transactions')
        .values({
          client_id: clientId,
          id: sale,
          order_id: ids.order,
          transaction_type: 'sale',
          charge_role: 'initial',
          root_transaction_id: sale,
          attempt_no: 1,
          method_type: 'card',
          method_family: 'card',
          provider_account_id: ids.provider,
          mid_id: ids.mid,
          amount: 4999,
          currency: 'USD',
          initiated_by: 'customer',
          cof_type: 'cit_first_store',
          source: 'api',
          card_bin: '41111111',
          card_last4: '1111',
          card_brand: 'visa',
        })
        .execute(),
    );
    await expect(
      withClient(app, clientId, (tx) =>
        tx
          .insertInto('disputes.alerts')
          .values({
            client_id: clientId,
            id: uuidv7(),
            provider_code: 'verifi',
            provider_alert_id: `a-${uuidv7()}`,
            alert_source: 'rdr',
            alert_type: 'dispute',
            amount: 4999,
            currency: 'USD',
            alert_on: '2026-12-10',
            received_at: new Date(),
            is_refunded_by_network: true,
            refund_transaction_id: sale,
            raw_payload: '{}',
          })
          .execute(),
      ),
    ).rejects.toThrow(/alerts_rdr_refund_check/);
  });

  it('shows global signal keys to every client and a client key only to its owner', async () => {
    const globalKey = `g_${Date.now()}`;
    const ownKey = `own_${Date.now()}`;
    await admin
      .insertInto('platform.signal_keys')
      .values({ id: uuidv7(), key: globalKey, value_type: 'number', description: 'global' })
      .execute();
    await withClient(app, clientId, (tx) =>
      tx
        .insertInto('platform.signal_keys')
        .values({
          id: uuidv7(),
          client_id: clientId,
          key: ownKey,
          value_type: 'bool',
          description: 'mine',
        })
        .execute(),
    );
    const seen = await withClient(app, otherClientId, (tx) =>
      tx
        .selectFrom('platform.signal_keys')
        .select('key')
        .where('key', 'in', [globalKey, ownKey])
        .execute(),
    );
    expect(seen.map((r) => r.key)).toEqual([globalKey]);
  });

  it('makes the new log tables insert-only', async () => {
    const tables = [
      'disputes.dispute_updates',
      'platform.blocklist_hits',
      'platform.signals',
      'platform.import_records',
      'platform.postback_attempts',
      'provider.provider_record_actions',
    ];
    const { rows } = await sql<{ table: string }>`
      SELECT event_object_schema || '.' || event_object_table AS table
        FROM information_schema.triggers
       WHERE trigger_name = 'forbid_change' AND event_manipulation = 'UPDATE'`.execute(admin);
    const guarded = new Set(rows.map((r) => r.table));
    expect(tables.filter((t) => !guarded.has(t))).toEqual([]);
  });
});
