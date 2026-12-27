-- pg_lattice 0.2.0 -> the 0.1.0 catalog that image b7882932 expects. Run as a superuser in each updated
-- database BEFORE going back to the old image. Keeps data, bindings, indexes and _lattice.query_shapes.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '5s';
CREATE OR REPLACE FUNCTION lattice.extract_text(doc jsonb, path text[])
RETURNS text
LANGUAGE c IMMUTABLE STRICT PARALLEL SAFE
AS '$libdir/pg_lattice', 'lattice_extract_text_wrapper';

CREATE OR REPLACE FUNCTION lattice.extract_bool(doc jsonb, path text[])
RETURNS boolean
LANGUAGE c IMMUTABLE STRICT PARALLEL SAFE
AS '$libdir/pg_lattice', 'lattice_extract_bool_wrapper';

CREATE OR REPLACE FUNCTION lattice.extract_int8(doc jsonb, path text[])
RETURNS bigint
LANGUAGE c IMMUTABLE STRICT PARALLEL SAFE
AS '$libdir/pg_lattice', 'lattice_extract_int8_wrapper';

CREATE OR REPLACE FUNCTION lattice.extract_numeric(doc jsonb, path text[])
RETURNS numeric
LANGUAGE c IMMUTABLE STRICT PARALLEL SAFE
AS '$libdir/pg_lattice', 'lattice_extract_numeric_wrapper';

CREATE OR REPLACE FUNCTION lattice.extract_float8(doc jsonb, path text[])
RETURNS double precision
LANGUAGE c IMMUTABLE STRICT PARALLEL SAFE
AS '$libdir/pg_lattice', 'lattice_extract_float8_wrapper';

CREATE OR REPLACE FUNCTION lattice.extract_uuid(doc jsonb, path text[])
RETURNS uuid
LANGUAGE c IMMUTABLE STRICT PARALLEL SAFE
AS '$libdir/pg_lattice', 'lattice_extract_uuid_wrapper';

CREATE OR REPLACE FUNCTION lattice.extract_timestamptz(doc jsonb, path text[])
RETURNS timestamptz
LANGUAGE c IMMUTABLE STRICT PARALLEL SAFE
AS '$libdir/pg_lattice', 'lattice_extract_timestamptz_wrapper';

CREATE OR REPLACE FUNCTION lattice.extract_jsonb(doc jsonb, path text[])
RETURNS jsonb
LANGUAGE c IMMUTABLE STRICT PARALLEL SAFE
AS '$libdir/pg_lattice', 'lattice_extract_jsonb_wrapper';

DO $rb$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['lattice_bindings_gate_ins', 'lattice_bindings_gate_del_trunc', 'lattice_bindings_gate_upd_state'] LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON _lattice.bindings', t);
    END LOOP;
END $rb$;
UPDATE pg_catalog.pg_extension SET extversion = '0.1.0' WHERE extname = 'pg_lattice';
COMMIT;
