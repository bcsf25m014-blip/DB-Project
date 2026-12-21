-- =====================================================================
-- QUERIES (Q01 - Q57)
-- Database: PostgreSQL 16.
-- Run after: schema + seed data, views, database logic
-- and the simulation data, because most queries read the results that the
-- backtest engine produced (signals, trades, snapshots, metrics).
--
-- Where a query needs "a particular" user / strategy / stock / date range it uses
-- a sample value from the data, marked CHANGE HERE. A single backtest is selected
-- by owner e-mail + strategy name + start and end date (never by a hard-coded
-- backtest_id, because identity values differ between databases). Q33 checks
-- that this selection is unambiguous.
--
-- Contents
--   A. Users and strategies          Q01 - Q04
--   B. Backtests and configuration   Q05 - Q08
--   C. Market data and imports       Q09 - Q13
--   D. Signals, orders, trades       Q14 - Q19
--   E. Performance and risk          Q20 - Q24
--   F. Lifecycle and failures        Q25 - Q33
--   G. Subqueries (incl. correlated) Q34 - Q38
--   H. Set operations                Q39 - Q42
--   I. CTEs and recursive CTE        Q43 - Q45
--   J. Window functions              Q46 - Q50
--   K. Grouping with HAVING          Q51 - Q54
--   L. Business questions            Q55 - Q57
-- =====================================================================


-- =====================================================================
-- A. USERS AND STRATEGIES
-- =====================================================================

-- Q01. List all users with their roles and account statuses.
SELECT user_id, full_name, email, role, account_status
FROM app_user
ORDER BY user_id;


-- Q02. List all strategies belonging to a particular user.
SELECT ts.strategy_id, ts.strategy_name, ts.description, ts.strategy_status, ts.created_at
FROM trading_strategy ts
JOIN app_user u ON u.user_id = ts.user_id
WHERE u.email = 'ali@example.com'                    -- CHANGE HERE
ORDER BY ts.strategy_name;


-- Q03. Show the number of strategies owned by each user.
-- LEFT JOIN keeps users with no strategies (the administrators) in the
-- result with a count of 0. COUNT(ts.strategy_id) ignores the NULLs.
SELECT u.user_id, u.full_name, u.email, COUNT(ts.strategy_id) AS strategy_count
FROM app_user u
LEFT JOIN trading_strategy ts ON ts.user_id = u.user_id
GROUP BY u.user_id, u.full_name, u.email
ORDER BY u.user_id;


-- Q04. List all versions of a particular strategy, with their parameters and parent version.
-- Strategy names are unique only per user, so the owner is part of the filter.
-- The parameters live in the child table strategy_parameter (one row each), so
-- STRING_AGG joins them back into one readable text per version. The self-join
-- on parent_version_id shows which version each one was derived from.
SELECT ts.strategy_name, sv.version_number, par.version_number AS derived_from_version,
       STRING_AGG(sp.parameter_name || ' = ' || TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM sp.parameter_value::TEXT)),
                  ', ' ORDER BY sp.parameter_name) AS parameters,
       sv.created_at
FROM strategy_version sv
JOIN trading_strategy ts       ON ts.strategy_id = sv.strategy_id
JOIN app_user u                ON u.user_id = ts.user_id
LEFT JOIN strategy_version par ON par.version_id = sv.parent_version_id
LEFT JOIN strategy_parameter sp ON sp.version_id = sv.version_id
WHERE u.email = 'ali@example.com'                    -- CHANGE HERE
  AND ts.strategy_name = 'RSI Reversal'              -- CHANGE HERE
GROUP BY ts.strategy_name, sv.version_number, par.version_number, sv.created_at
ORDER BY sv.version_number;


-- =====================================================================
-- B. BACKTESTS AND CONFIGURATION
-- =====================================================================

-- Q05. List all backtests belonging to a particular user.
SELECT b.backtest_id, ts.strategy_name, b.start_date, b.end_date,
       b.initial_capital, b.execution_status
FROM backtest b
JOIN app_user u         ON u.user_id = b.user_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
WHERE u.email = 'ali@example.com'                    -- CHANGE HERE
ORDER BY b.backtest_id;


-- Q06. Show each backtest with its strategy name, strategy version and execution status.
SELECT b.backtest_id, u.full_name AS owner, ts.strategy_name,
       sv.version_number, b.execution_status
FROM backtest b
JOIN app_user u          ON u.user_id = b.user_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
JOIN strategy_version sv ON sv.version_id = b.version_id
ORDER BY b.backtest_id;


-- Q07. Display the configuration of a particular backtest.
SELECT b.backtest_id, ts.strategy_name, b.start_date, b.end_date,
       b.initial_capital,
       bc.slippage_rate, bc.transaction_cost_rate,
       bc.risk_free_rate_annual, bc.execution_model
FROM backtest b
JOIN backtest_configuration bc ON bc.backtest_id = b.backtest_id
JOIN trading_strategy ts       ON ts.strategy_id = b.strategy_id
JOIN app_user u                ON u.user_id = b.user_id
WHERE u.email = 'ali@example.com'                    -- CHANGE HERE
  AND ts.strategy_name = 'Moving Average Crossover'  -- CHANGE HERE
  AND b.start_date = '2025-01-06'                    -- CHANGE HERE
  AND b.end_date   = '2025-03-31';                   -- CHANGE HERE


-- Q08. Show the stocks selected for each backtest.
SELECT b.backtest_id, ts.strategy_name, il.listing_symbol, s.company_name
FROM backtest_stock bs
JOIN backtest b            ON b.backtest_id = bs.backtest_id
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN instrument_listing il ON il.listing_id = bs.listing_id
JOIN stock s               ON s.stock_id = il.stock_id
ORDER BY b.backtest_id, il.listing_symbol;


-- =====================================================================
-- C. MARKET DATA AND IMPORTS
-- =====================================================================

-- Q09. Retrieve historical OHLCV data for a particular stock over a date range.
SELECT il.listing_symbol, md.trading_date,
       md.open_price, md.high_price, md.low_price, md.close_price, md.volume
FROM market_data md
JOIN instrument_listing il ON il.listing_id = md.listing_id
WHERE il.listing_symbol = 'HBL'                                   -- CHANGE HERE
  AND md.trading_date BETWEEN '2025-01-02' AND '2025-03-11'       -- CHANGE HERE
ORDER BY md.trading_date;


-- Q10. Highest and lowest closing prices for each stock over a specified period.
-- Returns only stocks that have market data in the selected period. A stock
-- with no records in that period does not appear.
SELECT il.listing_symbol, s.company_name,
       MAX(md.close_price) AS highest_close,
       MIN(md.close_price) AS lowest_close
FROM market_data md
JOIN instrument_listing il ON il.listing_id = md.listing_id
JOIN stock s               ON s.stock_id = il.stock_id
WHERE md.trading_date BETWEEN '2025-01-02' AND '2025-03-11'       -- CHANGE HERE
GROUP BY il.listing_symbol, s.company_name
ORDER BY il.listing_symbol;


-- Q11. Market-data records per import batch, with accepted and rejected counts.
-- "market_data_rows" is counted from the market_data table itself, so it can
-- be compared with the accepted_records figure stored on the batch.
SELECT di.import_id, di.file_name, di.import_status,
       di.total_records, di.accepted_records, di.rejected_records,
       COUNT(md.market_data_id) AS market_data_rows
FROM data_import di
LEFT JOIN market_data md ON md.import_id = di.import_id
GROUP BY di.import_id, di.file_name, di.import_status,
         di.total_records, di.accepted_records, di.rejected_records
ORDER BY di.import_id;


-- Q12. List rejected import records and their associated error details.
SELECT di.file_name, ie.row_number, ie.column_name, ie.error_description
FROM import_error ie
JOIN data_import di ON di.import_id = ie.import_id
ORDER BY di.import_id, ie.row_number;


-- Q13. Correction history for a particular stock's market data.
SELECT il.listing_symbol, md.trading_date,
       c.column_name, c.old_value, c.new_value, c.correction_reason,
       u.full_name AS corrected_by, c.corrected_at
FROM market_data_correction c
JOIN market_data md        ON md.market_data_id = c.market_data_id
JOIN instrument_listing il ON il.listing_id = md.listing_id
JOIN app_user u            ON u.user_id = c.admin_user_id
WHERE il.listing_symbol = 'HBL'                                   -- CHANGE HERE
ORDER BY c.corrected_at, c.correction_id;


-- =====================================================================
-- D. SIGNALS, ORDERS, TRADES AND POSITIONS
-- =====================================================================

-- Q14. List all trading signals generated by a particular backtest.
SELECT sig.signal_id, il.listing_symbol, sig.signal_type, sig.signal_time, sig.signal_details
FROM trading_signal sig
JOIN backtest b            ON b.backtest_id = sig.backtest_id
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN app_user u            ON u.user_id = b.user_id
JOIN instrument_listing il ON il.listing_id = sig.listing_id
WHERE u.email = 'ali@example.com'                    -- CHANGE HERE
  AND ts.strategy_name = 'Moving Average Crossover'  -- CHANGE HERE
  AND b.start_date = '2025-01-06'                    -- CHANGE HERE
  AND b.end_date   = '2025-03-31'                    -- CHANGE HERE
ORDER BY sig.signal_time, il.listing_symbol, sig.signal_id;


-- Q15. Count BUY and SELL signals for each backtest.
-- SUM(CASE ...) counts one type per column. LEFT JOIN keeps a backtest that
-- has no signals at all (it would show 0 and 0).
SELECT b.backtest_id, ts.strategy_name,
       SUM(CASE WHEN sig.signal_type = 'BUY'  THEN 1 ELSE 0 END) AS buy_signals,
       SUM(CASE WHEN sig.signal_type = 'SELL' THEN 1 ELSE 0 END) AS sell_signals
FROM backtest b
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
LEFT JOIN trading_signal sig ON sig.backtest_id = b.backtest_id
GROUP BY b.backtest_id, ts.strategy_name
ORDER BY b.backtest_id;


-- Q16. Simulated orders with their corresponding signals and execution status.
SELECT o.order_id, sig.backtest_id, il.listing_symbol,
       sig.signal_id, sig.signal_type, sig.signal_time,
       o.order_type, o.order_side, o.quantity, o.order_status
FROM simulated_order o
JOIN trading_signal sig    ON sig.signal_id = o.signal_id
JOIN instrument_listing il ON il.listing_id = sig.listing_id
ORDER BY sig.backtest_id, sig.signal_time, o.order_id;


-- Q17. All simulated trades for a particular backtest, ordered by execution date.
SELECT t.trade_id, t.execution_time, il.listing_symbol, o.order_side,
       t.executed_quantity, t.execution_price, t.transaction_cost
FROM simulated_trade t
JOIN simulated_order o     ON o.order_id = t.order_id
JOIN trading_signal sig    ON sig.signal_id = o.signal_id
JOIN backtest b            ON b.backtest_id = sig.backtest_id
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN app_user u            ON u.user_id = b.user_id
JOIN instrument_listing il ON il.listing_id = sig.listing_id
WHERE u.email = 'ali@example.com'                    -- CHANGE HERE
  AND ts.strategy_name = 'Moving Average Crossover'  -- CHANGE HERE
  AND b.start_date = '2025-01-06'                    -- CHANGE HERE
  AND b.end_date   = '2025-03-31'                    -- CHANGE HERE
ORDER BY t.execution_time, t.trade_id;


-- Q18. Each stock's current position in each backtest (quantity and average price).
-- The position table stores snapshots (one row per backtest, listing and
-- recorded_at), so "current" means the latest snapshot. The subquery finds
-- that latest recorded_at for each backtest/listing pair.
-- To see one backtest only, add the owner/strategy filter used in Q17.
SELECT b.backtest_id, ts.strategy_name, il.listing_symbol,
       p.quantity, p.average_price, p.market_price, p.recorded_at
FROM position p
JOIN (
    SELECT backtest_id, listing_id, MAX(recorded_at) AS latest_recorded_at
    FROM position
    GROUP BY backtest_id, listing_id
) latest
  ON latest.backtest_id = p.backtest_id
 AND latest.listing_id  = p.listing_id
 AND latest.latest_recorded_at = p.recorded_at
JOIN backtest b            ON b.backtest_id = p.backtest_id
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN instrument_listing il ON il.listing_id = p.listing_id
ORDER BY b.backtest_id, il.listing_symbol;


-- Q19. Stocks with open positions across backtests.
-- There is no status column: a position is open when its latest snapshot
-- has quantity > 0.
SELECT il.listing_symbol, s.company_name, b.backtest_id, ts.strategy_name,
       p.quantity, p.average_price, p.market_price
FROM position p
JOIN (
    SELECT backtest_id, listing_id, MAX(recorded_at) AS latest_recorded_at
    FROM position
    GROUP BY backtest_id, listing_id
) latest
  ON latest.backtest_id = p.backtest_id
 AND latest.listing_id  = p.listing_id
 AND latest.latest_recorded_at = p.recorded_at
JOIN backtest b            ON b.backtest_id = p.backtest_id
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN instrument_listing il ON il.listing_id = p.listing_id
JOIN stock s               ON s.stock_id = il.stock_id
WHERE p.quantity > 0
ORDER BY il.listing_symbol, b.backtest_id;


-- =====================================================================
-- E. PORTFOLIO PERFORMANCE AND RISK
-- =====================================================================

-- Q20. Portfolio-level performance metrics for each backtest.
-- Portfolio-level rows have listing_id IS NULL. The metrics are stored one
-- row per metric, so MAX(CASE ...) turns them into one row per backtest.
-- LEFT JOIN keeps a backtest whose metrics have not been calculated yet
-- (its metric columns are NULL). The portfolio-level condition is in the
-- ON clause so that it does not remove those backtests.
SELECT b.backtest_id, ts.strategy_name, sv.version_number,
       MAX(CASE WHEN pm.metric_name = 'TOTAL_RETURN'      THEN pm.metric_value END) AS total_return,
       MAX(CASE WHEN pm.metric_name = 'ANNUALIZED_RETURN' THEN pm.metric_value END) AS annualized_return,
       MAX(CASE WHEN pm.metric_name = 'SHARPE_RATIO'      THEN pm.metric_value END) AS sharpe_ratio,
       MAX(CASE WHEN pm.metric_name = 'MAX_DRAWDOWN'      THEN pm.metric_value END) AS max_drawdown,
       MAX(CASE WHEN pm.metric_name = 'WIN_RATE'          THEN pm.metric_value END) AS win_rate,
       MAX(CASE WHEN pm.metric_name = 'TOTAL_PROFIT_LOSS' THEN pm.metric_value END) AS total_profit_loss
FROM backtest b
JOIN trading_strategy ts    ON ts.strategy_id = b.strategy_id
JOIN strategy_version sv    ON sv.version_id = b.version_id
LEFT JOIN performance_metric pm
       ON pm.backtest_id = b.backtest_id
      AND pm.listing_id IS NULL
GROUP BY b.backtest_id, ts.strategy_name, sv.version_number
ORDER BY b.backtest_id;


-- Q21. Rank backtests by total return (highest first).
-- RANK() gives tied backtests the same rank.
SELECT RANK() OVER (ORDER BY pm.metric_value DESC) AS return_rank,
       b.backtest_id, ts.strategy_name, u.full_name AS owner,
       pm.metric_value AS total_return
FROM performance_metric pm
JOIN backtest b          ON b.backtest_id = pm.backtest_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
JOIN app_user u          ON u.user_id = b.user_id
WHERE pm.metric_name = 'TOTAL_RETURN'
  AND pm.listing_id IS NULL
ORDER BY return_rank, b.backtest_id;


-- Q22. Portfolio records over time for a particular backtest.
SELECT pr.recorded_at, pr.cash_balance, pr.invested_value,
       pr.cash_balance + pr.invested_value AS total_value
FROM portfolio_record pr
JOIN backtest b          ON b.backtest_id = pr.backtest_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
JOIN app_user u          ON u.user_id = b.user_id
WHERE u.email = 'ali@example.com'                    -- CHANGE HERE
  AND ts.strategy_name = 'Moving Average Crossover'  -- CHANGE HERE
  AND b.start_date = '2025-01-06'                    -- CHANGE HERE
  AND b.end_date   = '2025-03-31'                    -- CHANGE HERE
ORDER BY pr.recorded_at;


-- Q23. Risk breaches with their risk limits and resolution status.
SELECT rb.breach_id, b.backtest_id, ts.strategy_name,
       rl.limit_type, rl.threshold_value, rb.observed_value,
       rb.breach_time, rb.resolved_at,
       CASE WHEN rb.resolved_at IS NULL THEN 'ACTIVE' ELSE 'RESOLVED' END AS resolution_status
FROM risk_breach rb
JOIN risk_limit rl       ON rl.risk_limit_id = rb.risk_limit_id
JOIN backtest b          ON b.backtest_id = rl.backtest_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
ORDER BY rb.breach_time;


-- Q24. Backtests that have exceeded a specified risk limit type.
-- A breach counts when the observed value is above the limit's threshold.
-- Valid limit types: MAX_DRAWDOWN, MAX_DAILY_LOSS, MAX_POSITION_ALLOCATION.
SELECT b.backtest_id, ts.strategy_name, rl.limit_type, rl.threshold_value,
       COUNT(*) AS breach_count,
       MAX(rb.observed_value) AS worst_observed_value
FROM risk_breach rb
JOIN risk_limit rl       ON rl.risk_limit_id = rb.risk_limit_id
JOIN backtest b          ON b.backtest_id = rl.backtest_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
WHERE rl.limit_type = 'MAX_DRAWDOWN'                 -- CHANGE HERE
  AND rb.observed_value > rl.threshold_value
GROUP BY b.backtest_id, ts.strategy_name, rl.limit_type, rl.threshold_value
ORDER BY b.backtest_id;



-- =====================================================================
-- Q25. User account status overview
-- Shows users of every status. The second query summarizes them.
-- =====================================================================
SELECT user_id, full_name, email, role, account_status
FROM app_user
ORDER BY account_status, user_id;

-- Q25b. Number of users in each account status
SELECT account_status, COUNT(*) AS user_count
FROM app_user
GROUP BY account_status
ORDER BY account_status;


-- =====================================================================
-- Q26. displays strategies across all statuses.
-- =====================================================================
SELECT ts.strategy_id, ts.strategy_name, u.full_name AS owner, u.email AS owner_email,
       ts.strategy_status, ts.created_at
FROM trading_strategy ts
JOIN app_user u ON u.user_id = ts.user_id
ORDER BY ts.strategy_status, ts.strategy_id;

-- Q26b. Number of strategies in each status
SELECT strategy_status, COUNT(*) AS strategy_count
FROM trading_strategy
GROUP BY strategy_status
ORDER BY strategy_status;


-- =====================================================================
-- Q27. Backtest lifecycle dashboard
-- Every backtest in every state (PENDING, RUNNING, COMPLETED, FAILED),
-- with its timestamps and any error message. Ordered by lifecycle stage.
-- The CASE expression only builds a sort order. It is not stored data.
-- =====================================================================
SELECT b.backtest_id, u.full_name AS owner, ts.strategy_name, sv.version_number,
       b.execution_status, b.start_date, b.end_date,
       b.started_at, b.finished_at, b.error_details
FROM backtest b
JOIN app_user u          ON u.user_id = b.user_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
JOIN strategy_version sv ON sv.version_id = b.version_id
ORDER BY CASE b.execution_status
              WHEN 'PENDING'   THEN 1
              WHEN 'RUNNING'   THEN 2
              WHEN 'COMPLETED' THEN 3
              WHEN 'FAILED'    THEN 4
         END,
         b.backtest_id;


-- =====================================================================
-- Q28. Failed backtest investigation
-- One row per FAILED backtest and selected stock. observations_before_start
-- counts that stock's price rows dated BEFORE the backtest start date. The
-- longest window parameter of the strategy version (long_window, rsi_period,
-- lookback_period or trend_period) is the history the strategy needs.
-- This shows whether the price history is sufficient for each stock; the
-- engine's own error text is shown next to it.
-- =====================================================================
SELECT b.backtest_id, u.full_name AS owner, ts.strategy_name, sv.version_number,
       b.start_date, b.end_date, b.error_details,
       need.required_history,
       il.listing_symbol,
       COUNT(md.market_data_id) AS observations_before_start,
       CASE
           WHEN need.required_history IS NULL THEN 'NO WINDOW PARAMETER'
           WHEN COUNT(md.market_data_id) >= need.required_history THEN 'ENOUGH'
           ELSE 'INSUFFICIENT'
       END AS history_status
FROM backtest b
JOIN app_user u            ON u.user_id = b.user_id
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN strategy_version sv   ON sv.version_id = b.version_id
JOIN backtest_stock bs     ON bs.backtest_id = b.backtest_id
JOIN instrument_listing il ON il.listing_id = bs.listing_id
LEFT JOIN market_data md   ON md.listing_id = bs.listing_id
                          AND md.trading_date < b.start_date
CROSS JOIN LATERAL (
    SELECT MAX(sp.parameter_value)::INTEGER AS required_history
    FROM strategy_parameter sp
    WHERE sp.version_id = b.version_id
      AND sp.parameter_name IN ('long_window', 'rsi_period', 'lookback_period', 'trend_period')
) need
WHERE b.execution_status = 'FAILED'
GROUP BY b.backtest_id, u.full_name, ts.strategy_name, sv.version_number,
         b.start_date, b.end_date, b.error_details, need.required_history, il.listing_symbol
ORDER BY b.backtest_id, il.listing_symbol;


-- =====================================================================
-- Q29. Failed data import report
-- Part 1 lists every error of every FAILED import (one row per error).
-- The import's record counts repeat on each row. Do not add them up
-- here, or an import with three errors would be counted three times.
-- LEFT JOIN keeps a FAILED import that has no error rows.
-- =====================================================================
SELECT di.import_id, di.file_name, u.full_name AS administrator, di.imported_at,
       di.total_records, di.accepted_records, di.rejected_records,
       ie.row_number, ie.column_name, ie.error_description
FROM data_import di
JOIN app_user u             ON u.user_id = di.admin_user_id
LEFT JOIN import_error ie   ON ie.import_id = di.import_id
WHERE di.import_status = 'FAILED'
ORDER BY di.import_id, ie.row_number;

-- Q29b. One row per FAILED import. The errors are counted in a subquery
-- first, so the import's own record counts are not multiplied.
SELECT di.import_id, di.file_name, u.full_name AS administrator, di.imported_at,
       di.total_records, di.accepted_records, di.rejected_records,
       COALESCE(err.error_rows, 0) AS recorded_error_rows
FROM data_import di
JOIN app_user u ON u.user_id = di.admin_user_id
LEFT JOIN (
    SELECT import_id, COUNT(*) AS error_rows
    FROM import_error
    GROUP BY import_id
) err ON err.import_id = di.import_id
WHERE di.import_status = 'FAILED'
ORDER BY di.import_id;


-- =====================================================================
-- Q30. Backtest status and configuration report
-- LEFT JOIN, so a backtest without a configuration still appears
-- (with NULL configuration columns) instead of silently disappearing.
-- =====================================================================
SELECT b.backtest_id, ts.strategy_name, b.execution_status,
       bc.execution_model, bc.transaction_cost_rate, bc.slippage_rate,
       bc.risk_free_rate_annual, b.initial_capital
FROM backtest b
JOIN trading_strategy ts            ON ts.strategy_id = b.strategy_id
LEFT JOIN backtest_configuration bc ON bc.backtest_id = b.backtest_id
ORDER BY b.execution_status, b.backtest_id;


-- =====================================================================
-- Q31. Selected stocks by backtest lifecycle
-- Unlike Q08 (one row per backtest and stock), this aggregates: one row
-- per backtest with its stock count and symbols, then one row per
-- status for comparison. LEFT JOIN keeps backtests with no stocks.
-- =====================================================================
SELECT b.backtest_id, b.execution_status, ts.strategy_name,
       COUNT(il.listing_id) AS selected_stock_count,
       STRING_AGG(il.listing_symbol, ', ' ORDER BY il.listing_symbol) AS selected_symbols
FROM backtest b
JOIN trading_strategy ts         ON ts.strategy_id = b.strategy_id
LEFT JOIN backtest_stock bs      ON bs.backtest_id = b.backtest_id
LEFT JOIN instrument_listing il  ON il.listing_id = bs.listing_id
GROUP BY b.backtest_id, b.execution_status, ts.strategy_name
ORDER BY b.execution_status, b.backtest_id;

-- Q31b. Comparison by status: backtests, total selections, distinct stocks
SELECT b.execution_status,
       COUNT(DISTINCT b.backtest_id)  AS backtests,
       COUNT(bs.listing_id)           AS total_selections,
       COUNT(DISTINCT bs.listing_id)  AS distinct_stocks
FROM backtest b
LEFT JOIN backtest_stock bs ON bs.backtest_id = b.backtest_id
GROUP BY b.execution_status
ORDER BY b.execution_status;


-- =====================================================================
-- Q32. Lifecycle data integrity audit
-- Returns backtests whose status and timestamps break the lifecycle
-- rules below. Expected result: 0 rows. The table constraint
-- chk_backtest_lifecycle and the trigger trg_backtest_rules already prevent
-- these states; this query is an independent check of the stored data.
--   PENDING   : started_at and finished_at are NULL
--   RUNNING   : started_at is NOT NULL, finished_at is NULL
--   FAILED    : both timestamps NOT NULL, finished_at not before started_at,
--               error_details present
--   COMPLETED : finished_at is NOT NULL
-- The subquery names the broken rule, and the outer query keeps only
-- rows where a rule was broken.
-- =====================================================================
SELECT backtest_id, execution_status, started_at, finished_at, error_details, violation
FROM (
    SELECT b.backtest_id, b.execution_status, b.started_at, b.finished_at, b.error_details,
           CASE
               WHEN b.execution_status = 'PENDING'
                    AND (b.started_at IS NOT NULL OR b.finished_at IS NOT NULL)
                    THEN 'PENDING backtest has a start or finish time'
               WHEN b.execution_status = 'RUNNING' AND b.started_at IS NULL
                    THEN 'RUNNING backtest has no start time'
               WHEN b.execution_status = 'RUNNING' AND b.finished_at IS NOT NULL
                    THEN 'RUNNING backtest has a finish time'
               WHEN b.execution_status = 'FAILED'
                    AND (b.started_at IS NULL OR b.finished_at IS NULL)
                    THEN 'FAILED backtest is missing a start or finish time'
               WHEN b.execution_status = 'FAILED' AND b.finished_at < b.started_at
                    THEN 'FAILED backtest finished before it started'
               WHEN b.execution_status = 'FAILED'
                    AND (b.error_details IS NULL OR TRIM(b.error_details) = '')
                    THEN 'FAILED backtest has no error details'
               WHEN b.execution_status = 'COMPLETED' AND b.finished_at IS NULL
                    THEN 'COMPLETED backtest has no finish time'
           END AS violation
    FROM backtest b
) AS audited
WHERE violation IS NOT NULL
ORDER BY backtest_id;



-- =====================================================================
-- Q33. Duplicate-run check: is owner + strategy + version + date range unique?
-- HAVING keeps only groups with more than one backtest. Expected: 0 rows.
-- A row here would mean the "particular backtest" filters of Q07, Q14,
-- Q17 and Q22 could match several backtests.
-- =====================================================================
SELECT u.email, ts.strategy_name, sv.version_number, b.start_date, b.end_date,
       COUNT(*) AS matching_backtests
FROM backtest b
JOIN app_user u          ON u.user_id = b.user_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
JOIN strategy_version sv ON sv.version_id = b.version_id
GROUP BY u.email, ts.strategy_name, sv.version_number, b.start_date, b.end_date
HAVING COUNT(*) > 1;


-- =====================================================================
-- G. SUBQUERIES (including correlated subqueries)
-- =====================================================================

-- Q34. Backtests whose Sharpe ratio is above the average Sharpe ratio of the
--      SAME strategy (correlated subquery).
-- The inner query refers to b.strategy_id of the outer row, so it is evaluated
-- once for every strategy. Strategies with a single backtest never qualify,
-- because a lone value cannot be above its own average.
SELECT b.backtest_id, ts.strategy_name, sv.version_number, pm.metric_value AS sharpe_ratio
FROM backtest b
JOIN trading_strategy ts    ON ts.strategy_id = b.strategy_id
JOIN strategy_version sv    ON sv.version_id = b.version_id
JOIN performance_metric pm  ON pm.backtest_id = b.backtest_id
                           AND pm.metric_name = 'SHARPE_RATIO' AND pm.listing_id IS NULL
WHERE pm.metric_value > (
        SELECT AVG(pm2.metric_value)
        FROM performance_metric pm2
        JOIN backtest b2 ON b2.backtest_id = pm2.backtest_id
        WHERE b2.strategy_id = b.strategy_id           -- correlation with the outer row
          AND pm2.metric_name = 'SHARPE_RATIO' AND pm2.listing_id IS NULL)
ORDER BY ts.strategy_name, pm.metric_value DESC;


-- Q35. Users who own a strategy that still has an unresolved risk breach
--      (correlated EXISTS).
-- EXISTS stops at the first matching row, so it is cheaper than joining and
-- removing duplicates with DISTINCT.
SELECT u.user_id, u.full_name, u.email
FROM app_user u
WHERE EXISTS (
        SELECT 1
        FROM trading_strategy ts
        JOIN backtest b     ON b.strategy_id = ts.strategy_id
        JOIN risk_breach rb ON rb.backtest_id = b.backtest_id
        WHERE ts.user_id = u.user_id                    -- correlation with the outer row
          AND rb.resolved_at IS NULL)
ORDER BY u.full_name;


-- Q36. Strategies that never completed a backtest (correlated NOT EXISTS).
-- Typical reasons: the strategy is archived, its owner is suspended or
-- deactivated, or its only backtests are still waiting or failed.
SELECT ts.strategy_name, u.full_name AS owner, u.account_status AS owner_status, ts.strategy_status
FROM trading_strategy ts
JOIN app_user u ON u.user_id = ts.user_id
WHERE NOT EXISTS (
        SELECT 1 FROM backtest b
        WHERE b.strategy_id = ts.strategy_id AND b.execution_status = 'COMPLETED')
ORDER BY ts.strategy_status, u.full_name, ts.strategy_name;


-- Q37. Strategies that were backtested on a particular stock, with how many
--      backtests each has (IN subquery, plus a correlated scalar subquery
--      in the SELECT list).
SELECT ts.strategy_name, u.full_name AS owner,
       (SELECT COUNT(*) FROM backtest b WHERE b.strategy_id = ts.strategy_id) AS backtest_count
FROM trading_strategy ts
JOIN app_user u ON u.user_id = ts.user_id
WHERE ts.strategy_id IN (
        SELECT b.strategy_id
        FROM backtest b
        JOIN backtest_stock bs     ON bs.backtest_id = b.backtest_id
        JOIN instrument_listing il ON il.listing_id = bs.listing_id
        WHERE il.listing_symbol = 'HBL')                 -- CHANGE HERE
ORDER BY ts.strategy_name, u.full_name;


-- Q38. Stocks traded more heavily than the market average
--      (uncorrelated scalar subquery inside HAVING).
SELECT il.listing_symbol, s.sector, ROUND(AVG(md.volume)) AS average_daily_volume
FROM market_data md
JOIN instrument_listing il ON il.listing_id = md.listing_id
JOIN stock s              ON s.stock_id = il.stock_id
GROUP BY il.listing_symbol, s.sector
HAVING AVG(md.volume) > (SELECT AVG(volume) FROM market_data)
ORDER BY average_daily_volume DESC;


-- =====================================================================
-- H. SET OPERATIONS
-- =====================================================================

-- Q39. Stocks used by moving-average OR RSI strategies (UNION removes duplicates).
SELECT il.listing_symbol
FROM backtest b
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN backtest_stock bs     ON bs.backtest_id = b.backtest_id
JOIN instrument_listing il ON il.listing_id = bs.listing_id
WHERE ts.strategy_type = 'MA_CROSSOVER'
UNION
SELECT il.listing_symbol
FROM backtest b
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN backtest_stock bs     ON bs.backtest_id = b.backtest_id
JOIN instrument_listing il ON il.listing_id = bs.listing_id
WHERE ts.strategy_type = 'RSI_REVERSAL'
ORDER BY listing_symbol;


-- Q40. Stocks used by BOTH mean-reversion AND trend-following strategies (INTERSECT).
SELECT il.listing_symbol
FROM backtest b
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN backtest_stock bs     ON bs.backtest_id = b.backtest_id
JOIN instrument_listing il ON il.listing_id = bs.listing_id
WHERE ts.strategy_type = 'MEAN_REVERSION'
INTERSECT
SELECT il.listing_symbol
FROM backtest b
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN backtest_stock bs     ON bs.backtest_id = b.backtest_id
JOIN instrument_listing il ON il.listing_id = bs.listing_id
WHERE ts.strategy_type = 'TREND_FOLLOWING'
ORDER BY listing_symbol;


-- Q41. Stocks used by breakout strategies but never by mean-reversion strategies (EXCEPT).
SELECT il.listing_symbol
FROM backtest b
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN backtest_stock bs     ON bs.backtest_id = b.backtest_id
JOIN instrument_listing il ON il.listing_id = bs.listing_id
WHERE ts.strategy_type = 'MOMENTUM_BREAKOUT'
EXCEPT
SELECT il.listing_symbol
FROM backtest b
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN backtest_stock bs     ON bs.backtest_id = b.backtest_id
JOIN instrument_listing il ON il.listing_id = bs.listing_id
WHERE ts.strategy_type = 'MEAN_REVERSION'
ORDER BY listing_symbol;


-- Q42. Timeline of the 25 most recent events of the platform (UNION ALL).
-- Four different tables are brought into one common shape
-- (event_time, event_type, description). UNION ALL keeps every row and is
-- faster than UNION because no duplicate check is needed.
SELECT *
FROM (
    SELECT b.finished_at AS event_time, 'BACKTEST ' || b.execution_status AS event_type,
           ts.strategy_name || ' (backtest ' || b.backtest_id || ')' AS description
    FROM backtest b JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
    WHERE b.finished_at IS NOT NULL
    UNION ALL
    SELECT rb.breach_time, 'RISK BREACH', rl.limit_type || ' exceeded in backtest ' || rb.backtest_id
    FROM risk_breach rb JOIN risk_limit rl ON rl.risk_limit_id = rb.risk_limit_id
    UNION ALL
    SELECT c.corrected_at, 'PRICE CORRECTION', c.column_name || ' of market_data row ' || c.market_data_id
    FROM market_data_correction c
    UNION ALL
    SELECT di.imported_at, 'IMPORT ' || di.import_status, di.file_name
    FROM data_import di
) events
ORDER BY event_time DESC
LIMIT 25;


-- =====================================================================
-- I. COMMON TABLE EXPRESSIONS
-- =====================================================================

-- Q43. Latest completed backtest of every strategy with its main metrics (CTE + ROW_NUMBER).
-- The first CTE numbers each strategy's completed backtests from the newest;
-- the second pivots the metric rows into columns.
WITH ranked AS (
    SELECT b.*, ROW_NUMBER() OVER (PARTITION BY b.strategy_id ORDER BY b.finished_at DESC, b.backtest_id DESC) AS rn
    FROM backtest b
    WHERE b.execution_status = 'COMPLETED'
),
metrics AS (
    SELECT backtest_id,
           MAX(metric_value) FILTER (WHERE metric_name = 'TOTAL_RETURN') AS total_return,
           MAX(metric_value) FILTER (WHERE metric_name = 'SHARPE_RATIO') AS sharpe_ratio,
           MAX(metric_value) FILTER (WHERE metric_name = 'MAX_DRAWDOWN') AS max_drawdown
    FROM performance_metric
    WHERE listing_id IS NULL
    GROUP BY backtest_id
)
SELECT ts.strategy_name, u.full_name AS owner, r.backtest_id,
       ROUND(m.total_return, 4) AS total_return, ROUND(m.sharpe_ratio, 2) AS sharpe_ratio,
       ROUND(m.max_drawdown, 4) AS max_drawdown
FROM ranked r
JOIN trading_strategy ts ON ts.strategy_id = r.strategy_id
JOIN app_user u          ON u.user_id = r.user_id
JOIN metrics m           ON m.backtest_id = r.backtest_id
WHERE r.rn = 1
ORDER BY m.sharpe_ratio DESC;


-- Q44. Version history of every strategy as a tree (RECURSIVE CTE).
-- strategy_version.parent_version_id points to the version a version was derived from.
-- The anchor part selects the first versions (no parent); the recursive part
-- repeatedly adds their children. "path" builds the lineage text, "depth" the level.
WITH RECURSIVE lineage AS (
    SELECT sv.version_id, sv.strategy_id, sv.version_number, 1 AS depth,
           'v' || sv.version_number AS path
    FROM strategy_version sv
    WHERE sv.parent_version_id IS NULL
  UNION ALL
    SELECT c.version_id, c.strategy_id, c.version_number, l.depth + 1,
           l.path || ' -> v' || c.version_number
    FROM strategy_version c
    JOIN lineage l ON c.parent_version_id = l.version_id
)
SELECT ts.strategy_name, u.full_name AS owner, l.depth, l.path
FROM lineage l
JOIN trading_strategy ts ON ts.strategy_id = l.strategy_id
JOIN app_user u          ON u.user_id = ts.user_id
WHERE l.depth = (SELECT MAX(l2.depth) FROM lineage l2 WHERE l2.strategy_id = l.strategy_id)
ORDER BY l.depth DESC, ts.strategy_name, u.full_name;


-- Q45. Did a new version improve on its parent version? (self-join + CTE)
-- Each version is compared with the version it was derived from, on the same
-- period and stocks, using the Sharpe ratio and the total return.
WITH run AS (
    SELECT b.version_id, b.start_date, b.end_date, b.backtest_id,
           MAX(pm.metric_value) FILTER (WHERE pm.metric_name = 'SHARPE_RATIO') AS sharpe,
           MAX(pm.metric_value) FILTER (WHERE pm.metric_name = 'TOTAL_RETURN') AS total_return
    FROM backtest b
    JOIN performance_metric pm ON pm.backtest_id = b.backtest_id AND pm.listing_id IS NULL
    WHERE b.execution_status = 'COMPLETED'
    GROUP BY b.version_id, b.start_date, b.end_date, b.backtest_id
)
SELECT ts.strategy_name, parent.version_number AS parent_version, child.version_number AS new_version,
       ROUND(rp.sharpe, 2) AS parent_sharpe, ROUND(rc.sharpe, 2) AS new_sharpe,
       ROUND(rc.sharpe - rp.sharpe, 2) AS sharpe_change,
       ROUND(rc.total_return - rp.total_return, 4) AS return_change,
       CASE WHEN rc.sharpe > rp.sharpe THEN 'IMPROVED' ELSE 'NOT IMPROVED' END AS verdict
FROM strategy_version child
JOIN strategy_version parent ON parent.version_id = child.parent_version_id
JOIN trading_strategy ts     ON ts.strategy_id = child.strategy_id
JOIN run rc ON rc.version_id = child.version_id
JOIN run rp ON rp.version_id = parent.version_id
           AND rp.start_date = rc.start_date AND rp.end_date = rc.end_date
ORDER BY sharpe_change DESC;


-- =====================================================================
-- J. WINDOW FUNCTIONS
-- =====================================================================

-- Q46. Daily performance of one backtest: return, running peak, drawdown and a
--      5-day moving average of the portfolio value (LAG, running MAX, moving AVG).
SELECT recorded_at::DATE AS day, total_value,
       ROUND(total_value / LAG(total_value) OVER w - 1, 5)                      AS daily_return,
       MAX(total_value) OVER (ORDER BY recorded_at)                             AS running_peak,
       ROUND(1 - total_value / MAX(total_value) OVER (ORDER BY recorded_at), 5) AS drawdown,
       ROUND(AVG(total_value) OVER (ORDER BY recorded_at ROWS BETWEEN 4 PRECEDING AND CURRENT ROW), 2) AS moving_avg_5d
FROM (
    SELECT pr.recorded_at, pr.cash_balance + pr.invested_value AS total_value
    FROM portfolio_record pr
    JOIN backtest b          ON b.backtest_id = pr.backtest_id
    JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
    JOIN app_user u          ON u.user_id = b.user_id
    WHERE u.email = 'ali@example.com'                    -- CHANGE HERE
      AND ts.strategy_name = 'Moving Average Crossover'  -- CHANGE HERE
      AND b.start_date = '2025-01-06'                    -- CHANGE HERE
      AND b.end_date   = '2025-03-31'                    -- CHANGE HERE
) AS series
WINDOW w AS (ORDER BY recorded_at)
ORDER BY recorded_at;


-- Q47. Biggest movers of one trading day (LAG + RANK).
-- Only the day and the day before are read, then LAG supplies the previous close.
WITH two_days AS (
    SELECT listing_id, trading_date, close_price, volume,
           LAG(close_price) OVER (PARTITION BY listing_id ORDER BY trading_date) AS previous_close
    FROM market_data
    WHERE trading_date BETWEEN '2025-03-13' AND '2025-03-14'    -- CHANGE HERE (two consecutive trading days)
)
SELECT RANK() OVER (ORDER BY (close_price / previous_close - 1) DESC) AS rank_by_gain,
       il.listing_symbol, s.sector, previous_close, close_price,
       ROUND((close_price / previous_close - 1) * 100, 2) AS change_percent, volume
FROM two_days td
JOIN instrument_listing il ON il.listing_id = td.listing_id
JOIN stock s              ON s.stock_id = il.stock_id
WHERE td.trading_date = '2025-03-14'                             -- CHANGE HERE
ORDER BY rank_by_gain
LIMIT 10;


-- Q48. Rank every backtest within its strategy type and split them into quartiles
--      (RANK and NTILE with PARTITION BY).
SELECT ts.strategy_type, b.backtest_id, ts.strategy_name,
       ROUND(pm.metric_value, 4) AS total_return,
       RANK()     OVER (PARTITION BY ts.strategy_type ORDER BY pm.metric_value DESC) AS rank_in_type,
       NTILE(4)   OVER (PARTITION BY ts.strategy_type ORDER BY pm.metric_value DESC) AS quartile
FROM performance_metric pm
JOIN backtest b          ON b.backtest_id = pm.backtest_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
WHERE pm.metric_name = 'TOTAL_RETURN' AND pm.listing_id IS NULL
ORDER BY ts.strategy_type, rank_in_type, b.backtest_id;


-- Q49. The best backtest (by Sharpe ratio) of every user (ROW_NUMBER, top 1 per group).
SELECT full_name, strategy_name, backtest_id, ROUND(sharpe_ratio, 2) AS sharpe_ratio
FROM (
    SELECT u.full_name, ts.strategy_name, b.backtest_id, pm.metric_value AS sharpe_ratio,
           ROW_NUMBER() OVER (PARTITION BY u.user_id ORDER BY pm.metric_value DESC, b.backtest_id) AS rn
    FROM performance_metric pm
    JOIN backtest b          ON b.backtest_id = pm.backtest_id
    JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
    JOIN app_user u          ON u.user_id = b.user_id
    WHERE pm.metric_name = 'SHARPE_RATIO' AND pm.listing_id IS NULL
) ranked
WHERE rn = 1
ORDER BY sharpe_ratio DESC;


-- Q50. Cumulative trading costs of one backtest over time (running SUM).
SELECT t.execution_time::DATE AS day, il.listing_symbol, o.order_side, t.executed_quantity,
       t.transaction_cost,
       SUM(t.transaction_cost) OVER (ORDER BY t.execution_time, t.trade_id) AS cumulative_cost
FROM simulated_trade t
JOIN simulated_order o     ON o.order_id = t.order_id
JOIN trading_signal sig    ON sig.signal_id = o.signal_id
JOIN backtest b            ON b.backtest_id = sig.backtest_id
JOIN trading_strategy ts   ON ts.strategy_id = b.strategy_id
JOIN app_user u            ON u.user_id = b.user_id
JOIN instrument_listing il ON il.listing_id = sig.listing_id
WHERE u.email = 'ali@example.com'                    -- CHANGE HERE
  AND ts.strategy_name = 'Moving Average Crossover'  -- CHANGE HERE
  AND b.start_date = '2025-01-06'                    -- CHANGE HERE
  AND b.end_date   = '2025-03-31'                    -- CHANGE HERE
ORDER BY t.execution_time, t.trade_id;


-- =====================================================================
-- K. GROUPING WITH HAVING
-- =====================================================================

-- Q51. Strategy types with at least 5 completed backtests, ranked by average Sharpe ratio.
SELECT ts.strategy_type, COUNT(*) AS backtests,
       ROUND(AVG(pm.metric_value), 2) AS average_sharpe,
       ROUND(MIN(pm.metric_value), 2) AS worst_sharpe,
       ROUND(MAX(pm.metric_value), 2) AS best_sharpe
FROM performance_metric pm
JOIN backtest b          ON b.backtest_id = pm.backtest_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
WHERE pm.metric_name = 'SHARPE_RATIO' AND pm.listing_id IS NULL
GROUP BY ts.strategy_type
HAVING COUNT(*) >= 5
ORDER BY average_sharpe DESC;


-- Q52. Backtests with more than three risk breaches, by limit type.
SELECT rb.backtest_id, ts.strategy_name, rl.limit_type, COUNT(*) AS breaches,
       MAX(rb.observed_value) AS worst_value, rl.threshold_value
FROM risk_breach rb
JOIN risk_limit rl       ON rl.risk_limit_id = rb.risk_limit_id
JOIN backtest b          ON b.backtest_id = rb.backtest_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
GROUP BY rb.backtest_id, ts.strategy_name, rl.limit_type, rl.threshold_value
HAVING COUNT(*) > 3
ORDER BY breaches DESC, rb.backtest_id;


-- Q53. Stocks most often involved in position-allocation breaches (at least 3 times).
SELECT il.listing_symbol, s.sector, COUNT(*) AS breaches,
       ROUND(AVG(rb.observed_value), 4) AS average_share_of_portfolio
FROM risk_breach rb
JOIN instrument_listing il ON il.listing_id = rb.listing_id
JOIN stock s              ON s.stock_id = il.stock_id
GROUP BY il.listing_symbol, s.sector
HAVING COUNT(*) >= 3
ORDER BY breaches DESC, il.listing_symbol;


-- Q54. Users whose completed backtests lose money on average (at least 2 backtests).
SELECT u.full_name, COUNT(*) AS backtests, ROUND(AVG(pm.metric_value), 4) AS average_total_return
FROM performance_metric pm
JOIN backtest b ON b.backtest_id = pm.backtest_id
JOIN app_user u ON u.user_id = b.user_id
WHERE pm.metric_name = 'TOTAL_RETURN' AND pm.listing_id IS NULL
GROUP BY u.user_id, u.full_name
HAVING COUNT(*) >= 2 AND AVG(pm.metric_value) < 0
ORDER BY average_total_return;


-- =====================================================================
-- L. QUESTIONS FROM THE PROJECT PROPOSAL
-- =====================================================================

-- Q55. Maximum drawdown of every strategy across its backtests (proposal question 2).
SELECT ts.strategy_name, u.full_name AS owner, COUNT(*) AS backtests,
       ROUND(MAX(pm.metric_value), 4) AS worst_max_drawdown
FROM performance_metric pm
JOIN backtest b          ON b.backtest_id = pm.backtest_id
JOIN trading_strategy ts ON ts.strategy_id = b.strategy_id
JOIN app_user u          ON u.user_id = ts.user_id
WHERE pm.metric_name = 'MAX_DRAWDOWN' AND pm.listing_id IS NULL
GROUP BY ts.strategy_id, ts.strategy_name, u.full_name
ORDER BY worst_max_drawdown DESC, ts.strategy_name;


-- Q56. Position-allocation breaches together with the last trade in that stock before the
--      breach (proposal question 3; LATERAL subquery).
SELECT rb.breach_id, rb.backtest_id, il.listing_symbol, rb.observed_value, rl.threshold_value,
       rb.breach_time, last_trade.order_side AS last_trade_side, last_trade.execution_time AS last_trade_time,
       last_trade.executed_quantity
FROM risk_breach rb
JOIN risk_limit rl         ON rl.risk_limit_id = rb.risk_limit_id
JOIN instrument_listing il ON il.listing_id = rb.listing_id
LEFT JOIN LATERAL (
    SELECT o.order_side, t.execution_time, t.executed_quantity
    FROM simulated_trade t
    JOIN simulated_order o  ON o.order_id = t.order_id
    JOIN trading_signal sig ON sig.signal_id = o.signal_id
    WHERE sig.backtest_id = rb.backtest_id AND sig.listing_id = rb.listing_id
      AND t.execution_time <= rb.breach_time
    ORDER BY t.execution_time DESC
    LIMIT 1
) last_trade ON TRUE
ORDER BY rb.observed_value DESC
LIMIT 15;


-- Q57. Capital under simulation on each trading day of one month: number of backtests
--      running that day and their total portfolio value.
SELECT pr.recorded_at::DATE AS day, COUNT(*) AS running_backtests,
       ROUND(SUM(pr.cash_balance + pr.invested_value), 2) AS total_value
FROM portfolio_record pr
WHERE pr.recorded_at >= '2025-03-01' AND pr.recorded_at < '2025-04-01'    -- CHANGE HERE
GROUP BY pr.recorded_at::DATE
ORDER BY day;
