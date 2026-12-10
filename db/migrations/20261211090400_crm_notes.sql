-- migrate:up
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- SCHEMA-SPEC §5 crm.notes: the sample module that proves the foundation.
-- Insert-only; each note also writes a note.added event.

CREATE TABLE crm.notes (
  client_id bigint NOT NULL,
  id uuid NOT NULL,
  entity_type text NOT NULL,
  entity_id uuid NOT NULL,
  body text NOT NULL,
  author_user_id uuid,
  author_api_key_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT notes_pkey PRIMARY KEY (client_id, id),
  CONSTRAINT notes_client_id_fkey FOREIGN KEY (client_id) REFERENCES access.clients (id),
  CONSTRAINT notes_entity_type_check CHECK (entity_type IN ('customer', 'order', 'subscription', 'transaction')),
  CONSTRAINT notes_body_check CHECK (length(body) BETWEEN 1 AND 5000),
  CONSTRAINT notes_author_check CHECK (num_nonnulls(author_user_id, author_api_key_id) = 1)
);
CREATE INDEX notes_client_id_entity_idx ON crm.notes (client_id, entity_type, entity_id, created_at);
SELECT platform.enable_client_rls('crm.notes');
SELECT platform.make_insert_only('crm.notes');

-- migrate:down
DROP TABLE crm.notes;
