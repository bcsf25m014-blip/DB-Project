-- Shared helpers for the test scripts (included with \ir). Everything lives in the
-- session's temporary schema: nothing is created in the database itself.
\set ON_ERROR_STOP off
\pset pager off
SET client_min_messages = warning;
CREATE TEMP TABLE t (n SERIAL, grp TEXT, name TEXT, ok BOOLEAN, detail TEXT);

-- Records a PASS or FAIL for a condition.
CREATE FUNCTION pg_temp.ck(p_grp TEXT, p_name TEXT, p_cond BOOLEAN, p_detail TEXT DEFAULT NULL)
RETURNS VOID LANGUAGE sql AS $$
    INSERT INTO t(grp, name, ok, detail) VALUES (p_grp, p_name, COALESCE(p_cond, FALSE), p_detail);
$$;

-- Runs a statement that MUST fail with one of the given SQLSTATEs (comma separated).
-- The statement is rolled back whatever happens, so the database is never changed.
CREATE FUNCTION pg_temp.err(p_grp TEXT, p_name TEXT, p_sql TEXT, p_states TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE v_state TEXT; v_msg TEXT;
BEGIN
    BEGIN
        EXECUTE p_sql;
        RAISE EXCEPTION 'statement succeeded' USING ERRCODE = 'XX999';
    EXCEPTION WHEN OTHERS THEN
        v_state := SQLSTATE; v_msg := SQLERRM;
    END;
    INSERT INTO t(grp, name, ok, detail)
    VALUES (p_grp, p_name, v_state = ANY (string_to_array(p_states, ',')),
            CASE WHEN v_state = ANY (string_to_array(p_states, ',')) THEN NULL
                 ELSE 'expected ' || p_states || ' but got ' || v_state || ': ' || left(v_msg, 120) END);
END $$;
\o /dev/null
