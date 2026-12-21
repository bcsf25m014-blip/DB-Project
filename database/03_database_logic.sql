-- =====================================================================
-- DATABASE LOGIC: audit table, stored functions/procedures, triggers and the
-- backtest engine.
--
-- Run AFTER 01_schema_and_data.sql and 02_views.sql. Not re-runnable (objects are
-- created, not replaced): run it once per database.
--
-- Business-rule violations raise errors with custom SQLSTATE codes (class "BT"):
--   BT001 user not ACTIVE            BT002 strategy not ACTIVE
--   BT003 illegal backtest status    BT004 run parameters locked
--   BT005 invalid simulated trade    BT006 strategy version is immutable
--   BT007 audit log is append-only   BT008 direct market-data change blocked
--   BT101-BT104 create_strategy_version   BT201-BT210 submit_backtest
--   BT301-BT305 advance_backtest          BT401-BT408 correct_market_data
--   BT011 results only while RUNNING      BT012 order rules       BT013 incomplete backtest
--   BT014 role change only via routine    BT015 admin-only actor  BT016 risk breach rules
--   BT017 parameters frozen once used     BT018 signal period     BT019 results immutable
--   BT020 order status rules
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- 1. AUDIT TABLE (append-only; filled by triggers)
-- ---------------------------------------------------------------------
CREATE TABLE audit_log (
    audit_id     BIGINT GENERATED ALWAYS AS IDENTITY,
    table_name   VARCHAR(63) NOT NULL,
    record_id    BIGINT,
    action       VARCHAR(10) NOT NULL,
    old_data     JSONB,
    new_data     JSONB,
    changed_by   TEXT        NOT NULL,    -- login (session) user
    acting_role  TEXT        NOT NULL,    -- role in effect (SET ROLE), else the login user
    changed_at   TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT pk_audit_log PRIMARY KEY (audit_id),
    CONSTRAINT chk_audit_action CHECK (action IN ('INSERT', 'UPDATE', 'DELETE'))
);

CREATE INDEX idx_audit_log_table_record ON audit_log (table_name, record_id);
CREATE INDEX idx_audit_log_changed_at   ON audit_log (changed_at);

COMMENT ON TABLE audit_log IS
    'Append-only change history written by triggers. password_hash is never stored here.';


-- ---------------------------------------------------------------------
-- 2. HELPER FUNCTION: next trading date
-- ---------------------------------------------------------------------
CREATE FUNCTION next_trading_date(p_listing_id BIGINT, p_after DATE)
RETURNS DATE
LANGUAGE sql STABLE
AS $$
    SELECT MIN(m.trading_date)
    FROM market_data m
    WHERE m.listing_id = p_listing_id
      AND m.trading_date > p_after;
$$;

COMMENT ON FUNCTION next_trading_date(BIGINT, DATE) IS
    'First trading date strictly after p_after for which market data exists for the listing; NULL if none. Used for NEXT_DAY_OPEN execution.';


-- =====================================================================
-- 3. STORED FUNCTIONS / PROCEDURES (business logic)
--    All are SECURITY DEFINER with a fixed search_path: callers need
--    EXECUTE only, not direct table privileges (execute rights are withdrawn from PUBLIC at the end of this script).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 3.1 create_strategy_version
-- Adds the next version of a strategy. The strategy row is locked first, so two
-- sessions creating a version at the same time are serialised and get
-- consecutive numbers instead of a duplicate-key error.
-- ---------------------------------------------------------------------
CREATE FUNCTION create_strategy_version(
    p_user_id       BIGINT,
    p_strategy_id   BIGINT,
    p_trading_logic TEXT,
    p_parameters    JSONB
)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_strategy trading_strategy%ROWTYPE;
    v_next     INTEGER;
    v_parent   BIGINT;
    v_new_id   BIGINT;
BEGIN
    SELECT * INTO v_strategy
    FROM trading_strategy
    WHERE strategy_id = p_strategy_id
    FOR UPDATE;                                   -- serialises concurrent callers

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Strategy % does not exist', p_strategy_id USING ERRCODE = 'BT101';
    END IF;
    IF v_strategy.user_id <> p_user_id THEN
        RAISE EXCEPTION 'User % does not own strategy %', p_user_id, p_strategy_id USING ERRCODE = 'BT102';
    END IF;
    IF v_strategy.strategy_status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'Strategy % is % and cannot receive new versions', p_strategy_id, v_strategy.strategy_status
              USING ERRCODE = 'BT103';
    END IF;
    IF p_trading_logic IS NULL OR btrim(p_trading_logic) = '' THEN
        RAISE EXCEPTION 'Trading logic must not be blank' USING ERRCODE = 'BT104';
    END IF;
    IF p_parameters IS NULL OR jsonb_typeof(p_parameters) <> 'object' THEN
        RAISE EXCEPTION 'Parameters must be a JSON object' USING ERRCODE = 'BT104';
    END IF;

    IF EXISTS (SELECT 1 FROM jsonb_each(p_parameters) e
               WHERE jsonb_typeof(e.value) <> 'number' OR e.key !~ '^[a-z][a-z0-9_]*$') THEN
        RAISE EXCEPTION 'Every parameter must have a lower-case name and a numeric value' USING ERRCODE = 'BT104';
    END IF;

    SELECT version_number, version_id INTO v_next, v_parent
    FROM strategy_version
    WHERE strategy_id = p_strategy_id
    ORDER BY version_number DESC
    LIMIT 1;
    v_next := COALESCE(v_next, 0) + 1;

    INSERT INTO strategy_version (strategy_id, version_number, parent_version_id, trading_logic)
    VALUES (p_strategy_id, v_next, v_parent, btrim(p_trading_logic))
    RETURNING version_id INTO v_new_id;

    INSERT INTO strategy_parameter (version_id, parameter_name, parameter_value)
    SELECT v_new_id, e.key, (e.value)::TEXT::NUMERIC
    FROM jsonb_each(p_parameters) e;

    UPDATE trading_strategy SET updated_at = CURRENT_TIMESTAMP WHERE strategy_id = p_strategy_id;

    RETURN v_next;
END;
$$;

COMMENT ON FUNCTION create_strategy_version(BIGINT, BIGINT, TEXT, JSONB) IS
    'Creates the next version of an ACTIVE strategy owned by the user. Locks the strategy row so concurrent calls get consecutive numbers.';


-- ---------------------------------------------------------------------
-- 3.2 submit_backtest
-- Creates a PENDING backtest together with its configuration, selected stocks and
-- default risk limits as ONE atomic unit: any failed check leaves nothing behind.
-- ---------------------------------------------------------------------
CREATE FUNCTION submit_backtest(
    p_user_id                 BIGINT,
    p_strategy_id             BIGINT,
    p_start_date              DATE,
    p_end_date                DATE,
    p_initial_capital         NUMERIC,
    p_listing_symbols         TEXT[],
    p_version_number          INTEGER DEFAULT NULL,       -- NULL = latest version
    p_transaction_cost_rate   NUMERIC DEFAULT 0.001,
    p_slippage_rate           NUMERIC DEFAULT 0.0005,
    p_risk_free_rate_annual   NUMERIC DEFAULT 0.10,
    p_add_default_risk_limits BOOLEAN DEFAULT TRUE
)
RETURNS BIGINT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_user        app_user%ROWTYPE;
    v_strategy    trading_strategy%ROWTYPE;
    v_version_id  BIGINT;
    v_backtest_id BIGINT;
    v_symbol      TEXT;
    v_listing_id  BIGINT;
    v_listing_ids BIGINT[] := '{}';
    v_count       INTEGER;
    v_rows        INTEGER;
BEGIN
    SELECT * INTO v_user FROM app_user WHERE user_id = p_user_id;
    IF NOT FOUND OR v_user.account_status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'User % does not exist or is not ACTIVE', p_user_id USING ERRCODE = 'BT201';
    END IF;

    SELECT * INTO v_strategy FROM trading_strategy WHERE strategy_id = p_strategy_id FOR SHARE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Strategy % does not exist', p_strategy_id USING ERRCODE = 'BT101';
    END IF;
    IF v_strategy.user_id <> p_user_id THEN
        RAISE EXCEPTION 'User % does not own strategy %', p_user_id, p_strategy_id USING ERRCODE = 'BT102';
    END IF;
    IF v_strategy.strategy_status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'Strategy % is % and cannot be backtested', p_strategy_id, v_strategy.strategy_status
              USING ERRCODE = 'BT103';
    END IF;

    IF p_start_date IS NULL OR p_end_date IS NULL OR p_start_date >= p_end_date THEN
        RAISE EXCEPTION 'Start date must be before end date' USING ERRCODE = 'BT202';
    END IF;
    IF p_initial_capital IS NULL OR p_initial_capital <= 0 THEN
        RAISE EXCEPTION 'Initial capital must be positive' USING ERRCODE = 'BT203';
    END IF;
    IF p_transaction_cost_rate < 0 OR p_slippage_rate < 0 OR p_slippage_rate >= 1 THEN
        RAISE EXCEPTION 'Invalid transaction cost or slippage rate' USING ERRCODE = 'BT204';
    END IF;
    IF p_listing_symbols IS NULL OR cardinality(p_listing_symbols) = 0 THEN
        RAISE EXCEPTION 'At least one stock must be selected' USING ERRCODE = 'BT205';
    END IF;

    -- Version: the requested one, or the latest
    SELECT sv.version_id INTO v_version_id
    FROM strategy_version sv
    WHERE sv.strategy_id = p_strategy_id
      AND sv.version_number = COALESCE(p_version_number,
              (SELECT MAX(version_number) FROM strategy_version WHERE strategy_id = p_strategy_id));
    IF v_version_id IS NULL THEN
        RAISE EXCEPTION 'Strategy % has no matching version', p_strategy_id USING ERRCODE = 'BT210';
    END IF;

    -- Resolve and validate every selected stock (duplicates are ignored)
    FOR v_symbol IN
        SELECT DISTINCT upper(btrim(s)) FROM unnest(p_listing_symbols) AS s ORDER BY 1
    LOOP
        SELECT COUNT(*), MIN(listing_id) INTO v_count, v_listing_id
        FROM instrument_listing
        WHERE listing_symbol = v_symbol;

        IF v_count = 0 THEN
            RAISE EXCEPTION 'Unknown stock symbol %', v_symbol USING ERRCODE = 'BT206';
        ELSIF v_count > 1 THEN
            RAISE EXCEPTION 'Symbol % is ambiguous (several listings)', v_symbol USING ERRCODE = 'BT207';
        END IF;

        IF EXISTS (SELECT 1 FROM instrument_listing
                   WHERE listing_id = v_listing_id
                     AND ((listing_date   IS NOT NULL AND listing_date   > p_start_date)
                       OR (delisting_date IS NOT NULL AND delisting_date < p_end_date))) THEN
            RAISE EXCEPTION 'Stock % was not listed for the whole period', v_symbol USING ERRCODE = 'BT209';
        END IF;

        SELECT COUNT(*) INTO v_rows
        FROM market_data
        WHERE listing_id = v_listing_id AND trading_date BETWEEN p_start_date AND p_end_date;
        IF v_rows < 2 THEN
            RAISE EXCEPTION 'Not enough market data for % between % and %', v_symbol, p_start_date, p_end_date
                  USING ERRCODE = 'BT208';
        END IF;

        v_listing_ids := v_listing_ids || v_listing_id;
    END LOOP;

    -- Everything below happens in the caller's transaction: all or nothing
    INSERT INTO backtest (user_id, strategy_id, version_id, start_date, end_date, initial_capital)
    VALUES (p_user_id, p_strategy_id, v_version_id, p_start_date, p_end_date, p_initial_capital)
    RETURNING backtest_id INTO v_backtest_id;

    INSERT INTO backtest_configuration (backtest_id, transaction_cost_rate, slippage_rate, risk_free_rate_annual, execution_model)
    VALUES (v_backtest_id, p_transaction_cost_rate, p_slippage_rate, p_risk_free_rate_annual, 'NEXT_DAY_OPEN');

    INSERT INTO backtest_stock (backtest_id, listing_id)
    SELECT v_backtest_id, UNNEST(v_listing_ids);

    IF p_add_default_risk_limits THEN
        INSERT INTO risk_limit (backtest_id, limit_type, threshold_value) VALUES
            (v_backtest_id, 'MAX_DRAWDOWN',            0.20),
            (v_backtest_id, 'MAX_DAILY_LOSS',          0.05),
            (v_backtest_id, 'MAX_POSITION_ALLOCATION', 0.30);
    END IF;

    RETURN v_backtest_id;
END;
$$;

COMMENT ON FUNCTION submit_backtest(BIGINT, BIGINT, DATE, DATE, NUMERIC, TEXT[], INTEGER, NUMERIC, NUMERIC, NUMERIC, BOOLEAN) IS
    'Validates a backtest request and creates the PENDING backtest, its configuration, selected stocks and default risk limits atomically. Returns backtest_id.';


-- ---------------------------------------------------------------------
-- 3.3 advance_backtest (PROCEDURE: CALL advance_backtest(...))
-- Moves a backtest through its lifecycle. Only the owner or an ADMIN may do so;
-- the allowed transitions and timestamps are enforced by trigger trg_backtest_rules.
-- ---------------------------------------------------------------------
CREATE PROCEDURE advance_backtest(
    p_actor_user_id BIGINT,
    p_backtest_id   BIGINT,
    p_new_status    TEXT,
    p_error_details TEXT DEFAULT NULL
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_actor app_user%ROWTYPE;
    v_bt    backtest%ROWTYPE;
BEGIN
    SELECT * INTO v_actor FROM app_user WHERE user_id = p_actor_user_id;
    IF NOT FOUND OR v_actor.account_status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'Actor % does not exist or is not ACTIVE', p_actor_user_id USING ERRCODE = 'BT201';
    END IF;

    SELECT * INTO v_bt FROM backtest WHERE backtest_id = p_backtest_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Backtest % does not exist', p_backtest_id USING ERRCODE = 'BT301';
    END IF;
    IF v_bt.user_id <> p_actor_user_id AND v_actor.role <> 'ADMIN' THEN
        RAISE EXCEPTION 'User % may not change backtest %', p_actor_user_id, p_backtest_id USING ERRCODE = 'BT302';
    END IF;
    IF p_new_status NOT IN ('RUNNING', 'COMPLETED', 'FAILED') THEN
        RAISE EXCEPTION 'Status % cannot be requested', p_new_status USING ERRCODE = 'BT303';
    END IF;

    UPDATE backtest
    SET execution_status = p_new_status,
        error_details    = CASE WHEN p_new_status = 'FAILED' THEN p_error_details ELSE NULL END
    WHERE backtest_id = p_backtest_id;
END;
$$;

COMMENT ON PROCEDURE advance_backtest(BIGINT, BIGINT, TEXT, TEXT) IS
    'Owner or ADMIN moves a backtest to RUNNING, COMPLETED or FAILED. Legal transitions and timestamps are enforced by trigger.';


-- ---------------------------------------------------------------------
-- 3.4 correct_market_data (PROCEDURE)
-- The only supported way to change a stored price/volume: an ADMIN supplies a
-- reason, the change and its audit record (market_data_correction) are written in
-- the same transaction. The guard trigger blocks direct updates.
-- ---------------------------------------------------------------------
CREATE PROCEDURE correct_market_data(
    p_market_data_id BIGINT,
    p_admin_user_id  BIGINT,
    p_column_name    TEXT,
    p_new_value      NUMERIC,
    p_reason         TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_admin app_user%ROWTYPE;
    v_old   NUMERIC;
BEGIN
    SELECT * INTO v_admin FROM app_user WHERE user_id = p_admin_user_id;
    IF NOT FOUND OR v_admin.role <> 'ADMIN' OR v_admin.account_status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'Only an ACTIVE administrator may correct market data' USING ERRCODE = 'BT401';
    END IF;
    IF p_column_name NOT IN ('open_price', 'high_price', 'low_price', 'close_price', 'volume') THEN
        RAISE EXCEPTION 'Column % cannot be corrected', p_column_name USING ERRCODE = 'BT402';
    END IF;
    IF p_reason IS NULL OR btrim(p_reason) = '' THEN
        RAISE EXCEPTION 'A correction reason is required' USING ERRCODE = 'BT403';
    END IF;
    IF p_new_value IS NULL OR p_new_value < 0 THEN
        RAISE EXCEPTION 'New value must be zero or positive' USING ERRCODE = 'BT404';
    END IF;
    IF p_column_name = 'volume' AND p_new_value <> trunc(p_new_value) THEN
        RAISE EXCEPTION 'Volume must be a whole number' USING ERRCODE = 'BT404';
    END IF;

    -- Lock the row and read the current value
    EXECUTE format('SELECT %I::NUMERIC FROM market_data WHERE market_data_id = $1 FOR UPDATE', p_column_name)
       INTO v_old USING p_market_data_id;
    IF NOT FOUND OR v_old IS NULL THEN
        RAISE EXCEPTION 'Market data row % does not exist', p_market_data_id USING ERRCODE = 'BT405';
    END IF;
    IF v_old = p_new_value THEN
        RAISE EXCEPTION 'New value equals the current value' USING ERRCODE = 'BT406';
    END IF;

    -- Allow the guard trigger to pass for this transaction only
    PERFORM set_config('app.market_data_correction', 'on', TRUE);

    IF p_column_name = 'volume' THEN
        UPDATE market_data SET volume = p_new_value::BIGINT WHERE market_data_id = p_market_data_id;
    ELSE
        EXECUTE format('UPDATE market_data SET %I = $1 WHERE market_data_id = $2', p_column_name)
           USING p_new_value, p_market_data_id;
    END IF;

    PERFORM set_config('app.market_data_correction', 'off', TRUE);

    INSERT INTO market_data_correction
        (market_data_id, admin_user_id, column_name, old_value, new_value, correction_reason)
    VALUES (p_market_data_id, p_admin_user_id, p_column_name, v_old, p_new_value, btrim(p_reason));
END;
$$;

COMMENT ON PROCEDURE correct_market_data(BIGINT, BIGINT, TEXT, NUMERIC, TEXT) IS
    'ADMIN-only market-data correction: validates, updates the value and records old/new value and reason in one transaction. OHLC consistency is enforced by the table checks (a bad value rolls everything back).';


-- =====================================================================
-- 4. TRIGGERS
-- =====================================================================

-- ---------------------------------------------------------------------
-- 4.1 Derived value maintenance: updated_at
-- ---------------------------------------------------------------------
CREATE FUNCTION set_updated_at() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := CURRENT_TIMESTAMP;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_app_user_updated_at
    BEFORE UPDATE ON app_user
    FOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*)
    EXECUTE FUNCTION set_updated_at();

CREATE TRIGGER trg_trading_strategy_updated_at
    BEFORE UPDATE ON trading_strategy
    FOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*)
    EXECUTE FUNCTION set_updated_at();


-- ---------------------------------------------------------------------
-- 4.2 Audit logging (generic): who changed what, old and new values
--     The primary-key column name is passed as the trigger argument.
--     password_hash is never copied; a password change is recorded as a flag.
-- ---------------------------------------------------------------------
CREATE FUNCTION audit_row_change() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_old     jsonb;
    v_new     jsonb;
    v_old_pwd jsonb;
    v_new_pwd jsonb;
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        v_old_pwd := to_jsonb(OLD) -> 'password_hash';
        v_old     := to_jsonb(OLD) - 'password_hash';
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        v_new_pwd := to_jsonb(NEW) -> 'password_hash';
        v_new     := to_jsonb(NEW) - 'password_hash';
    END IF;

    IF TG_OP = 'UPDATE' THEN
        -- (works for every table: only app_user has a password_hash key)
        IF v_old_pwd IS DISTINCT FROM v_new_pwd THEN
            v_new := v_new || '{"password_changed": true}'::jsonb;
        END IF;
        -- ignore updates that change nothing except the maintained updated_at
        IF (v_old - 'updated_at') = (v_new - 'updated_at') THEN
            RETURN NULL;
        END IF;
    END IF;

    INSERT INTO audit_log (table_name, record_id, action, old_data, new_data, changed_by, acting_role)
    VALUES (TG_TABLE_NAME,
            (COALESCE(v_new, v_old) ->> TG_ARGV[0])::BIGINT,
            TG_OP, v_old, v_new,
            session_user,
            COALESCE(NULLIF(current_setting('role', TRUE), 'none'), session_user));
    RETURN NULL;
END;
$$;

CREATE TRIGGER trg_audit_app_user
    AFTER INSERT OR UPDATE OR DELETE ON app_user
    FOR EACH ROW EXECUTE FUNCTION audit_row_change('user_id');

CREATE TRIGGER trg_audit_trading_strategy
    AFTER INSERT OR UPDATE OR DELETE ON trading_strategy
    FOR EACH ROW EXECUTE FUNCTION audit_row_change('strategy_id');

CREATE TRIGGER trg_audit_backtest
    AFTER INSERT OR UPDATE OR DELETE ON backtest
    FOR EACH ROW EXECUTE FUNCTION audit_row_change('backtest_id');

-- market_data: only changes and deletions (the 500 seed inserts would only add noise)
CREATE TRIGGER trg_audit_market_data
    AFTER UPDATE OR DELETE ON market_data
    FOR EACH ROW EXECUTE FUNCTION audit_row_change('market_data_id');


-- ---------------------------------------------------------------------
-- 4.3 Rule enforcement: backtest lifecycle
--     INSERT : user must be ACTIVE and strategy must be ACTIVE
--     UPDATE : legal status transitions only, timestamps maintained automatically,
--              finished backtests are locked, run parameters freeze once started
--       PENDING -> RUNNING | FAILED      RUNNING -> COMPLETED | FAILED
-- ---------------------------------------------------------------------
CREATE FUNCTION enforce_backtest_rules() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_user_status     TEXT;
    v_strategy_status TEXT;
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.execution_status <> 'PENDING' THEN
            RAISE EXCEPTION 'A new backtest must start as PENDING (not %)', NEW.execution_status
                  USING ERRCODE = 'BT003';
        END IF;
        SELECT account_status INTO v_user_status FROM app_user WHERE user_id = NEW.user_id;
        IF v_user_status IS DISTINCT FROM 'ACTIVE' THEN
            RAISE EXCEPTION 'Backtest rejected: user % is not ACTIVE (status: %)', NEW.user_id, COALESCE(v_user_status, 'missing')
                  USING ERRCODE = 'BT001';
        END IF;
        SELECT strategy_status INTO v_strategy_status FROM trading_strategy WHERE strategy_id = NEW.strategy_id;
        IF v_strategy_status IS DISTINCT FROM 'ACTIVE' THEN
            RAISE EXCEPTION 'Backtest rejected: strategy % is not ACTIVE (status: %)', NEW.strategy_id, COALESCE(v_strategy_status, 'missing')
                  USING ERRCODE = 'BT002';
        END IF;
        RETURN NEW;
    END IF;

    -- UPDATE
    IF OLD.execution_status IN ('COMPLETED', 'FAILED') THEN
        RAISE EXCEPTION 'Backtest % is % and can no longer be changed', OLD.backtest_id, OLD.execution_status
              USING ERRCODE = 'BT003';
    END IF;

    IF OLD.execution_status <> 'PENDING'
       AND (NEW.user_id, NEW.strategy_id, NEW.version_id, NEW.start_date, NEW.end_date, NEW.initial_capital)
           IS DISTINCT FROM
           (OLD.user_id, OLD.strategy_id, OLD.version_id, OLD.start_date, OLD.end_date, OLD.initial_capital) THEN
        RAISE EXCEPTION 'Run parameters of backtest % are locked once it has started', OLD.backtest_id
              USING ERRCODE = 'BT004';
    END IF;

    IF NEW.execution_status <> OLD.execution_status THEN
        IF NOT ((OLD.execution_status = 'PENDING' AND NEW.execution_status IN ('RUNNING', 'FAILED'))
             OR (OLD.execution_status = 'RUNNING' AND NEW.execution_status IN ('COMPLETED', 'FAILED'))) THEN
            RAISE EXCEPTION 'Illegal status change % -> % for backtest %', OLD.execution_status, NEW.execution_status, OLD.backtest_id
                  USING ERRCODE = 'BT003';
        END IF;

        IF NEW.execution_status = 'RUNNING' THEN
            NEW.started_at := COALESCE(NEW.started_at, CURRENT_TIMESTAMP);
        ELSIF NEW.execution_status = 'COMPLETED' THEN
            IF NEW.error_details IS NOT NULL THEN
                RAISE EXCEPTION 'A COMPLETED backtest cannot carry error details' USING ERRCODE = 'BT003';
            END IF;
            NEW.finished_at := COALESCE(NEW.finished_at, CURRENT_TIMESTAMP);
        ELSE  -- FAILED
            IF NEW.error_details IS NULL OR btrim(NEW.error_details) = '' THEN
                RAISE EXCEPTION 'A FAILED backtest needs error details' USING ERRCODE = 'BT003';
            END IF;
            NEW.started_at  := COALESCE(NEW.started_at,  CURRENT_TIMESTAMP);
            NEW.finished_at := COALESCE(NEW.finished_at, CURRENT_TIMESTAMP);
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_backtest_rules
    BEFORE INSERT OR UPDATE ON backtest
    FOR EACH ROW EXECUTE FUNCTION enforce_backtest_rules();


-- ---------------------------------------------------------------------
-- 4.4 Rule enforcement: strategy versions are immutable
--     (a backtest must always be reproducible from the exact logic it used)
-- ---------------------------------------------------------------------
CREATE FUNCTION block_strategy_version_change() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'Strategy versions are immutable: create a new version instead (%)', TG_OP
          USING ERRCODE = 'BT006';
END;
$$;

CREATE TRIGGER trg_strategy_version_immutable
    BEFORE UPDATE OR DELETE ON strategy_version
    FOR EACH ROW EXECUTE FUNCTION block_strategy_version_change();


-- ---------------------------------------------------------------------
-- 4.5 Rule enforcement + derived value: simulated trades
--     BEFORE INSERT: the order must be PENDING, fully filled, executed on the next
--                    trading date after its signal (NEXT_DAY_OPEN), inside the
--                    backtest period, at a price within that day's low-high range.
--     AFTER  INSERT: the order is marked FILLED automatically.
-- ---------------------------------------------------------------------
CREATE FUNCTION validate_simulated_trade() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_order    simulated_order%ROWTYPE;
    v_signal   trading_signal%ROWTYPE;
    v_backtest backtest%ROWTYPE;
    v_exec     DATE;
    v_expected DATE;
    v_day      market_data%ROWTYPE;
    v_held     BIGINT;
BEGIN
    SELECT * INTO v_order FROM simulated_order WHERE order_id = NEW.order_id FOR UPDATE;
    IF v_order.order_status IS DISTINCT FROM 'PENDING' THEN
        RAISE EXCEPTION 'Order % is not PENDING (status: %)', NEW.order_id, COALESCE(v_order.order_status, 'missing')
              USING ERRCODE = 'BT005';
    END IF;
    IF NEW.executed_quantity <> v_order.quantity THEN
        RAISE EXCEPTION 'Market orders must be filled completely (% of %)', NEW.executed_quantity, v_order.quantity
              USING ERRCODE = 'BT005';
    END IF;

    SELECT * INTO v_signal   FROM trading_signal WHERE signal_id   = v_order.signal_id;
    SELECT * INTO v_backtest FROM backtest       WHERE backtest_id = v_signal.backtest_id;
    IF v_backtest.execution_status <> 'RUNNING' THEN
        RAISE EXCEPTION 'Trades can only be recorded while backtest % is RUNNING (status: %)',
              v_backtest.backtest_id, v_backtest.execution_status USING ERRCODE = 'BT011';
    END IF;

    v_exec     := (NEW.execution_time AT TIME ZONE 'Asia/Karachi')::DATE;
    v_expected := next_trading_date(v_signal.listing_id, v_signal.signal_time);
    IF v_expected IS NULL OR v_exec <> v_expected THEN
        RAISE EXCEPTION 'Execution date % must be the next trading date after the signal (%)', v_exec, v_expected
              USING ERRCODE = 'BT005';
    END IF;
    IF v_exec > v_backtest.end_date THEN
        RAISE EXCEPTION 'Execution date % is after the backtest end date %', v_exec, v_backtest.end_date
              USING ERRCODE = 'BT005';
    END IF;

    SELECT * INTO v_day FROM market_data WHERE listing_id = v_signal.listing_id AND trading_date = v_exec;
    IF NEW.execution_price < v_day.low_price OR NEW.execution_price > v_day.high_price THEN
        RAISE EXCEPTION 'Execution price % is outside the day range % - %', NEW.execution_price, v_day.low_price, v_day.high_price
              USING ERRCODE = 'BT005';
    END IF;

    -- No short selling: a SELL cannot exceed the shares currently held in this stock
    IF v_order.order_side = 'SELL' THEN
        SELECT COALESCE(SUM(CASE WHEN o.order_side = 'BUY' THEN t.executed_quantity
                                 ELSE -t.executed_quantity END), 0)
          INTO v_held
        FROM simulated_trade t
        JOIN simulated_order o  ON o.order_id  = t.order_id
        JOIN trading_signal  s  ON s.signal_id = o.signal_id
        WHERE s.backtest_id = v_signal.backtest_id AND s.listing_id = v_signal.listing_id;
        IF NEW.executed_quantity > v_held THEN
            RAISE EXCEPTION 'Cannot sell % shares: only % held (short selling is not allowed)', NEW.executed_quantity, v_held
                  USING ERRCODE = 'BT005';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

CREATE FUNCTION mark_order_filled() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
    UPDATE simulated_order SET order_status = 'FILLED' WHERE order_id = NEW.order_id;
    RETURN NULL;
END;
$$;

CREATE TRIGGER trg_trade_validate
    BEFORE INSERT ON simulated_trade
    FOR EACH ROW EXECUTE FUNCTION validate_simulated_trade();

CREATE TRIGGER trg_trade_fill_order
    AFTER INSERT ON simulated_trade
    FOR EACH ROW EXECUTE FUNCTION mark_order_filled();


-- ---------------------------------------------------------------------
-- 4.6 Rule enforcement: market data may only change through correct_market_data()
-- ---------------------------------------------------------------------
CREATE FUNCTION guard_market_data_update() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF COALESCE(current_setting('app.market_data_correction', TRUE), 'off') <> 'on' THEN
        RAISE EXCEPTION 'Market data cannot be edited directly: use CALL correct_market_data(...)'
              USING ERRCODE = 'BT008';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_market_data_guard
    BEFORE UPDATE ON market_data
    FOR EACH ROW
    WHEN (OLD.open_price  IS DISTINCT FROM NEW.open_price
       OR OLD.high_price  IS DISTINCT FROM NEW.high_price
       OR OLD.low_price   IS DISTINCT FROM NEW.low_price
       OR OLD.close_price IS DISTINCT FROM NEW.close_price
       OR OLD.volume      IS DISTINCT FROM NEW.volume)
    EXECUTE FUNCTION guard_market_data_update();


-- ---------------------------------------------------------------------
-- 4.7 Rule enforcement: the audit log is append-only
-- ---------------------------------------------------------------------
CREATE FUNCTION block_audit_log_change() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'audit_log is append-only (% not allowed)', TG_OP USING ERRCODE = 'BT007';
END;
$$;

CREATE TRIGGER trg_audit_log_append_only
    BEFORE UPDATE OR DELETE ON audit_log
    FOR EACH ROW EXECUTE FUNCTION block_audit_log_change();

CREATE TRIGGER trg_audit_log_no_truncate
    BEFORE TRUNCATE ON audit_log
    FOR EACH STATEMENT EXECUTE FUNCTION block_audit_log_change();


-- =====================================================================
-- 4.8 MORE BUSINESS RULES (enforced inside the database)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 4.8.1 Simulation results are written only while the backtest is RUNNING
--       and can never be changed afterwards (results are a historical record).
--       The backtest_id column is the same on all of these tables.
-- ---------------------------------------------------------------------
CREATE FUNCTION require_running_backtest() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_status TEXT;
BEGIN
    SELECT execution_status INTO v_status FROM backtest WHERE backtest_id = NEW.backtest_id;
    IF v_status IS DISTINCT FROM 'RUNNING' THEN
        RAISE EXCEPTION 'Results can only be written while backtest % is RUNNING (status: %)',
              NEW.backtest_id, COALESCE(v_status, 'missing') USING ERRCODE = 'BT011';
    END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION block_result_change() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'Simulation results are immutable (% on %)', TG_OP, TG_TABLE_NAME USING ERRCODE = 'BT019';
END;
$$;

CREATE TRIGGER trg_signal_running      BEFORE INSERT ON trading_signal    FOR EACH ROW EXECUTE FUNCTION require_running_backtest();
CREATE TRIGGER trg_position_running    BEFORE INSERT ON position          FOR EACH ROW EXECUTE FUNCTION require_running_backtest();
CREATE TRIGGER trg_portfolio_running   BEFORE INSERT ON portfolio_record  FOR EACH ROW EXECUTE FUNCTION require_running_backtest();
CREATE TRIGGER trg_metric_running      BEFORE INSERT ON performance_metric FOR EACH ROW EXECUTE FUNCTION require_running_backtest();
CREATE TRIGGER trg_breach_running      BEFORE INSERT ON risk_breach       FOR EACH ROW EXECUTE FUNCTION require_running_backtest();

CREATE TRIGGER trg_signal_immutable    BEFORE UPDATE OR DELETE ON trading_signal     FOR EACH ROW EXECUTE FUNCTION block_result_change();
CREATE TRIGGER trg_trade_immutable     BEFORE UPDATE OR DELETE ON simulated_trade    FOR EACH ROW EXECUTE FUNCTION block_result_change();
CREATE TRIGGER trg_position_immutable  BEFORE UPDATE OR DELETE ON position           FOR EACH ROW EXECUTE FUNCTION block_result_change();
CREATE TRIGGER trg_portfolio_immutable BEFORE UPDATE OR DELETE ON portfolio_record   FOR EACH ROW EXECUTE FUNCTION block_result_change();
CREATE TRIGGER trg_metric_immutable    BEFORE UPDATE OR DELETE ON performance_metric FOR EACH ROW EXECUTE FUNCTION block_result_change();


-- ---------------------------------------------------------------------
-- 4.8.2 Signals: inside the backtest period and on a trading day
-- ---------------------------------------------------------------------
CREATE FUNCTION validate_signal() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_bt backtest%ROWTYPE;
BEGIN
    SELECT * INTO v_bt FROM backtest WHERE backtest_id = NEW.backtest_id;
    IF NEW.signal_time < v_bt.start_date OR NEW.signal_time > v_bt.end_date THEN
        RAISE EXCEPTION 'Signal date % is outside the backtest period % to %', NEW.signal_time, v_bt.start_date, v_bt.end_date
              USING ERRCODE = 'BT018';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM market_data WHERE listing_id = NEW.listing_id AND trading_date = NEW.signal_time) THEN
        RAISE EXCEPTION 'Signal date % is not a trading day for listing %', NEW.signal_time, NEW.listing_id
              USING ERRCODE = 'BT018';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_signal_validate
    BEFORE INSERT ON trading_signal
    FOR EACH ROW EXECUTE FUNCTION validate_signal();


-- ---------------------------------------------------------------------
-- 4.8.3 Orders: start PENDING while the backtest runs; status follows the trades
--       PENDING -> FILLED only by a trade (trigger above), PENDING -> REJECTED/CANCELLED
--       only while no trade exists; nothing else about an order may change.
-- ---------------------------------------------------------------------
CREATE FUNCTION enforce_order_rules() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_status TEXT;
BEGIN
    IF TG_OP = 'INSERT' THEN
        SELECT b.execution_status INTO v_status
        FROM trading_signal s JOIN backtest b USING (backtest_id)
        WHERE s.signal_id = NEW.signal_id;
        IF v_status IS DISTINCT FROM 'RUNNING' THEN
            RAISE EXCEPTION 'Orders can only be created while the backtest is RUNNING (status: %)', COALESCE(v_status, 'missing')
                  USING ERRCODE = 'BT011';
        END IF;
        IF NEW.order_status <> 'PENDING' THEN
            RAISE EXCEPTION 'A new order must be PENDING (not %)', NEW.order_status USING ERRCODE = 'BT012';
        END IF;
        RETURN NEW;
    END IF;

    -- UPDATE
    IF (NEW.signal_id, NEW.order_type, NEW.order_side, NEW.quantity, NEW.created_at)
       IS DISTINCT FROM (OLD.signal_id, OLD.order_type, OLD.order_side, OLD.quantity, OLD.created_at) THEN
        RAISE EXCEPTION 'Only the status of an order can change' USING ERRCODE = 'BT020';
    END IF;
    IF NEW.order_status = OLD.order_status THEN
        RETURN NEW;
    END IF;
    IF OLD.order_status <> 'PENDING' THEN
        RAISE EXCEPTION 'Order % is % and its status is final', OLD.order_id, OLD.order_status USING ERRCODE = 'BT020';
    END IF;
    IF NEW.order_status = 'FILLED' AND NOT EXISTS (SELECT 1 FROM simulated_trade WHERE order_id = NEW.order_id) THEN
        RAISE EXCEPTION 'Order % cannot be FILLED without a trade', NEW.order_id USING ERRCODE = 'BT020';
    END IF;
    IF NEW.order_status IN ('REJECTED', 'CANCELLED') AND EXISTS (SELECT 1 FROM simulated_trade WHERE order_id = NEW.order_id) THEN
        RAISE EXCEPTION 'Order % already has a trade and cannot be %', NEW.order_id, NEW.order_status USING ERRCODE = 'BT020';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_order_rules
    BEFORE INSERT OR UPDATE ON simulated_order
    FOR EACH ROW EXECUTE FUNCTION enforce_order_rules();

CREATE TRIGGER trg_order_no_delete
    BEFORE DELETE ON simulated_order
    FOR EACH ROW EXECUTE FUNCTION block_result_change();


-- ---------------------------------------------------------------------
-- 4.8.4 A backtest is only valid with its configuration and at least one stock.
--       Checked at COMMIT (deferred), so the rows may be inserted in any order
--       inside one transaction.
-- ---------------------------------------------------------------------
CREATE FUNCTION check_backtest_complete() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM backtest_configuration WHERE backtest_id = NEW.backtest_id) THEN
        RAISE EXCEPTION 'Backtest % has no configuration', NEW.backtest_id USING ERRCODE = 'BT013';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM backtest_stock WHERE backtest_id = NEW.backtest_id) THEN
        RAISE EXCEPTION 'Backtest % has no selected stock', NEW.backtest_id USING ERRCODE = 'BT013';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER trg_backtest_complete
    AFTER INSERT ON backtest
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION check_backtest_complete();


-- ---------------------------------------------------------------------
-- 4.8.5 User roles change only through set_user_role()
--       (an ADMIN changes ANOTHER user's role; nobody can promote themselves,
--        and at least one administrator always remains)
-- ---------------------------------------------------------------------
CREATE FUNCTION guard_user_role_change() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF COALESCE(current_setting('app.role_change', TRUE), 'off') <> 'on' THEN
        RAISE EXCEPTION 'A user role cannot be edited directly: use CALL set_user_role(...)'
              USING ERRCODE = 'BT014';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_user_role_guard
    BEFORE UPDATE OF role ON app_user
    FOR EACH ROW WHEN (OLD.role IS DISTINCT FROM NEW.role)
    EXECUTE FUNCTION guard_user_role_change();

CREATE PROCEDURE set_user_role(p_actor_user_id BIGINT, p_target_user_id BIGINT, p_new_role TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_actor app_user%ROWTYPE;
    v_rows  INTEGER;
BEGIN
    SELECT * INTO v_actor FROM app_user WHERE user_id = p_actor_user_id;
    IF NOT FOUND OR v_actor.role <> 'ADMIN' OR v_actor.account_status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'Only an ACTIVE administrator may change roles' USING ERRCODE = 'BT015';
    END IF;
    IF p_actor_user_id = p_target_user_id THEN
        RAISE EXCEPTION 'Nobody may change their own role' USING ERRCODE = 'BT015';
    END IF;
    IF p_new_role NOT IN ('ADMIN', 'USER') THEN
        RAISE EXCEPTION 'Unknown role %', p_new_role USING ERRCODE = 'BT015';
    END IF;

    PERFORM set_config('app.role_change', 'on', TRUE);
    UPDATE app_user SET role = p_new_role WHERE user_id = p_target_user_id;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    PERFORM set_config('app.role_change', 'off', TRUE);

    IF v_rows = 0 THEN
        RAISE EXCEPTION 'User % does not exist', p_target_user_id USING ERRCODE = 'BT015';
    END IF;
END;
$$;

COMMENT ON PROCEDURE set_user_role(BIGINT, BIGINT, TEXT) IS
    'ADMIN-only role change of another user; the guard trigger blocks every other way to change app_user.role.';


-- ---------------------------------------------------------------------
-- 4.8.6 Only an ACTIVE administrator can run imports and market-data corrections
-- ---------------------------------------------------------------------
CREATE FUNCTION require_admin_actor() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v app_user%ROWTYPE;
BEGIN
    SELECT * INTO v FROM app_user WHERE user_id = NEW.admin_user_id;
    IF NOT FOUND OR v.role <> 'ADMIN' OR v.account_status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'User % is not an ACTIVE administrator', NEW.admin_user_id USING ERRCODE = 'BT015';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_import_admin
    BEFORE INSERT ON data_import
    FOR EACH ROW EXECUTE FUNCTION require_admin_actor();

CREATE TRIGGER trg_correction_admin
    BEFORE INSERT ON market_data_correction
    FOR EACH ROW EXECUTE FUNCTION require_admin_actor();


-- ---------------------------------------------------------------------
-- 4.8.7 Risk breaches: must exceed the limit; a stock is named exactly for
--       position-allocation limits; once resolved nothing about it changes
-- ---------------------------------------------------------------------
CREATE FUNCTION validate_risk_breach() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_limit risk_limit%ROWTYPE;
BEGIN
    IF TG_OP = 'INSERT' THEN
        SELECT * INTO v_limit FROM risk_limit WHERE risk_limit_id = NEW.risk_limit_id;
        IF NEW.observed_value <= v_limit.threshold_value THEN
            RAISE EXCEPTION 'Observed value % does not exceed the limit %', NEW.observed_value, v_limit.threshold_value
                  USING ERRCODE = 'BT016';
        END IF;
        IF (v_limit.limit_type = 'MAX_POSITION_ALLOCATION') <> (NEW.listing_id IS NOT NULL) THEN
            RAISE EXCEPTION '% breaches % a stock', v_limit.limit_type,
                  CASE WHEN v_limit.limit_type = 'MAX_POSITION_ALLOCATION' THEN 'must name' ELSE 'must not name' END
                  USING ERRCODE = 'BT016';
        END IF;
        RETURN NEW;
    END IF;
    -- UPDATE: only an open breach can be resolved
    IF (NEW.risk_limit_id, NEW.backtest_id, NEW.listing_id, NEW.observed_value, NEW.breach_time)
       IS DISTINCT FROM (OLD.risk_limit_id, OLD.backtest_id, OLD.listing_id, OLD.observed_value, OLD.breach_time)
       OR (OLD.resolved_at IS NOT NULL AND NEW.resolved_at IS DISTINCT FROM OLD.resolved_at) THEN
        RAISE EXCEPTION 'Only the resolution of an open breach can change' USING ERRCODE = 'BT016';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_breach_validate
    BEFORE INSERT OR UPDATE ON risk_breach
    FOR EACH ROW EXECUTE FUNCTION validate_risk_breach();


-- ---------------------------------------------------------------------
-- 4.8.8 Strategy parameters are part of a version: they can be added only
--       while no backtest uses the version, and never changed or removed.
-- ---------------------------------------------------------------------
CREATE FUNCTION guard_strategy_parameter() RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'Strategy parameters are immutable (%): create a new version instead', TG_OP
              USING ERRCODE = 'BT006';
    END IF;
    IF EXISTS (SELECT 1 FROM backtest WHERE version_id = NEW.version_id) THEN
        RAISE EXCEPTION 'Version % is already used by a backtest: its parameters are frozen', NEW.version_id
              USING ERRCODE = 'BT017';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_parameter_guard
    BEFORE INSERT OR UPDATE OR DELETE ON strategy_parameter
    FOR EACH ROW EXECUTE FUNCTION guard_strategy_parameter();




-- =====================================================================
-- 4.9 BACKTEST ENGINE
--     run_backtest()       : authorises, runs the simulation, marks COMPLETED or FAILED
--     simulate_backtest()  : the simulation itself (signals, orders, trades, daily
--                            snapshots, risk breaches, performance metrics)
--     Execution model NEXT_DAY_OPEN: a signal is produced from a day's close and its
--     order is filled at the next trading day's open (plus slippage), whole shares only.
--     The stock selection gets equal capital shares; the strategy holds one position
--     per stock (long only, no short selling).
--     Error codes: BT501 unknown backtest, BT502 not owner/admin, BT503 not PENDING,
--                  BT504 bad strategy parameters, BT505 not enough price history.
-- =====================================================================

CREATE FUNCTION simulate_backtest(p_backtest_id BIGINT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_bt        backtest%ROWTYPE;
    v_cfg       backtest_configuration%ROWTYPE;
    v_type      TEXT;
    v_p         JSONB;
    v_need      INTEGER;
    v_short     INTEGER;
    v_long      INTEGER;
    v_n_stocks  INTEGER;
    v_budget    NUMERIC;
    v_day       DATE;
    v_ts        TIMESTAMPTZ;
    r           RECORD;
    v_row       RECORD;
    v_price     NUMERIC;
    v_cost      NUMERIC;
    v_qty       BIGINT;
    v_signal_id BIGINT;
    v_cash      NUMERIC;
    v_invested  NUMERIC;
    v_equity    NUMERIC;
    v_prev_eq   NUMERIC;
    v_peak      NUMERIC;
    v_dd        NUMERIC;
    v_loss      NUMERIC;
    v_alloc     NUMERIC;
    v_lim_id    BIGINT;
    v_lim_thr   NUMERIC;
    v_open_id   BIGINT;
    v_sql       TEXT;
BEGIN
    SELECT * INTO v_bt  FROM backtest               WHERE backtest_id = p_backtest_id;
    SELECT * INTO v_cfg FROM backtest_configuration WHERE backtest_id = p_backtest_id;
    SELECT strategy_type INTO v_type FROM trading_strategy WHERE strategy_id = v_bt.strategy_id;
    SELECT jsonb_object_agg(parameter_name, parameter_value) INTO v_p
    FROM strategy_parameter WHERE version_id = v_bt.version_id;

    -- ---- 1. price series with the strategy's signal for every day ----------------
    DROP TABLE IF EXISTS pg_temp.bt_series;
    DROP TABLE IF EXISTS pg_temp.bt_state;

    IF v_type = 'MA_CROSSOVER' THEN
        v_short := (v_p ->> 'short_window')::NUMERIC::INTEGER;  v_long := (v_p ->> 'long_window')::NUMERIC::INTEGER;
        IF v_short IS NULL OR v_long IS NULL OR v_short < 2 OR v_long <= v_short THEN
            RAISE EXCEPTION 'MA_CROSSOVER needs short_window >= 2 and long_window > short_window' USING ERRCODE = 'BT504';
        END IF;
        v_need := v_long;
        v_sql := format($f$
            CREATE TEMP TABLE bt_series ON COMMIT DROP AS
            WITH base AS (
                SELECT m.listing_id, m.trading_date AS dt, m.open_price AS o, m.high_price AS h, m.low_price AS l,
                       m.close_price AS c, m.volume AS v
                FROM market_data m
                JOIN backtest_stock bs ON bs.listing_id = m.listing_id AND bs.backtest_id = %1$s
                WHERE m.trading_date <= %2$L),
            ind AS (
                SELECT *, AVG(c) OVER ws AS ma_s, AVG(c) OVER wl AS ma_l, COUNT(*) OVER wl AS n_l
                FROM base
                WINDOW ws AS (PARTITION BY listing_id ORDER BY dt ROWS BETWEEN %3$s PRECEDING AND CURRENT ROW),
                       wl AS (PARTITION BY listing_id ORDER BY dt ROWS BETWEEN %4$s PRECEDING AND CURRENT ROW)),
            x AS (
                SELECT *, LAG(ma_s) OVER w AS pms, LAG(ma_l) OVER w AS pml
                FROM ind WINDOW w AS (PARTITION BY listing_id ORDER BY dt))
            SELECT listing_id, dt, o, h, l, c, v,
                   CASE WHEN n_l = %5$s AND pms <= pml AND ma_s > ma_l THEN 1
                        WHEN n_l = %5$s AND pms >= pml AND ma_s < ma_l THEN -1 ELSE 0 END AS sig,
                   format('MA(%%s)=%%s vs MA(%%s)=%%s', %6$s, ROUND(ma_s, 2), %5$s, ROUND(ma_l, 2)) AS detail
            FROM x$f$, p_backtest_id, v_bt.end_date, v_short - 1, v_long - 1, v_long, v_short);
    ELSIF v_type = 'RSI_REVERSAL' THEN
        v_short := (v_p ->> 'rsi_period')::NUMERIC::INTEGER;
        IF v_short IS NULL OR v_short < 2 OR (v_p ->> 'oversold') IS NULL OR (v_p ->> 'overbought') IS NULL THEN
            RAISE EXCEPTION 'RSI_REVERSAL needs rsi_period, oversold and overbought' USING ERRCODE = 'BT504';
        END IF;
        v_need := v_short + 1;
        v_sql := format($f$
            CREATE TEMP TABLE bt_series ON COMMIT DROP AS
            WITH base AS (
                SELECT m.listing_id, m.trading_date AS dt, m.open_price AS o, m.high_price AS h, m.low_price AS l,
                       m.close_price AS c, m.volume AS v,
                       m.close_price - LAG(m.close_price) OVER (PARTITION BY m.listing_id ORDER BY m.trading_date) AS dc
                FROM market_data m
                JOIN backtest_stock bs ON bs.listing_id = m.listing_id AND bs.backtest_id = %1$s
                WHERE m.trading_date <= %2$L),
            ind AS (
                SELECT *, AVG(GREATEST(dc, 0)) OVER w AS ag, AVG(GREATEST(-dc, 0)) OVER w AS al, COUNT(dc) OVER w AS n
                FROM base WINDOW w AS (PARTITION BY listing_id ORDER BY dt ROWS BETWEEN %3$s PRECEDING AND CURRENT ROW)),
            x AS (SELECT *, CASE WHEN al = 0 THEN 100 ELSE 100 - 100 / (1 + ag / al) END AS rsi FROM ind)
            SELECT listing_id, dt, o, h, l, c, v,
                   CASE WHEN n = %4$s AND rsi < %5$s THEN 1 WHEN n = %4$s AND rsi > %6$s THEN -1 ELSE 0 END AS sig,
                   format('RSI(%%s)=%%s', %4$s, ROUND(rsi, 1)) AS detail
            FROM x$f$, p_backtest_id, v_bt.end_date, v_short - 1, v_short, (v_p ->> 'oversold')::NUMERIC, (v_p ->> 'overbought')::NUMERIC);
    ELSIF v_type = 'MEAN_REVERSION' THEN
        v_short := (v_p ->> 'lookback_period')::NUMERIC::INTEGER;
        IF v_short IS NULL OR v_short < 3 OR (v_p ->> 'deviation_threshold') IS NULL THEN
            RAISE EXCEPTION 'MEAN_REVERSION needs lookback_period >= 3 and deviation_threshold' USING ERRCODE = 'BT504';
        END IF;
        v_need := v_short;
        v_sql := format($f$
            CREATE TEMP TABLE bt_series ON COMMIT DROP AS
            WITH base AS (
                SELECT m.listing_id, m.trading_date AS dt, m.open_price AS o, m.high_price AS h, m.low_price AS l,
                       m.close_price AS c, m.volume AS v
                FROM market_data m
                JOIN backtest_stock bs ON bs.listing_id = m.listing_id AND bs.backtest_id = %1$s
                WHERE m.trading_date <= %2$L),
            ind AS (
                SELECT *, AVG(c) OVER w AS mu, STDDEV_SAMP(c) OVER w AS sd, COUNT(*) OVER w AS n
                FROM base WINDOW w AS (PARTITION BY listing_id ORDER BY dt ROWS BETWEEN %3$s PRECEDING AND CURRENT ROW)),
            x AS (SELECT *, (c - mu) / NULLIF(sd, 0) AS z FROM ind)
            SELECT listing_id, dt, o, h, l, c, v,
                   CASE WHEN n = %4$s AND z < -%5$s THEN 1 WHEN n = %4$s AND z >= 0 THEN -1 ELSE 0 END AS sig,
                   format('z-score=%%s over %%s days', ROUND(z, 2), %4$s) AS detail
            FROM x$f$, p_backtest_id, v_bt.end_date, v_short - 1, v_short, (v_p ->> 'deviation_threshold')::NUMERIC);
    ELSIF v_type = 'MOMENTUM_BREAKOUT' THEN
        v_short := (v_p ->> 'lookback_period')::NUMERIC::INTEGER;
        IF v_short IS NULL OR v_short < 3 OR (v_p ->> 'volume_multiplier') IS NULL THEN
            RAISE EXCEPTION 'MOMENTUM_BREAKOUT needs lookback_period >= 3 and volume_multiplier' USING ERRCODE = 'BT504';
        END IF;
        v_need := v_short + 1;
        v_sql := format($f$
            CREATE TEMP TABLE bt_series ON COMMIT DROP AS
            WITH base AS (
                SELECT m.listing_id, m.trading_date AS dt, m.open_price AS o, m.high_price AS h, m.low_price AS l,
                       m.close_price AS c, m.volume AS v
                FROM market_data m
                JOIN backtest_stock bs ON bs.listing_id = m.listing_id AND bs.backtest_id = %1$s
                WHERE m.trading_date <= %2$L),
            ind AS (
                SELECT *, MAX(h) OVER w AS hh, MIN(l) OVER w AS ll, AVG(v) OVER w AS av, COUNT(*) OVER w AS n
                FROM base WINDOW w AS (PARTITION BY listing_id ORDER BY dt ROWS BETWEEN %3$s PRECEDING AND 1 PRECEDING))
            SELECT listing_id, dt, o, h, l, c, v,
                   CASE WHEN n = %3$s AND c > hh AND v > %4$s * av THEN 1
                        WHEN n = %3$s AND c < ll THEN -1 ELSE 0 END AS sig,
                   format('close %%s vs %%s-day high %%s / low %%s', c, %3$s, hh, ll) AS detail
            FROM ind$f$, p_backtest_id, v_bt.end_date, v_short, (v_p ->> 'volume_multiplier')::NUMERIC);
    ELSIF v_type = 'TREND_FOLLOWING' THEN
        v_long  := (v_p ->> 'trend_period')::NUMERIC::INTEGER;  v_short := (v_p ->> 'exit_period')::NUMERIC::INTEGER;
        IF v_long IS NULL OR v_short IS NULL OR v_short < 2 OR v_long <= v_short THEN
            RAISE EXCEPTION 'TREND_FOLLOWING needs exit_period >= 2 and trend_period > exit_period' USING ERRCODE = 'BT504';
        END IF;
        v_need := v_long + 1;
        v_sql := format($f$
            CREATE TEMP TABLE bt_series ON COMMIT DROP AS
            WITH base AS (
                SELECT m.listing_id, m.trading_date AS dt, m.open_price AS o, m.high_price AS h, m.low_price AS l,
                       m.close_price AS c, m.volume AS v
                FROM market_data m
                JOIN backtest_stock bs ON bs.listing_id = m.listing_id AND bs.backtest_id = %1$s
                WHERE m.trading_date <= %2$L),
            ind AS (
                SELECT *, AVG(c) OVER wt AS ma_t, AVG(c) OVER we AS ma_e, COUNT(*) OVER wt AS n_t
                FROM base
                WINDOW wt AS (PARTITION BY listing_id ORDER BY dt ROWS BETWEEN %3$s PRECEDING AND CURRENT ROW),
                       we AS (PARTITION BY listing_id ORDER BY dt ROWS BETWEEN %4$s PRECEDING AND CURRENT ROW)),
            x AS (SELECT *, LAG(c) OVER w AS pc, LAG(ma_t) OVER w AS pma FROM ind WINDOW w AS (PARTITION BY listing_id ORDER BY dt))
            SELECT listing_id, dt, o, h, l, c, v,
                   CASE WHEN n_t = %5$s AND pc <= pma AND c > ma_t THEN 1
                        WHEN n_t = %5$s AND c < ma_e THEN -1 ELSE 0 END AS sig,
                   format('close %%s vs trend(%%s)=%%s exit(%%s)=%%s', c, %5$s, ROUND(ma_t, 2), %6$s, ROUND(ma_e, 2)) AS detail
            FROM x$f$, p_backtest_id, v_bt.end_date, v_long - 1, v_short - 1, v_long, v_short);
    ELSE
        RAISE EXCEPTION 'Unknown strategy type %', v_type USING ERRCODE = 'BT504';
    END IF;

    -- enough history before the first day? (indicators need a full window)
    SELECT MIN(cnt) INTO v_row FROM (
        SELECT COUNT(*) AS cnt FROM market_data m
        JOIN backtest_stock bs ON bs.listing_id = m.listing_id AND bs.backtest_id = p_backtest_id
        WHERE m.trading_date < v_bt.start_date GROUP BY m.listing_id) h;
    IF COALESCE((SELECT MIN(cnt) FROM (
            SELECT COUNT(*) AS cnt FROM backtest_stock bs
            LEFT JOIN market_data m ON m.listing_id = bs.listing_id AND m.trading_date < v_bt.start_date
            WHERE bs.backtest_id = p_backtest_id GROUP BY bs.listing_id) h), 0) < v_need THEN
        RAISE EXCEPTION 'Not enough price history before % for the % strategy (needs % trading days per stock)',
              v_bt.start_date, v_type, v_need USING ERRCODE = 'BT505';
    END IF;

    EXECUTE v_sql;

    -- ---- 2. per-stock state: each stock gets an equal share of the capital ---------
    SELECT COUNT(*) INTO v_n_stocks FROM backtest_stock WHERE backtest_id = p_backtest_id;
    v_budget := ROUND(v_bt.initial_capital / v_n_stocks, 4);
    CREATE TEMP TABLE bt_state ON COMMIT DROP AS
    SELECT listing_id,
           0::BIGINT AS shares, v_budget AS cash, 0::NUMERIC AS gross, 0::NUMERIC AS basis,
           0::NUMERIC AS last_close, 0 AS closed, 0 AS wins
    FROM backtest_stock WHERE backtest_id = p_backtest_id;

    v_prev_eq := v_bt.initial_capital;
    v_peak    := v_bt.initial_capital;

    -- ---- 3. day by day -------------------------------------------------------------
    FOR v_day IN SELECT DISTINCT dt FROM bt_series
                 WHERE dt BETWEEN v_bt.start_date AND v_bt.end_date ORDER BY dt LOOP
        v_ts := (v_day + TIME '16:00') AT TIME ZONE 'Asia/Karachi';

        UPDATE bt_state s SET last_close = d.c FROM bt_series d
        WHERE d.listing_id = s.listing_id AND d.dt = v_day;

        -- 3a. fill yesterday's orders at today's open
        FOR r IN SELECT o.order_id, o.order_side, o.quantity, s.listing_id
                 FROM simulated_order o JOIN trading_signal s USING (signal_id)
                 WHERE s.backtest_id = p_backtest_id AND o.order_status = 'PENDING'
                 ORDER BY o.order_id LOOP
            SELECT * INTO v_row FROM bt_series WHERE listing_id = r.listing_id AND dt = v_day;
            CONTINUE WHEN NOT FOUND;
            IF r.order_side = 'BUY' THEN
                v_price := LEAST(v_row.h, ROUND(v_row.o * (1 + v_cfg.slippage_rate), 4));
            ELSE
                v_price := GREATEST(v_row.l, ROUND(v_row.o * (1 - v_cfg.slippage_rate), 4));
            END IF;
            v_cost := ROUND(r.quantity * v_price * v_cfg.transaction_cost_rate, 4);

            IF r.order_side = 'BUY' AND r.quantity * v_price + v_cost > (SELECT cash FROM bt_state WHERE listing_id = r.listing_id) THEN
                UPDATE simulated_order SET order_status = 'REJECTED' WHERE order_id = r.order_id;   -- not enough cash
                CONTINUE;
            END IF;

            INSERT INTO simulated_trade (order_id, executed_quantity, execution_price, execution_time, transaction_cost)
            VALUES (r.order_id, r.quantity, v_price, (v_day + TIME '09:45') AT TIME ZONE 'Asia/Karachi', v_cost);

            IF r.order_side = 'BUY' THEN
                UPDATE bt_state SET shares = shares + r.quantity,
                       cash  = cash - (r.quantity * v_price + v_cost),
                       gross = gross + r.quantity * v_price,
                       basis = basis + r.quantity * v_price + v_cost
                WHERE listing_id = r.listing_id;
            ELSE
                UPDATE bt_state SET cash = cash + (r.quantity * v_price - v_cost),
                       closed = closed + 1,
                       wins   = wins + CASE WHEN r.quantity * v_price - v_cost > basis THEN 1 ELSE 0 END,
                       shares = 0, gross = 0, basis = 0
                WHERE listing_id = r.listing_id;
            END IF;
        END LOOP;

        -- 3b. daily snapshot: cash, holdings, total value at the close
        SELECT SUM(cash), SUM(shares * last_close) INTO v_cash, v_invested FROM bt_state;
        v_equity := v_cash + v_invested;
        INSERT INTO portfolio_record (backtest_id, cash_balance, invested_value, recorded_at)
        VALUES (p_backtest_id, ROUND(v_cash, 4), ROUND(v_invested, 4), v_ts);
        INSERT INTO position (backtest_id, listing_id, quantity, average_price, market_price, recorded_at)
        SELECT p_backtest_id, listing_id, shares, ROUND(gross / shares, 4), last_close, v_ts
        FROM bt_state WHERE shares > 0;

        -- 3c. risk limits (portfolio drawdown, one-day loss, size of one position)
        v_peak := GREATEST(v_peak, v_equity);
        v_dd   := ROUND(1 - v_equity / v_peak, 6);
        v_loss := ROUND(GREATEST(1 - v_equity / v_prev_eq, 0), 6);

        FOR r IN SELECT risk_limit_id, limit_type, threshold_value FROM risk_limit WHERE backtest_id = p_backtest_id LOOP
            IF r.limit_type IN ('MAX_DRAWDOWN', 'MAX_DAILY_LOSS') THEN
                v_alloc := CASE r.limit_type WHEN 'MAX_DRAWDOWN' THEN v_dd ELSE v_loss END;
                SELECT breach_id INTO v_open_id FROM risk_breach
                WHERE risk_limit_id = r.risk_limit_id AND resolved_at IS NULL;
                IF v_alloc > r.threshold_value AND v_open_id IS NULL THEN
                    INSERT INTO risk_breach (risk_limit_id, backtest_id, observed_value, breach_time, description)
                    VALUES (r.risk_limit_id, p_backtest_id, v_alloc, v_ts,
                            CASE r.limit_type WHEN 'MAX_DRAWDOWN' THEN 'Drawdown from the equity peak exceeded the limit'
                                              ELSE 'One-day loss exceeded the limit' END);
                ELSIF v_alloc <= r.threshold_value AND v_open_id IS NOT NULL THEN
                    UPDATE risk_breach SET resolved_at = v_ts WHERE breach_id = v_open_id;
                END IF;
            ELSE  -- MAX_POSITION_ALLOCATION: checked for every selected stock
                FOR v_row IN SELECT listing_id, shares * last_close AS val FROM bt_state LOOP
                    v_alloc := ROUND(v_row.val / v_equity, 6);
                    SELECT breach_id INTO v_open_id FROM risk_breach
                    WHERE risk_limit_id = r.risk_limit_id AND listing_id = v_row.listing_id AND resolved_at IS NULL;
                    IF v_alloc > r.threshold_value AND v_open_id IS NULL THEN
                        INSERT INTO risk_breach (risk_limit_id, backtest_id, listing_id, observed_value, breach_time, description)
                        VALUES (r.risk_limit_id, p_backtest_id, v_row.listing_id, v_alloc, v_ts,
                                'One stock grew beyond its allowed share of the portfolio');
                    ELSIF v_alloc <= r.threshold_value AND v_open_id IS NOT NULL THEN
                        UPDATE risk_breach SET resolved_at = v_ts WHERE breach_id = v_open_id;
                    END IF;
                END LOOP;
            END IF;
        END LOOP;
        v_prev_eq := v_equity;

        -- 3d. today's signals (not on the last day: the order would fill after the end)
        IF v_day < v_bt.end_date THEN
            FOR r IN SELECT d.listing_id, d.sig, d.detail, d.c, st.shares, st.cash
                     FROM bt_series d JOIN bt_state st USING (listing_id)
                     WHERE d.dt = v_day AND d.sig <> 0
                       AND NOT EXISTS (SELECT 1 FROM trading_signal s JOIN simulated_order o USING (signal_id)
                                       WHERE s.backtest_id = p_backtest_id AND s.listing_id = d.listing_id
                                         AND o.order_status = 'PENDING')
                     ORDER BY d.listing_id LOOP
                IF r.sig = 1 AND r.shares = 0 THEN
                    v_qty := FLOOR(r.cash / (r.c * (1 + v_cfg.transaction_cost_rate + v_cfg.slippage_rate + 0.02)));
                ELSIF r.sig = -1 AND r.shares > 0 THEN
                    v_qty := r.shares;
                ELSE
                    CONTINUE;
                END IF;
                CONTINUE WHEN v_qty < 1;
                INSERT INTO trading_signal (backtest_id, listing_id, signal_type, signal_time, signal_details)
                VALUES (p_backtest_id, r.listing_id, CASE WHEN r.sig = 1 THEN 'BUY' ELSE 'SELL' END, v_day, r.detail)
                RETURNING signal_id INTO v_signal_id;
                INSERT INTO simulated_order (signal_id, order_side, quantity)
                VALUES (v_signal_id, CASE WHEN r.sig = 1 THEN 'BUY' ELSE 'SELL' END, v_qty);
            END LOOP;
        END IF;
    END LOOP;

    -- anything still waiting could not be filled inside the period
    UPDATE simulated_order SET order_status = 'CANCELLED'
    WHERE order_status = 'PENDING'
      AND signal_id IN (SELECT signal_id FROM trading_signal WHERE backtest_id = p_backtest_id);

    -- ---- 4. performance metrics, derived from the stored daily snapshots ------------
    INSERT INTO performance_metric (backtest_id, listing_id, metric_name, metric_value)
    WITH eq AS (
        SELECT recorded_at, cash_balance + invested_value AS e,
               LAG(cash_balance + invested_value, 1, v_bt.initial_capital) OVER (ORDER BY recorded_at) AS prev_e,
               GREATEST(v_bt.initial_capital, MAX(cash_balance + invested_value) OVER (ORDER BY recorded_at)) AS peak
        FROM portfolio_record WHERE backtest_id = p_backtest_id),
    st AS (
        SELECT COUNT(*) AS n, (ARRAY_AGG(e ORDER BY recorded_at DESC))[1] AS last_e,
               AVG(e / prev_e - 1 - v_cfg.risk_free_rate_annual / 252) AS mean_x,
               STDDEV_SAMP(e / prev_e - 1) AS sd_r,
               MAX(1 - e / peak) AS max_dd
        FROM eq),
    trips AS (SELECT SUM(closed) AS closed, SUM(wins) AS wins FROM bt_state)
    SELECT p_backtest_id, NULL, m.name, ROUND(m.val, 8)
    FROM st, trips, LATERAL (VALUES
        ('TOTAL_RETURN',      st.last_e / v_bt.initial_capital - 1),
        ('ANNUALIZED_RETURN', POWER(st.last_e / v_bt.initial_capital, 252.0 / st.n) - 1),
        ('SHARPE_RATIO',      COALESCE(st.mean_x / NULLIF(st.sd_r, 0) * SQRT(252::NUMERIC), 0)),
        ('MAX_DRAWDOWN',      st.max_dd),
        ('TOTAL_PROFIT_LOSS', st.last_e - v_bt.initial_capital),
        ('WIN_RATE',          CASE WHEN trips.closed > 0 THEN trips.wins::NUMERIC / trips.closed END)
    ) AS m(name, val)
    WHERE m.val IS NOT NULL;

    INSERT INTO performance_metric (backtest_id, listing_id, metric_name, metric_value)
    SELECT p_backtest_id, s.listing_id, m.name, ROUND(m.val, 8)
    FROM bt_state s, LATERAL (VALUES
        ('TOTAL_RETURN',      (s.cash + s.shares * s.last_close) / v_budget - 1),
        ('TOTAL_PROFIT_LOSS', s.cash + s.shares * s.last_close - v_budget),
        ('WIN_RATE',          CASE WHEN s.closed > 0 THEN s.wins::NUMERIC / s.closed END)
    ) AS m(name, val)
    WHERE m.val IS NOT NULL;
END;
$$;

COMMENT ON FUNCTION simulate_backtest(BIGINT) IS
    'Internal engine step called by run_backtest(): simulates the strategy day by day and writes signals, orders, trades, daily snapshots, risk breaches and metrics.';


CREATE FUNCTION run_backtest(p_actor_user_id BIGINT, p_backtest_id BIGINT)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_actor app_user%ROWTYPE;
    v_bt    backtest%ROWTYPE;
BEGIN
    SELECT * INTO v_actor FROM app_user WHERE user_id = p_actor_user_id;
    IF NOT FOUND OR v_actor.account_status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'Actor % does not exist or is not ACTIVE', p_actor_user_id USING ERRCODE = 'BT201';
    END IF;
    SELECT * INTO v_bt FROM backtest WHERE backtest_id = p_backtest_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Backtest % does not exist', p_backtest_id USING ERRCODE = 'BT501';
    END IF;
    IF v_bt.user_id <> p_actor_user_id AND v_actor.role <> 'ADMIN' THEN
        RAISE EXCEPTION 'User % may not run backtest %', p_actor_user_id, p_backtest_id USING ERRCODE = 'BT502';
    END IF;
    IF v_bt.execution_status <> 'PENDING' THEN
        RAISE EXCEPTION 'Backtest % is % and cannot be started', p_backtest_id, v_bt.execution_status USING ERRCODE = 'BT503';
    END IF;

    UPDATE backtest SET execution_status = 'RUNNING' WHERE backtest_id = p_backtest_id;

    BEGIN
        -- Everything the simulation writes is undone if any step fails
        PERFORM simulate_backtest(p_backtest_id);
    EXCEPTION WHEN OTHERS THEN
        UPDATE backtest SET execution_status = 'FAILED', error_details = SQLERRM WHERE backtest_id = p_backtest_id;
        RETURN 'FAILED';
    END;

    UPDATE backtest SET execution_status = 'COMPLETED' WHERE backtest_id = p_backtest_id;
    RETURN 'COMPLETED';
END;
$$;

COMMENT ON FUNCTION run_backtest(BIGINT, BIGINT) IS
    'Runs a PENDING backtest (owner or ADMIN): PENDING -> RUNNING -> COMPLETED, or FAILED with the error text; a failed run leaves no partial results.';


-- ---------------------------------------------------------------------
-- 5. EXECUTE RIGHTS
-- Routines are SECURITY DEFINER, so they must not be callable by roles that
-- were never meant to use them (for example the read-only reporting role).
-- ---------------------------------------------------------------------
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC;
REVOKE EXECUTE ON ALL PROCEDURES IN SCHEMA public FROM PUBLIC;

COMMIT;
