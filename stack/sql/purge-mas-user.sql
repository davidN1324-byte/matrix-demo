-- Full deletion of a MAS user (users.sh user purge). psql variable: name.
-- Deletes the users row and everything that references it through foreign keys (recursively), in one transaction.
-- session_replication_role = replica disables key checks for the transaction: the MAS schema has reference cycles.
\set ON_ERROR_STOP 1
BEGIN;
SET LOCAL session_replication_role = replica;

CREATE FUNCTION pg_temp.purge(p_tbl regclass, p_where text, p_path regclass[]) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE fk record; n bigint;
BEGIN
  IF p_tbl = ANY(p_path) THEN RETURN; END IF;
  FOR fk IN
    SELECT c.conrelid::regclass AS child, a.attname AS ccol, pa.attname AS pcol
    FROM pg_constraint c
    JOIN pg_attribute a  ON a.attrelid = c.conrelid  AND a.attnum = c.conkey[1]
    JOIN pg_attribute pa ON pa.attrelid = c.confrelid AND pa.attnum = c.confkey[1]
    WHERE c.contype = 'f' AND c.confrelid = p_tbl AND array_length(c.conkey, 1) = 1 AND c.conrelid <> p_tbl
  LOOP
    PERFORM pg_temp.purge(fk.child,
      format('%I IN (SELECT %I FROM %s WHERE %s)', fk.ccol, fk.pcol, p_tbl, p_where), p_path || p_tbl);
  END LOOP;
  EXECUTE format('DELETE FROM %s WHERE %s', p_tbl, p_where);
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n > 0 THEN RAISE NOTICE 'mas.%: %', p_tbl, n; END IF;
END $$;

SELECT set_config('purge.name', :'name', true);
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM users WHERE username = current_setting('purge.name')) THEN
    RAISE NOTICE 'mas: no such user';
    RETURN;
  END IF;
  PERFORM pg_temp.purge('users'::regclass,
    format('username = %L', current_setting('purge.name')), ARRAY[]::regclass[]);
END $$;
COMMIT;
