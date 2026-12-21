-- =====================================================================
-- INDEXES WITH EXPLAIN EVIDENCE
-- Run after the simulation data is loaded. Each index is shown with the plan and
-- the real run time BEFORE and AFTER it exists, using EXPLAIN (ANALYZE, BUFFERS).
-- Plans and timings vary slightly from run to run; the plan SHAPE (Seq Scan versus
-- Index / Bitmap Scan) and the number of buffers read are what matter.
-- =====================================================================

-- Fresh statistics, so the planner knows the real table sizes
ANALYZE market_data;
ANALYZE portfolio_record;

-- ---------------------------------------------------------------------
-- INDEX 1: market_data (trading_date)
-- Query pattern: the market on one day (Q47 "biggest movers"). The existing unique index
-- is on (listing_id, trading_date), which starts with listing_id, so it cannot be used
-- to find one date across all stocks.
-- ---------------------------------------------------------------------
SELECT '--- INDEX 1, BEFORE' AS step;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT listing_id, close_price, volume
FROM market_data
WHERE trading_date = DATE '2025-03-14';

CREATE INDEX idx_market_data_trading_date ON market_data (trading_date);
ANALYZE market_data;

SELECT '--- INDEX 1, AFTER' AS step;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT listing_id, close_price, volume
FROM market_data
WHERE trading_date = DATE '2025-03-14';

-- ---------------------------------------------------------------------
-- INDEX 2: portfolio_record (recorded_at)
-- Query pattern: the total value of all backtests over a month (Q57). The existing
-- unique index is on (backtest_id, recorded_at), so a date range across all backtests
-- cannot use it.
-- ---------------------------------------------------------------------
SELECT '--- INDEX 2, BEFORE' AS step;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT recorded_at::DATE AS day, COUNT(*), SUM(cash_balance + invested_value)
FROM portfolio_record
WHERE recorded_at >= TIMESTAMPTZ '2025-03-03 00:00+05' AND recorded_at < TIMESTAMPTZ '2025-03-06 00:00+05'
GROUP BY recorded_at::DATE;

CREATE INDEX idx_portfolio_record_recorded_at ON portfolio_record (recorded_at);
ANALYZE portfolio_record;

SELECT '--- INDEX 2, AFTER' AS step;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT recorded_at::DATE AS day, COUNT(*), SUM(cash_balance + invested_value)
FROM portfolio_record
WHERE recorded_at >= TIMESTAMPTZ '2025-03-03 00:00+05' AND recorded_at < TIMESTAMPTZ '2025-03-06 00:00+05'
GROUP BY recorded_at::DATE;
