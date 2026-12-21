-- =====================================================================
-- LIVE DEMO (about 10 minutes). Run in psql against a freshly built database:
--   psql -d <database> -f demo.sql
-- It creates one new strategy version and one new backtest, so rebuild the database
-- (or run verify_all.sh) before a second run.
-- =====================================================================
\set ON_ERROR_STOP off
\pset pager off
\pset null '-'

-- helper that runs a statement and prints the error code and message it raises
CREATE FUNCTION pg_temp.try(p_title TEXT, p_sql TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RAISE NOTICE '%  ->  NOT BLOCKED', p_title;
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE '%  ->  blocked, error %: %', p_title, SQLSTATE, SQLERRM;
END $$;

\echo
\echo '=== 1. The database is already built and tested (./verify_all.sh). What it holds: ==='
SELECT (SELECT COUNT(*) FROM stock) AS stocks, (SELECT COUNT(*) FROM market_data) AS price_rows,
       (SELECT COUNT(*) FROM trading_strategy) AS strategies, (SELECT COUNT(*) FROM backtest) AS backtests;

\echo
\echo '=== 2. A strategy with its versions and parameters (the demo strategy: Ali Khan, Moving Average Crossover) ==='
SELECT sv.version_number, sv.parent_version_id, p.parameter_name, p.parameter_value
FROM trading_strategy ts JOIN app_user u USING (user_id)
JOIN strategy_version sv USING (strategy_id) JOIN strategy_parameter p USING (version_id)
WHERE u.email = 'ali@example.com' AND ts.strategy_name = 'Moving Average Crossover'
ORDER BY sv.version_number, p.parameter_name;

\echo
\echo '=== 3. Create a new version: parameters change, so it is a NEW version linked to version 1 ==='
SELECT u.user_id AS demo_user, ts.strategy_id AS demo_strategy
FROM trading_strategy ts JOIN app_user u USING (user_id)
WHERE u.email = 'ali@example.com' AND ts.strategy_name = 'Moving Average Crossover' \gset
SELECT create_strategy_version(:demo_user, :demo_strategy, 'Faster crossover',
                               '{"short_window": 5, "long_window": 20}') AS new_version_number;
SELECT version_number, parent_version_id FROM strategy_version WHERE strategy_id = :demo_strategy ORDER BY 1;

\echo
\echo '=== 4. Submit a backtest: one call creates the run, its settings, stocks and risk limits ==='
SELECT submit_backtest(:demo_user, :demo_strategy, DATE '2025-03-03', DATE '2025-06-30', 1000000,
                       ARRAY['BAFL','COLG','DGKC']) AS demo_backtest \gset
SELECT backtest_id, execution_status, start_date, end_date, initial_capital
FROM backtest WHERE backtest_id = :demo_backtest;

\echo
\echo '=== 5. Run it: the database simulates every trading day ==='
SET client_min_messages = warning;
SELECT run_backtest(:demo_user, :demo_backtest) AS result;
SELECT execution_status, error_details FROM backtest WHERE backtest_id = :demo_backtest;

\echo
\echo '=== 6. What the run produced ==='
SELECT (SELECT COUNT(*) FROM trading_signal    WHERE backtest_id = :demo_backtest) AS signals,
       (SELECT COUNT(*) FROM simulated_trade t JOIN simulated_order o USING (order_id)
          JOIN trading_signal s USING (signal_id) WHERE s.backtest_id = :demo_backtest) AS trades,
       (SELECT COUNT(*) FROM portfolio_record  WHERE backtest_id = :demo_backtest) AS daily_snapshots,
       (SELECT COUNT(*) FROM risk_breach       WHERE backtest_id = :demo_backtest) AS risk_breaches;
SELECT metric_name, ROUND(metric_value, 4) AS value
FROM performance_metric WHERE backtest_id = :demo_backtest AND listing_id IS NULL ORDER BY metric_name;
\echo 'First trades (BUY at the next day open, then SELL):'
SELECT il.listing_symbol, o.order_side, t.executed_quantity AS shares, t.execution_price, t.execution_time::DATE AS trade_date
FROM simulated_trade t JOIN simulated_order o USING (order_id) JOIN trading_signal s USING (signal_id)
JOIN instrument_listing il ON il.listing_id = s.listing_id
WHERE s.backtest_id = :demo_backtest ORDER BY t.execution_time, il.listing_symbol LIMIT 6;

\echo
\echo '=== 7. Try to break the rules: every attempt must be refused (see the NOTICE lines) ==='
\o /dev/null
SET client_min_messages = notice;
SELECT pg_temp.try('Edit a used strategy version', 'UPDATE strategy_version SET trading_logic = ''changed'' WHERE version_number = 1');
SELECT pg_temp.try('Change a stored price directly', 'UPDATE market_data SET close_price = close_price + 1 WHERE market_data_id = 1');
SELECT pg_temp.try('Alter a finished result', 'UPDATE performance_metric SET metric_value = 9 WHERE metric_id = (SELECT MIN(metric_id) FROM performance_metric)');
SELECT pg_temp.try('Make yourself administrator', 'UPDATE app_user SET role = ''ADMIN'' WHERE email = ''ali@example.com''');
SELECT pg_temp.try('Run a backtest that is not yours', format('SELECT run_backtest(%s, %s)', (SELECT user_id FROM app_user WHERE email = 'sara@example.com'), 1));
SELECT pg_temp.try('Edit the audit log', 'DELETE FROM audit_log');
SELECT pg_temp.try('Sell shares that are not held (no short selling)', $s$
DO $d$
DECLARE r RECORD; v_sig BIGINT; v_ord BIGINT;
BEGIN
  SELECT b.backtest_id, bs.listing_id INTO r FROM backtest b JOIN backtest_stock bs USING (backtest_id)
   WHERE b.execution_status = 'RUNNING' LIMIT 1;
  INSERT INTO trading_signal(backtest_id,listing_id,signal_type,signal_time)
   SELECT r.backtest_id, r.listing_id, 'SELL', (SELECT MIN(trading_date) FROM market_data WHERE listing_id = r.listing_id
          AND trading_date >= (SELECT start_date FROM backtest WHERE backtest_id = r.backtest_id)) RETURNING signal_id INTO v_sig;
  INSERT INTO simulated_order(signal_id,order_type,order_side,quantity,order_status) VALUES (v_sig,'MARKET','SELL',10,'PENDING') RETURNING order_id INTO v_ord;
  INSERT INTO simulated_trade(order_id,executed_quantity,execution_price,execution_time,transaction_cost)
   SELECT v_ord,10,md.open_price,(md.trading_date::timestamp AT TIME ZONE 'Asia/Karachi'),0
   FROM market_data md WHERE md.listing_id = r.listing_id
    AND md.trading_date = next_trading_date(r.listing_id,(SELECT signal_time FROM trading_signal WHERE signal_id = v_sig));
END $d$ $s$);
\o

\echo
\echo '=== 8. Analysis: the version chain of a strategy (recursive query) ==='
WITH RECURSIVE chain AS (
    SELECT version_id, version_number, parent_version_id, 1 AS depth
    FROM strategy_version WHERE strategy_id = :demo_strategy AND parent_version_id IS NULL
  UNION ALL
    SELECT v.version_id, v.version_number, v.parent_version_id, c.depth + 1
    FROM strategy_version v JOIN chain c ON v.parent_version_id = c.version_id
)
SELECT version_number, parent_version_id, depth FROM chain ORDER BY depth;

\echo
\echo '=== 9. Analysis: completed backtests ranked by total return (top 5) ==='
SELECT RANK() OVER (ORDER BY pm.metric_value DESC) AS rank, ts.strategy_name, sv.version_number,
       ROUND(pm.metric_value * 100, 2) AS total_return_pct
FROM backtest b JOIN trading_strategy ts USING (strategy_id) JOIN strategy_version sv USING (version_id)
JOIN performance_metric pm ON pm.backtest_id = b.backtest_id AND pm.metric_name = 'TOTAL_RETURN' AND pm.listing_id IS NULL
WHERE b.execution_status = 'COMPLETED'
ORDER BY rank LIMIT 5;
