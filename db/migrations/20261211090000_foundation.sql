-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- Foundation: schemas, privileges, and the helpers every table uses.
-- Rules (SCHEMA-SPEC §0): every client table has client_id + RLS; no DELETE anywhere
-- (privileges never include DELETE, except the listed plumbing tables).

CREATE SCHEMA ref;
CREATE SCHEMA access;
CREATE SCHEMA merchant;
CREATE SCHEMA catalog;
CREATE SCHEMA crm;
CREATE SCHEMA sales;
CREATE SCHEMA provider;
CREATE SCHEMA disputes;
CREATE SCHEMA platform;

DO $$
DECLARE s text;
BEGIN
  FOREACH s IN ARRAY ARRAY['ref','access','merchant','catalog','crm','sales','provider','disputes','platform'] LOOP
    EXECUTE format('GRANT USAGE ON SCHEMA %I TO crm_app_rw, crm_app_worker, crm_ops_readonly', s);
    -- no DELETE: rows are deactivated, never deleted
    EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA %I GRANT SELECT, INSERT, UPDATE ON TABLES TO crm_app_rw, crm_app_worker', s);
    EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA %I GRANT SELECT ON TABLES TO crm_ops_readonly', s);
    EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA %I GRANT USAGE ON SEQUENCES TO crm_app_rw, crm_app_worker', s);
  END LOOP;
END $$;
GRANT USAGE ON SCHEMA platform, access TO crm_app_auth, crm_app_webhook;

-- The client of the current transaction. Set by the app with
-- set_config('app.client_id', '<id>', true) at the start of every transaction.
-- Not set → NULL → RLS returns no rows and rejects every write.
CREATE FUNCTION platform.current_client_id() RETURNS bigint
  LANGUAGE sql STABLE PARALLEL SAFE
  AS $$ SELECT nullif(current_setting('app.client_id', true), '')::bigint $$;

-- Turns on client isolation for a table that has client_id.
-- FORCE makes it apply to the table owner too.
CREATE FUNCTION platform.enable_client_rls(tbl regclass, force boolean DEFAULT true) RETURNS void
  LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', tbl);
  IF force THEN
    EXECUTE format('ALTER TABLE %s FORCE ROW LEVEL SECURITY', tbl);
  END IF;
  EXECUTE format(
    'CREATE POLICY client_isolation ON %s USING (client_id = (SELECT platform.current_client_id())) '
    'WITH CHECK (client_id = (SELECT platform.current_client_id()))', tbl);
END $$;

-- updated_at on every UPDATE of a mutable table.
CREATE FUNCTION platform.set_updated_at() RETURNS trigger
  LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

-- Insert-only tables: any UPDATE or DELETE fails. Corrections are new rows.
CREATE FUNCTION platform.forbid_change() RETURNS trigger
  LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION '%.% is insert-only: % is not allowed', TG_TABLE_SCHEMA, TG_TABLE_NAME, TG_OP
    USING ERRCODE = 'restrict_violation';
END $$;

CREATE FUNCTION platform.make_insert_only(tbl regclass) RETURNS void
  LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE format(
    'CREATE TRIGGER forbid_change BEFORE UPDATE OR DELETE ON %s FOR EACH ROW EXECUTE FUNCTION platform.forbid_change()',
    tbl);
END $$;

-- Monthly range partitions for tables partitioned on a timestamptz column.
-- Creates the months from the current month to months_ahead. Safe to re-run.
-- Run by the worker every day; every partitioned table also has a DEFAULT partition,
-- so a late or backdated row never fails to insert.
-- SECURITY DEFINER: the worker calls it, and partitions must be created by the owner.
CREATE FUNCTION platform.create_monthly_partitions(parent regclass, months_ahead int DEFAULT 3)
  RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  m date;
  part_name text;
  created int := 0;
  parent_schema text;
  parent_table text;
BEGIN
  SELECT n.nspname, c.relname INTO parent_schema, parent_table
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = parent;
  FOR i IN 0..months_ahead LOOP
    m := (date_trunc('month', now() AT TIME ZONE 'UTC') + make_interval(months => i))::date;
    part_name := format('%s_y%sm%s', parent_table, to_char(m, 'YYYY'), to_char(m, 'MM'));
    IF to_regclass(format('%I.%I', parent_schema, part_name)) IS NULL THEN
      EXECUTE format(
        'CREATE TABLE %I.%I PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        parent_schema, part_name, parent,
        (m::timestamp AT TIME ZONE 'UTC'),
        ((m + interval '1 month')::timestamp AT TIME ZONE 'UTC'));
      created := created + 1;
    END IF;
  END LOOP;
  RETURN created;
END $$;

GRANT EXECUTE ON FUNCTION platform.current_client_id() TO crm_app_rw, crm_app_worker, crm_app_webhook, crm_app_auth, crm_ops_readonly;
REVOKE ALL ON FUNCTION platform.create_monthly_partitions(regclass, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION platform.create_monthly_partitions(regclass, int) TO crm_app_worker;

-- migrate:down
DROP SCHEMA platform, disputes, provider, sales, crm, catalog, merchant, access, ref CASCADE;
