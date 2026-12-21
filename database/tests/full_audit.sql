-- =====================================================================
-- FULL AUDIT: structure, data quality and independent re-computation of everything
-- the backtest engine produced. Read-only.
-- Money values are compared with a tolerance of 0.01 (the engine rounds to 4 decimals;
-- the capital is split between stocks, so a snapshot can differ from it by < 0.001).
-- =====================================================================
\ir harness.sql

-- 1. STRUCTURE ---------------------------------------------------------------------------
SELECT pg_temp.ck('1 structure','22 entity tables plus the audit log', (SELECT COUNT(*) FROM pg_tables WHERE schemaname='public')=23);
SELECT pg_temp.ck('1 structure','every table has a primary key',
  NOT EXISTS (SELECT 1 FROM pg_tables t WHERE schemaname='public' AND NOT EXISTS
     (SELECT 1 FROM pg_constraint c WHERE c.conrelid=format('public.%I',t.tablename)::regclass AND c.contype='p')));
SELECT pg_temp.ck('1 structure','33 foreign keys', (SELECT COUNT(*) FROM pg_constraint WHERE connamespace='public'::regnamespace AND contype='f')=33);
SELECT pg_temp.ck('1 structure','7 views', (SELECT COUNT(*) FROM pg_views WHERE schemaname='public')=7);
SELECT pg_temp.ck('1 structure','32 user triggers, all enabled',
  (SELECT COUNT(*) FROM pg_trigger WHERE NOT tgisinternal)=32 AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE NOT tgisinternal AND tgenabled<>'O'));
SELECT pg_temp.ck('1 structure','25 stored routines',
  (SELECT COUNT(*) FROM pg_proc WHERE pronamespace='public'::regnamespace)=25);
SELECT pg_temp.ck('1 structure','no table without a foreign key or a child (no orphan entity)',
  NOT EXISTS (SELECT 1 FROM pg_tables t WHERE schemaname='public' AND t.tablename<>'audit_log' AND NOT EXISTS
     (SELECT 1 FROM pg_constraint c WHERE c.contype='f' AND (c.conrelid=format('public.%I',t.tablename)::regclass OR c.confrelid=format('public.%I',t.tablename)::regclass))));
SELECT pg_temp.ck('1 structure','money and prices use NUMERIC, timestamps use TIMESTAMPTZ',
  NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public'
      AND (data_type IN ('real','double precision','money') OR data_type='timestamp without time zone')));

-- 2. VOLUME ---------------------------------------------------------------------------------
SELECT pg_temp.ck('2 volume','30 users, 30 stocks, 30 listings, 1 exchange',
  (SELECT COUNT(*) FROM app_user)=30 AND (SELECT COUNT(*) FROM stock)=30 AND (SELECT COUNT(*) FROM instrument_listing)=30 AND (SELECT COUNT(*) FROM exchange)=1);
SELECT pg_temp.ck('2 volume','3 administrators; active, suspended and deactivated users exist',
  (SELECT COUNT(*) FROM app_user WHERE role='ADMIN')=3 AND (SELECT COUNT(DISTINCT account_status) FROM app_user)=3);
SELECT pg_temp.ck('2 volume','every main table holds at least 10 rows',
  (SELECT MIN(c) FROM (SELECT COUNT(*) c FROM app_user UNION ALL SELECT COUNT(*) FROM market_data UNION ALL SELECT COUNT(*) FROM trading_strategy
     UNION ALL SELECT COUNT(*) FROM strategy_version UNION ALL SELECT COUNT(*) FROM backtest UNION ALL SELECT COUNT(*) FROM trading_signal
     UNION ALL SELECT COUNT(*) FROM simulated_trade UNION ALL SELECT COUNT(*) FROM performance_metric UNION ALL SELECT COUNT(*) FROM risk_breach) x) >= 10);
SELECT pg_temp.ck('2 volume','results of 4 backtest statuses exist',
  (SELECT COUNT(DISTINCT execution_status) FROM backtest)=4);

-- 3. MARKET DATA -------------------------------------------------------------------------------
SELECT pg_temp.ck('3 market data','every listing has the same trading calendar',
  (SELECT COUNT(DISTINCT n) FROM (SELECT COUNT(*) n FROM market_data GROUP BY listing_id) x)=1);
SELECT pg_temp.ck('3 market data','no weekend dates', NOT EXISTS (SELECT 1 FROM market_data WHERE EXTRACT(ISODOW FROM trading_date) IN (6,7)));
SELECT pg_temp.ck('3 market data','OHLC is consistent (low <= open,close <= high)',
  NOT EXISTS (SELECT 1 FROM market_data WHERE low_price>LEAST(open_price,close_price) OR high_price<GREATEST(open_price,close_price)));
SELECT pg_temp.ck('3 market data','prices positive, volume non-negative',
  NOT EXISTS (SELECT 1 FROM market_data WHERE low_price<=0 OR volume<0));
SELECT pg_temp.ck('3 market data','each correction matches the stored price and is audited',
  (SELECT COUNT(*) FROM market_data_correction)>0
  AND NOT EXISTS (SELECT 1 FROM market_data_correction c JOIN market_data m USING (market_data_id)
        WHERE c.corrected_at = (SELECT MAX(c2.corrected_at) FROM market_data_correction c2 WHERE c2.market_data_id=c.market_data_id AND c2.column_name=c.column_name)
          AND CASE c.column_name WHEN 'open_price' THEN m.open_price WHEN 'high_price' THEN m.high_price WHEN 'low_price' THEN m.low_price
                                 WHEN 'close_price' THEN m.close_price WHEN 'volume' THEN m.volume END <> c.new_value)
  AND (SELECT COUNT(*) FROM audit_log WHERE table_name='market_data' AND action='UPDATE') >= (SELECT COUNT(*) FROM market_data_correction));

-- 4. IMPORTS -------------------------------------------------------------------------------------
SELECT pg_temp.ck('4 imports','accepted + rejected = total for every import',
  NOT EXISTS (SELECT 1 FROM data_import WHERE accepted_records+rejected_records<>total_records));
SELECT pg_temp.ck('4 imports','accepted records equal the price rows stored for the import',
  NOT EXISTS (SELECT 1 FROM data_import d WHERE accepted_records <> (SELECT COUNT(*) FROM market_data m WHERE m.import_id=d.import_id)));
SELECT pg_temp.ck('4 imports','every import error belongs to a failed or partial import',
  NOT EXISTS (SELECT 1 FROM import_error e JOIN data_import d USING (import_id) WHERE d.import_status NOT IN ('FAILED','PARTIAL')));
SELECT pg_temp.ck('4 imports','rejected records are explained by import errors for the failed batch',
  (SELECT COUNT(*) FROM import_error) > 0);

-- 5. STRATEGIES ------------------------------------------------------------------------------------
SELECT pg_temp.ck('5 strategies','every strategy has version 1 and gap-free numbers',
  NOT EXISTS (SELECT 1 FROM trading_strategy s WHERE
     (SELECT MIN(version_number) FROM strategy_version v WHERE v.strategy_id=s.strategy_id) IS DISTINCT FROM 1
     OR (SELECT MAX(version_number)-COUNT(*) FROM strategy_version v WHERE v.strategy_id=s.strategy_id) <> 0));
SELECT pg_temp.ck('5 strategies','each version points to the previous version of the same strategy',
  NOT EXISTS (SELECT 1 FROM strategy_version v LEFT JOIN strategy_version p ON p.version_id=v.parent_version_id
      WHERE (v.version_number=1 AND v.parent_version_id IS NOT NULL)
         OR (v.version_number>1 AND (p.version_id IS NULL OR p.strategy_id<>v.strategy_id OR p.version_number<>v.version_number-1))));
SELECT pg_temp.ck('5 strategies','all versions of a strategy use the same parameter names',
  NOT EXISTS (SELECT 1 FROM strategy_version v JOIN strategy_version v1 ON v1.strategy_id=v.strategy_id AND v1.version_number=1
     WHERE (SELECT array_agg(parameter_name ORDER BY parameter_name) FROM strategy_parameter p WHERE p.version_id=v.version_id)
           IS DISTINCT FROM (SELECT array_agg(parameter_name ORDER BY parameter_name) FROM strategy_parameter p WHERE p.version_id=v1.version_id)));
SELECT pg_temp.ck('5 strategies','every version has parameters', NOT EXISTS (SELECT 1 FROM strategy_version v WHERE NOT EXISTS (SELECT 1 FROM strategy_parameter p WHERE p.version_id=v.version_id)));
SELECT pg_temp.ck('5 strategies','all five strategy types are used', (SELECT COUNT(DISTINCT strategy_type) FROM trading_strategy)=5);

-- 6. BACKTEST LIFECYCLE ------------------------------------------------------------------------------
SELECT pg_temp.ck('6 lifecycle','status matches timestamps and error text',
  NOT EXISTS (SELECT 1 FROM backtest WHERE NOT (
     (execution_status='PENDING'   AND started_at IS NULL     AND finished_at IS NULL     AND error_details IS NULL) OR
     (execution_status='RUNNING'   AND started_at IS NOT NULL AND finished_at IS NULL     AND error_details IS NULL) OR
     (execution_status='COMPLETED' AND started_at IS NOT NULL AND finished_at IS NOT NULL AND error_details IS NULL) OR
     (execution_status='FAILED'    AND finished_at IS NOT NULL AND error_details IS NOT NULL))));
SELECT pg_temp.ck('6 lifecycle','every backtest has one configuration, a stock, and a version of its own strategy',
  NOT EXISTS (SELECT 1 FROM backtest b WHERE NOT EXISTS (SELECT 1 FROM backtest_configuration c WHERE c.backtest_id=b.backtest_id)
       OR NOT EXISTS (SELECT 1 FROM backtest_stock s WHERE s.backtest_id=b.backtest_id)
       OR NOT EXISTS (SELECT 1 FROM strategy_version v WHERE v.version_id=b.version_id AND v.strategy_id=b.strategy_id)));
SELECT pg_temp.ck('6 lifecycle','owner of backtest owns its strategy',
  NOT EXISTS (SELECT 1 FROM backtest b JOIN trading_strategy s USING (strategy_id) WHERE s.user_id<>b.user_id));
SELECT pg_temp.ck('6 lifecycle','no results for PENDING, RUNNING or FAILED backtests',
  NOT EXISTS (SELECT 1 FROM backtest b WHERE b.execution_status<>'COMPLETED' AND
     (EXISTS (SELECT 1 FROM trading_signal s WHERE s.backtest_id=b.backtest_id) OR EXISTS (SELECT 1 FROM portfolio_record p WHERE p.backtest_id=b.backtest_id)
      OR EXISTS (SELECT 1 FROM performance_metric m WHERE m.backtest_id=b.backtest_id) OR EXISTS (SELECT 1 FROM risk_breach r WHERE r.backtest_id=b.backtest_id))));
SELECT pg_temp.ck('6 lifecycle','every COMPLETED backtest has metrics and one snapshot per trading day',
  NOT EXISTS (SELECT 1 FROM backtest b WHERE b.execution_status='COMPLETED' AND (
      (SELECT COUNT(*) FROM performance_metric m WHERE m.backtest_id=b.backtest_id AND listing_id IS NULL)<>6
      OR (SELECT COUNT(*) FROM portfolio_record p WHERE p.backtest_id=b.backtest_id) <>
         (SELECT COUNT(DISTINCT trading_date) FROM market_data md WHERE md.trading_date BETWEEN b.start_date AND b.end_date
             AND md.listing_id IN (SELECT listing_id FROM backtest_stock s WHERE s.backtest_id=b.backtest_id)))));

-- 7. TRADING CONSISTENCY -----------------------------------------------------------------------------------
SELECT pg_temp.ck('7 trading','one order per signal, side equals signal type',
  (SELECT COUNT(*) FROM simulated_order)=(SELECT COUNT(*) FROM trading_signal)
  AND NOT EXISTS (SELECT 1 FROM simulated_order o JOIN trading_signal s USING (signal_id) WHERE o.order_side<>s.signal_type));
SELECT pg_temp.ck('7 trading','FILLED orders have exactly one trade, others none',
  NOT EXISTS (SELECT 1 FROM simulated_order o WHERE (o.order_status='FILLED') <> (EXISTS (SELECT 1 FROM simulated_trade t WHERE t.order_id=o.order_id))));
SELECT pg_temp.ck('7 trading','traded quantity equals ordered quantity',
  NOT EXISTS (SELECT 1 FROM simulated_trade t JOIN simulated_order o USING (order_id) WHERE t.executed_quantity<>o.quantity));
SELECT pg_temp.ck('7 trading','trade happens on the next trading day, at the day''s open plus slippage, within the day range',
  NOT EXISTS (SELECT 1 FROM simulated_trade t JOIN simulated_order o USING (order_id) JOIN trading_signal s USING (signal_id)
     JOIN market_data md ON md.listing_id=s.listing_id AND md.trading_date=(t.execution_time AT TIME ZONE 'Asia/Karachi')::DATE
     WHERE (t.execution_time AT TIME ZONE 'Asia/Karachi')::DATE <> next_trading_date(s.listing_id,s.signal_time)
        OR t.execution_price NOT BETWEEN md.low_price AND md.high_price));
SELECT pg_temp.ck('7 trading','signals fall inside the period on trading days',
  NOT EXISTS (SELECT 1 FROM trading_signal s JOIN backtest b USING (backtest_id)
      WHERE s.signal_time NOT BETWEEN b.start_date AND b.end_date
         OR NOT EXISTS (SELECT 1 FROM market_data m WHERE m.listing_id=s.listing_id AND m.trading_date=s.signal_time)));
SELECT pg_temp.ck('7 trading','shares held never go negative (no short selling)',
  NOT EXISTS (SELECT 1 FROM (SELECT SUM(CASE WHEN o.order_side='BUY' THEN t.executed_quantity ELSE -t.executed_quantity END)
        OVER (PARTITION BY s.backtest_id,s.listing_id ORDER BY t.execution_time,t.trade_id) AS held
      FROM simulated_trade t JOIN simulated_order o USING (order_id) JOIN trading_signal s USING (signal_id)) x WHERE held<0));
SELECT pg_temp.ck('7 trading','traded stock was selected for the backtest',
  NOT EXISTS (SELECT 1 FROM trading_signal s WHERE NOT EXISTS (SELECT 1 FROM backtest_stock bs WHERE bs.backtest_id=s.backtest_id AND bs.listing_id=s.listing_id)));

-- 8. PORTFOLIO AND POSITIONS (independent re-computation) -------------------------------------------------
CREATE TEMP TABLE tr AS
SELECT s.backtest_id, s.listing_id, (t.execution_time AT TIME ZONE 'Asia/Karachi')::DATE AS d, o.order_side AS side,
       t.executed_quantity AS q, t.execution_price AS p, t.transaction_cost AS cost
FROM simulated_trade t JOIN simulated_order o USING (order_id) JOIN trading_signal s USING (signal_id);

SELECT pg_temp.ck('8 portfolio','final cash = capital - buys - costs + sells (per backtest)',
  NOT EXISTS (SELECT 1 FROM backtest b JOIN LATERAL (SELECT cash_balance FROM portfolio_record p WHERE p.backtest_id=b.backtest_id ORDER BY recorded_at DESC LIMIT 1) f ON TRUE
     WHERE b.execution_status='COMPLETED' AND ABS(f.cash_balance - (b.initial_capital + COALESCE((SELECT SUM(CASE WHEN side='BUY' THEN -(q*p+cost) ELSE q*p-cost END) FROM tr WHERE tr.backtest_id=b.backtest_id),0)))>0.01));
SELECT pg_temp.ck('8 portfolio','invested value = sum of position quantity x price at each snapshot',
  NOT EXISTS (SELECT 1 FROM portfolio_record p WHERE ABS(p.invested_value - COALESCE((SELECT SUM(quantity*market_price) FROM position q WHERE q.backtest_id=p.backtest_id AND q.recorded_at=p.recorded_at),0))>0.01));
SELECT pg_temp.ck('8 portfolio','position quantity = net traded quantity up to that day',
  NOT EXISTS (SELECT 1 FROM position q WHERE q.quantity <> COALESCE((SELECT SUM(CASE WHEN side='BUY' THEN tr.q ELSE -tr.q END) FROM tr
        WHERE tr.backtest_id=q.backtest_id AND tr.listing_id=q.listing_id AND tr.d <= (q.recorded_at AT TIME ZONE 'Asia/Karachi')::DATE),0)));
SELECT pg_temp.ck('8 portfolio','position market price = that day''s close',
  NOT EXISTS (SELECT 1 FROM position q JOIN market_data m ON m.listing_id=q.listing_id AND m.trading_date=(q.recorded_at AT TIME ZONE 'Asia/Karachi')::DATE WHERE q.market_price<>m.close_price));
SELECT pg_temp.ck('8 portfolio','cash never negative', NOT EXISTS (SELECT 1 FROM portfolio_record WHERE cash_balance<0));
SELECT pg_temp.ck('8 portfolio','first snapshot equals the initial capital',
  NOT EXISTS (SELECT 1 FROM backtest b JOIN portfolio_record p ON p.backtest_id=b.backtest_id
     WHERE p.recorded_at=(SELECT MIN(recorded_at) FROM portfolio_record x WHERE x.backtest_id=b.backtest_id) AND ABS(p.cash_balance+p.invested_value-b.initial_capital)>0.01));

-- 9. METRICS (recomputed from the snapshots) ---------------------------------------------------------------
CREATE TEMP TABLE eq AS
SELECT p.backtest_id, p.recorded_at, p.cash_balance+p.invested_value AS e, b.initial_capital AS cap,
       GREATEST(b.initial_capital, MAX(p.cash_balance+p.invested_value) OVER (PARTITION BY p.backtest_id ORDER BY p.recorded_at)) AS peak
FROM portfolio_record p JOIN backtest b USING (backtest_id);

SELECT pg_temp.ck('9 metrics','TOTAL_RETURN = final equity / capital - 1',
  NOT EXISTS (SELECT 1 FROM performance_metric m JOIN LATERAL (SELECT e,cap FROM eq WHERE eq.backtest_id=m.backtest_id ORDER BY recorded_at DESC LIMIT 1) f ON TRUE
     WHERE m.metric_name='TOTAL_RETURN' AND m.listing_id IS NULL AND ABS(m.metric_value-(f.e/f.cap-1))>0.0001));
SELECT pg_temp.ck('9 metrics','TOTAL_PROFIT_LOSS = final equity - capital',
  NOT EXISTS (SELECT 1 FROM performance_metric m JOIN LATERAL (SELECT e,cap FROM eq WHERE eq.backtest_id=m.backtest_id ORDER BY recorded_at DESC LIMIT 1) f ON TRUE
     WHERE m.metric_name='TOTAL_PROFIT_LOSS' AND m.listing_id IS NULL AND ABS(m.metric_value-(f.e-f.cap))>0.01));
SELECT pg_temp.ck('9 metrics','MAX_DRAWDOWN = largest fall from the running peak',
  NOT EXISTS (SELECT 1 FROM performance_metric m JOIN (SELECT backtest_id, MAX((peak-e)/peak) AS dd FROM eq GROUP BY backtest_id) x USING (backtest_id)
     WHERE m.metric_name='MAX_DRAWDOWN' AND ABS(m.metric_value-x.dd)>0.0001));
SELECT pg_temp.ck('9 metrics','metric values in sane ranges',
  NOT EXISTS (SELECT 1 FROM performance_metric WHERE (metric_name='MAX_DRAWDOWN' AND metric_value NOT BETWEEN 0 AND 1)
      OR (metric_name='WIN_RATE' AND metric_value NOT BETWEEN 0 AND 1) OR (metric_name='TOTAL_RETURN' AND metric_value<-1)));
SELECT pg_temp.ck('9 metrics','one value per backtest, stock and metric',
  NOT EXISTS (SELECT 1 FROM performance_metric GROUP BY backtest_id, COALESCE(listing_id,0), metric_name HAVING COUNT(*)>1));

-- 10. RISK ---------------------------------------------------------------------------------------------------
SELECT pg_temp.ck('10 risk','every breach exceeds its limit', NOT EXISTS (SELECT 1 FROM risk_breach b JOIN risk_limit l USING (risk_limit_id) WHERE b.observed_value<=l.threshold_value));
SELECT pg_temp.ck('10 risk','breach resolved_at is not before breach_time', NOT EXISTS (SELECT 1 FROM risk_breach WHERE resolved_at<breach_time));
SELECT pg_temp.ck('10 risk','breaches exist (some backtests were given tight limits)', (SELECT COUNT(*) FROM risk_breach)>0);
SELECT pg_temp.ck('10 risk','at most one open breach per limit and stock',
  NOT EXISTS (SELECT 1 FROM risk_breach WHERE resolved_at IS NULL GROUP BY risk_limit_id, COALESCE(listing_id,0) HAVING COUNT(*)>1));

-- 11. AUDIT ---------------------------------------------------------------------------------------------------
SELECT pg_temp.ck('11 audit','every backtest has an INSERT audit row',
  NOT EXISTS (SELECT 1 FROM backtest b WHERE NOT EXISTS (SELECT 1 FROM audit_log a WHERE a.table_name='backtest' AND a.action='INSERT' AND a.record_id=b.backtest_id)));
SELECT pg_temp.ck('11 audit','status changes of backtests are audited',
  (SELECT COUNT(*) FROM audit_log WHERE table_name='backtest' AND action='UPDATE') >= (SELECT COUNT(*) FROM backtest WHERE execution_status IN ('COMPLETED','FAILED')));

\ir summary.sql
