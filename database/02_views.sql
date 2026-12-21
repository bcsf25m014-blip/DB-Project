-- =====================================================================
-- VIEWS (7 views + one restricted reporting role)
-- Run AFTER 01_schema_and_data.sql.
-- Normal (non-materialised) views only. No ORDER BY inside the views:
-- apply ORDER BY when querying them.
-- Sensitive columns (e.g. app_user.password_hash) are deliberately not exposed.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- V01  user_strategy_overview
-- One row per (user, strategy). A user with no strategies appears once,
-- with NULL strategy columns (LEFT JOIN).
-- ---------------------------------------------------------------------
CREATE VIEW user_strategy_overview AS
SELECT
    u.user_id,
    u.full_name              AS user_name,
    u.email                  AS user_email,
    u.role                   AS user_role,
    u.account_status,
    ts.strategy_id,
    ts.strategy_name,
    ts.strategy_status,
    ts.created_at            AS strategy_created_at
FROM app_user u
LEFT JOIN trading_strategy ts
    ON ts.user_id = u.user_id;

COMMENT ON VIEW user_strategy_overview IS
    'One row per user and strategy. Users without strategies appear once with NULL strategy columns. Excludes password_hash.';


-- ---------------------------------------------------------------------
-- V02  backtest_lifecycle_view
-- One row per backtest (all statuses) with owner, strategy, version,
-- timing and error details.
-- ---------------------------------------------------------------------
CREATE VIEW backtest_lifecycle_view AS
SELECT
    b.backtest_id,
    b.user_id,
    u.full_name              AS owner_name,
    b.strategy_id,
    ts.strategy_name,
    b.version_id,
    sv.version_number,
    b.execution_status,
    b.start_date,
    b.end_date,
    b.initial_capital,
    b.created_at             AS backtest_created_at,
    b.started_at,
    b.finished_at,
    b.error_details
FROM backtest b
JOIN app_user u
    ON u.user_id = b.user_id
JOIN trading_strategy ts
    ON ts.strategy_id = b.strategy_id
   AND ts.user_id     = b.user_id
JOIN strategy_version sv
    ON sv.version_id  = b.version_id
   AND sv.strategy_id = b.strategy_id;

COMMENT ON VIEW backtest_lifecycle_view IS
    'One row per backtest, any execution status, with owner name, strategy, version number, run timestamps and error details.';


-- ---------------------------------------------------------------------
-- V03  backtest_configuration_view
-- One row per backtest with its configuration. LEFT JOIN keeps backtests
-- that have no configuration (configuration columns are then NULL).
-- ---------------------------------------------------------------------
CREATE VIEW backtest_configuration_view AS
SELECT
    b.backtest_id,
    b.user_id,
    b.strategy_id,
    b.version_id,
    b.execution_status,
    b.start_date,
    b.end_date,
    b.initial_capital,
    bc.transaction_cost_rate,
    bc.slippage_rate,
    bc.risk_free_rate_annual,
    bc.execution_model
FROM backtest b
LEFT JOIN backtest_configuration bc
    ON bc.backtest_id = b.backtest_id;

COMMENT ON VIEW backtest_configuration_view IS
    'One row per backtest alongside its configuration. Backtests without a configuration appear with NULL configuration columns.';


-- ---------------------------------------------------------------------
-- V04  backtest_selected_stocks_view
-- One row per stock selected for a backtest (backtest_stock row).
-- ---------------------------------------------------------------------
CREATE VIEW backtest_selected_stocks_view AS
SELECT
    bs.backtest_id,
    b.start_date,
    b.end_date,
    bs.listing_id,
    il.listing_symbol,
    il.stock_id,
    s.company_name,
    s.sector
FROM backtest_stock bs
JOIN backtest b
    ON b.backtest_id = bs.backtest_id
JOIN instrument_listing il
    ON il.listing_id = bs.listing_id
JOIN stock s
    ON s.stock_id = il.stock_id;

COMMENT ON VIEW backtest_selected_stocks_view IS
    'One row per stock selected for a backtest, with listing symbol, company name and sector.';


-- ---------------------------------------------------------------------
-- V05  portfolio_performance_view
-- One row per backtest and portfolio-level metric (long format).
-- listing_id IS NULL excludes stock-level metrics.
-- ---------------------------------------------------------------------
CREATE VIEW portfolio_performance_view AS
SELECT
    b.backtest_id,
    b.user_id,
    b.strategy_id,
    b.version_id,
    b.execution_status,
    b.initial_capital,
    pm.metric_id,
    pm.metric_name,
    pm.metric_value,
    pm.calculated_at
FROM backtest b
JOIN performance_metric pm
    ON pm.backtest_id = b.backtest_id
WHERE pm.listing_id IS NULL;

COMMENT ON VIEW portfolio_performance_view IS
    'One row per backtest and portfolio-level performance metric (listing_id IS NULL). Stock-level metrics are excluded.';


-- ---------------------------------------------------------------------
-- V06  failed_import_details_view
-- One row per import error. Only imports that have at least one error
-- appear (INNER JOIN), covering PARTIAL and FAILED imports. Import-level
-- counts repeat on every error row: do not SUM them across rows.
-- ---------------------------------------------------------------------
CREATE VIEW failed_import_details_view AS
SELECT
    di.import_id,
    di.file_name,
    di.imported_at,
    di.import_status,
    di.total_records,
    di.accepted_records,
    di.rejected_records,
    di.admin_user_id,
    u.full_name              AS admin_name,
    ie.error_id,
    ie.row_number            AS error_row_number,
    ie.column_name           AS error_column_name,
    ie.error_description
FROM data_import di
JOIN app_user u
    ON u.user_id = di.admin_user_id
JOIN import_error ie
    ON ie.import_id = di.import_id;

COMMENT ON VIEW failed_import_details_view IS
    'One row per import error, with the import and the administrator who ran it. Import-level counts repeat on each error row.';


-- ---------------------------------------------------------------------
-- V07  user_account_summary_view   (column-level access restriction)
-- One row per user, exposing ONLY user_id, role and account_status.
-- email, full_name, password_hash and the timestamps are withheld.
--
-- Security model: the view is not a security boundary by itself. The
-- restricted database role reporting_user receives SELECT on the view only
-- and is explicitly denied the base tables, so it cannot bypass the view.
-- This is an ordinary (security_invoker = off) view: PostgreSQL checks the
-- base-table privileges of the view OWNER, so the role needs no access to
-- app_user. Note: the application values app_user.role = 'USER'/'ADMIN'
-- are data, not PostgreSQL roles; reporting_user is a separate database role.
--
-- Roles are cluster-wide, so the role is created only if it does not exist
-- (the script can be run in several databases of the same server). Running
-- this needs the CREATEROLE privilege (or a superuser).
-- To remove it later:  DROP OWNED BY reporting_user; DROP ROLE reporting_user;
-- ---------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'reporting_user') THEN
        CREATE ROLE reporting_user LOGIN;
    END IF;
    -- A non-superuser creator must be able to SET ROLE to the new role in order
    -- to test it. (Superusers can always do so.)
    IF NOT (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN
        BEGIN
            EXECUTE format('GRANT reporting_user TO %I', current_user);
        EXCEPTION WHEN OTHERS THEN
            NULL;   -- already a member, or not permitted: nothing to do
        END;
    END IF;
END $$;

CREATE VIEW user_account_summary_view AS
SELECT
    user_id,
    role,
    account_status
FROM app_user;

COMMENT ON VIEW user_account_summary_view IS
    'One row per user with only user_id, role and account_status (column-level restriction). Granted to reporting_user in place of app_user.';

-- Start from no access, then grant only what the role needs
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM reporting_user;
GRANT USAGE ON SCHEMA public TO reporting_user;
GRANT SELECT ON user_account_summary_view TO reporting_user;

COMMIT;
