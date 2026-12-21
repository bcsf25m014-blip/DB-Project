-- =====================================================================
-- SIMULATION DATA
-- Run after 01, 02 and 03. Nothing here is typed in:
-- every backtest is created with submit_backtest() and executed by run_backtest(), so the
-- signals, orders, trades, daily portfolio snapshots, risk breaches and performance
-- metrics are all produced by the engine from the stored prices.
-- =====================================================================

BEGIN;

-- 1. Corrections of stored prices, made by administrators through the supported routine

DO $$
DECLARE
    v_md    BIGINT;
    v_adm   BIGINT;
    v_old   NUMERIC;
    r       RECORD;
BEGIN
    FOR r IN
        SELECT * FROM (VALUES
            ('HBL',    DATE '2025-01-15', 'volume',      'admin@example.com', 'Volume restated by the exchange'),
            ('MEBL',   DATE '2025-01-22', 'close_price', 'admin@example.com', 'Closing price corrected after a vendor error'),
            ('OGDC',   DATE '2025-02-12', 'volume',      'hira@example.com',  'Volume restated by the exchange'),
            ('LUCK',   DATE '2025-02-19', 'close_price', 'hira@example.com',  'Closing price corrected after a vendor error'),
            ('SYS',    DATE '2025-03-05', 'volume',      'admin@example.com', 'Volume restated by the exchange'),
            ('FFC',    DATE '2025-03-12', 'close_price', 'bilal@example.com', 'Closing price corrected after a vendor error'),
            ('HUBC',   DATE '2025-04-09', 'volume',      'bilal@example.com', 'Volume restated by the exchange'),
            ('PSO',    DATE '2025-05-14', 'close_price', 'admin@example.com', 'Closing price corrected after a vendor error')
        ) AS c(symbol, trading_date, column_name, admin_email, reason)
    LOOP
        SELECT m.market_data_id INTO v_md
        FROM market_data m JOIN instrument_listing il USING (listing_id)
        WHERE il.listing_symbol = r.symbol AND m.trading_date = r.trading_date;
        SELECT user_id INTO v_adm FROM app_user WHERE email = r.admin_email;
        IF r.column_name = 'volume' THEN
            SELECT volume INTO v_old FROM market_data WHERE market_data_id = v_md;
            CALL correct_market_data(v_md, v_adm, 'volume', ROUND(v_old * 1.1), r.reason);
        ELSE
            SELECT ROUND((low_price + high_price) / 2, 4) INTO v_old FROM market_data WHERE market_data_id = v_md;
            CALL correct_market_data(v_md, v_adm, 'close_price', v_old, r.reason);
        END IF;
    END LOOP;
END $$;

-- 2. The backtests: requested, then executed by the engine

CREATE TEMP TABLE sim_plan (
    seq INTEGER, email TEXT, strategy_name TEXT, version_number INTEGER,
    start_date DATE, end_date DATE, capital NUMERIC, symbols TEXT[],
    cost_rate NUMERIC, slippage NUMERIC, tight_limits BOOLEAN, action TEXT);

INSERT INTO sim_plan VALUES
        (1, 'ali@example.com', 'Moving Average Crossover', NULL, DATE '2025-01-06', DATE '2025-03-31', 500000, ARRAY['HBL','MEBL','MCB'], 0.001, 0.0005, FALSE, 'RUN'),
        (2, 'ahmed@example.com', 'RSI Reversal', NULL, DATE '2025-02-03', DATE '2025-05-30', 1000000, ARRAY['PSO','MARI','LUCK','DGKC'], 0.0015, 0.001, TRUE, 'RUN'),
        (3, 'ahmed@example.com', 'RSI Reversal', 1, DATE '2025-02-03', DATE '2025-05-30', 1000000, ARRAY['PSO','MARI','LUCK','DGKC'], 0.0015, 0.001, TRUE, 'RUN'),
        (4, 'sara@example.com', 'Momentum Breakout', NULL, DATE '2025-03-03', DATE '2025-06-27', 1500000, ARRAY['EFERT','ENGROH','HUBC','KAPCO','SYS'], 0.0005, 0.0005, FALSE, 'RUN'),
        (5, 'sara@example.com', 'Momentum Breakout', 2, DATE '2025-03-03', DATE '2025-06-27', 1500000, ARRAY['EFERT','ENGROH','HUBC','KAPCO','SYS'], 0.0005, 0.0005, FALSE, 'RUN'),
        (6, 'usman@example.com', 'Mean Reversion', NULL, DATE '2025-01-06', DATE '2025-06-27', 2000000, ARRAY['ILP','NML','SEARL'], 0.001, 0.001, FALSE, 'RUN'),
        (7, 'hira@example.com', 'Trend Following', NULL, DATE '2025-01-06', DATE '2025-03-31', 2500000, ARRAY['ICI','PTC','HBL','MEBL'], 0.0015, 0.0005, FALSE, 'RUN'),
        (8, 'hira@example.com', 'Trend Following', 1, DATE '2025-01-06', DATE '2025-03-31', 2500000, ARRAY['ICI','PTC','HBL','MEBL'], 0.0015, 0.0005, FALSE, 'RUN'),
        (9, 'bilal@example.com', 'Moving Average Crossover', NULL, DATE '2025-02-03', DATE '2025-05-30', 5000000, ARRAY['OGDC','PPL','PSO','MARI','LUCK'], 0.0005, 0.001, TRUE, 'RUN'),
        (10, 'bilal@example.com', 'Moving Average Crossover', 2, DATE '2025-02-03', DATE '2025-05-30', 5000000, ARRAY['OGDC','PPL','PSO','MARI','LUCK'], 0.0005, 0.001, TRUE, 'RUN'),
        (11, 'ayesha@example.com', 'RSI Reversal', NULL, DATE '2025-03-03', DATE '2025-06-27', 500000, ARRAY['FCCL','FFC','EFERT'], 0.001, 0.0005, FALSE, 'RUN'),
        (12, 'zain@example.com', 'Momentum Breakout', NULL, DATE '2025-01-06', DATE '2025-06-27', 1000000, ARRAY['TRG','NETSOL','ILP','NML'], 0.0015, 0.001, FALSE, 'RUN'),
        (13, 'zain@example.com', 'Momentum Breakout', 1, DATE '2025-01-06', DATE '2025-06-27', 1000000, ARRAY['TRG','NETSOL','ILP','NML'], 0.0015, 0.001, FALSE, 'RUN'),
        (14, 'fatima@example.com', 'Mean Reversion', NULL, DATE '2025-01-06', DATE '2025-03-31', 1500000, ARRAY['NESTLE','COLG','ICI','PTC','HBL'], 0.0005, 0.0005, FALSE, 'RUN'),
        (15, 'fatima@example.com', 'Mean Reversion', 2, DATE '2025-01-06', DATE '2025-03-31', 1500000, ARRAY['NESTLE','COLG','ICI','PTC','HBL'], 0.0005, 0.0005, FALSE, 'RUN'),
        (16, 'hamza@example.com', 'Trend Following', NULL, DATE '2025-02-03', DATE '2025-05-30', 2000000, ARRAY['UBL','BAFL','OGDC'], 0.001, 0.001, TRUE, 'RUN'),
        (17, 'mariam@example.com', 'Moving Average Crossover', NULL, DATE '2025-03-03', DATE '2025-06-27', 2500000, ARRAY['DGKC','MLCF','FCCL','FFC'], 0.0015, 0.0005, FALSE, 'RUN'),
        (18, 'mariam@example.com', 'Moving Average Crossover', 1, DATE '2025-03-03', DATE '2025-06-27', 2500000, ARRAY['DGKC','MLCF','FCCL','FFC'], 0.0015, 0.0005, FALSE, 'RUN'),
        (19, 'omar@example.com', 'RSI Reversal', NULL, DATE '2025-01-06', DATE '2025-06-27', 5000000, ARRAY['KAPCO','SYS','TRG','NETSOL','ILP'], 0.0005, 0.001, FALSE, 'RUN'),
        (20, 'omar@example.com', 'RSI Reversal', 2, DATE '2025-01-06', DATE '2025-06-27', 5000000, ARRAY['KAPCO','SYS','TRG','NETSOL','ILP'], 0.0005, 0.001, FALSE, 'RUN'),
        (21, 'noor@example.com', 'Momentum Breakout', NULL, DATE '2025-01-06', DATE '2025-03-31', 500000, ARRAY['INDU','MTL','NESTLE'], 0.001, 0.0005, FALSE, 'RUN'),
        (22, 'taha@example.com', 'Mean Reversion', NULL, DATE '2025-02-03', DATE '2025-05-30', 1000000, ARRAY['MEBL','MCB','UBL','BAFL'], 0.0015, 0.001, TRUE, 'RUN'),
        (23, 'taha@example.com', 'Mean Reversion', 1, DATE '2025-02-03', DATE '2025-05-30', 1000000, ARRAY['MEBL','MCB','UBL','BAFL'], 0.0015, 0.001, TRUE, 'RUN'),
        (24, 'iqra@example.com', 'Trend Following', NULL, DATE '2025-03-03', DATE '2025-06-27', 1500000, ARRAY['MARI','LUCK','DGKC','MLCF','FCCL'], 0.0005, 0.0005, FALSE, 'RUN'),
        (25, 'iqra@example.com', 'Trend Following', 2, DATE '2025-03-03', DATE '2025-06-27', 1500000, ARRAY['MARI','LUCK','DGKC','MLCF','FCCL'], 0.0005, 0.0005, FALSE, 'RUN'),
        (26, 'saad@example.com', 'Moving Average Crossover', NULL, DATE '2025-01-06', DATE '2025-06-27', 2000000, ARRAY['ENGROH','HUBC','KAPCO'], 0.001, 0.001, FALSE, 'RUN'),
        (27, 'rabia@example.com', 'RSI Reversal', NULL, DATE '2025-01-06', DATE '2025-03-31', 2500000, ARRAY['NML','SEARL','INDU','MTL'], 0.0015, 0.0005, FALSE, 'RUN'),
        (28, 'rabia@example.com', 'RSI Reversal', 1, DATE '2025-01-06', DATE '2025-03-31', 2500000, ARRAY['NML','SEARL','INDU','MTL'], 0.0015, 0.0005, FALSE, 'RUN'),
        (29, 'danish@example.com', 'Momentum Breakout', NULL, DATE '2025-02-03', DATE '2025-05-30', 5000000, ARRAY['PTC','HBL','MEBL','MCB','UBL'], 0.0005, 0.001, TRUE, 'RUN'),
        (30, 'danish@example.com', 'Momentum Breakout', 2, DATE '2025-02-03', DATE '2025-05-30', 5000000, ARRAY['PTC','HBL','MEBL','MCB','UBL'], 0.0005, 0.001, TRUE, 'RUN'),
        (31, 'hina@example.com', 'Mean Reversion', NULL, DATE '2025-03-03', DATE '2025-06-27', 500000, ARRAY['PPL','PSO','MARI'], 0.001, 0.0005, FALSE, 'RUN'),
        (32, 'faisal@example.com', 'Trend Following', NULL, DATE '2025-01-06', DATE '2025-06-27', 1000000, ARRAY['FFC','EFERT','ENGROH','HUBC'], 0.0015, 0.001, FALSE, 'RUN'),
        (33, 'faisal@example.com', 'Trend Following', 1, DATE '2025-01-06', DATE '2025-06-27', 1000000, ARRAY['FFC','EFERT','ENGROH','HUBC'], 0.0015, 0.001, FALSE, 'RUN'),
        (34, 'maham@example.com', 'Moving Average Crossover', NULL, DATE '2025-01-06', DATE '2025-03-31', 1500000, ARRAY['NETSOL','ILP','NML','SEARL','INDU'], 0.0005, 0.0005, FALSE, 'RUN'),
        (35, 'maham@example.com', 'Moving Average Crossover', 2, DATE '2025-01-06', DATE '2025-03-31', 1500000, ARRAY['NETSOL','ILP','NML','SEARL','INDU'], 0.0005, 0.0005, FALSE, 'RUN'),
        (36, 'junaid@example.com', 'RSI Reversal', NULL, DATE '2025-02-03', DATE '2025-05-30', 2000000, ARRAY['COLG','ICI','PTC'], 0.001, 0.001, TRUE, 'RUN'),
        (37, 'sana@example.com', 'Momentum Breakout', NULL, DATE '2025-03-03', DATE '2025-06-27', 2500000, ARRAY['BAFL','OGDC','PPL','PSO'], 0.0015, 0.0005, FALSE, 'RUN'),
        (38, 'sana@example.com', 'Momentum Breakout', 1, DATE '2025-03-03', DATE '2025-06-27', 2500000, ARRAY['BAFL','OGDC','PPL','PSO'], 0.0015, 0.0005, FALSE, 'RUN'),
        (39, 'laiba@example.com', 'Trend Following', NULL, DATE '2025-01-06', DATE '2025-06-27', 5000000, ARRAY['MLCF','FCCL','FFC','EFERT','ENGROH'], 0.0005, 0.001, FALSE, 'RUN'),
        (40, 'adeel@example.com', 'Moving Average Crossover', NULL, DATE '2025-01-06', DATE '2025-03-31', 500000, ARRAY['SYS','TRG','NETSOL'], 0.001, 0.0005, FALSE, 'RUN'),
        (41, 'adeel@example.com', 'Moving Average Crossover', 1, DATE '2025-01-06', DATE '2025-03-31', 500000, ARRAY['SYS','TRG','NETSOL'], 0.001, 0.0005, FALSE, 'RUN'),
        (42, 'amna@example.com', 'Mean Reversion', NULL, DATE '2025-02-03', DATE '2025-05-30', 1000000, ARRAY['MTL','NESTLE','COLG','ICI'], 0.0015, 0.001, TRUE, 'RUN'),
        (43, 'amna@example.com', 'Mean Reversion', 1, DATE '2025-02-03', DATE '2025-05-30', 1000000, ARRAY['MTL','NESTLE','COLG','ICI'], 0.0015, 0.001, TRUE, 'RUN'),
        (44, 'ali@example.com', 'RSI Reversal', NULL, DATE '2025-03-03', DATE '2025-06-27', 1500000, ARRAY['MCB','UBL','BAFL','OGDC','PPL'], 0.0005, 0.0005, FALSE, 'RUN'),
        (45, 'ali@example.com', 'RSI Reversal', 2, DATE '2025-03-03', DATE '2025-06-27', 1500000, ARRAY['MCB','UBL','BAFL','OGDC','PPL'], 0.0005, 0.0005, FALSE, 'RUN'),
        (46, 'hira@example.com', 'Golden Cross Trend', NULL, DATE '2025-01-06', DATE '2025-06-27', 2000000, ARRAY['LUCK','DGKC','MLCF'], 0.001, 0.001, FALSE, 'RUN'),
        (47, 'sara@example.com', 'Trend Rider', NULL, DATE '2025-01-06', DATE '2025-03-31', 2500000, ARRAY['HUBC','KAPCO','SYS','TRG'], 0.0015, 0.0005, FALSE, 'RUN'),
        (48, 'sara@example.com', 'Trend Rider', 1, DATE '2025-01-06', DATE '2025-03-31', 2500000, ARRAY['HUBC','KAPCO','SYS','TRG'], 0.0015, 0.0005, FALSE, 'RUN'),
        (49, 'omar@example.com', 'Range Breakout', NULL, DATE '2025-02-03', DATE '2025-05-30', 5000000, ARRAY['SEARL','INDU','MTL','NESTLE','COLG'], 0.0005, 0.001, TRUE, 'RUN'),
        (50, 'hira@example.com', 'Trend Following', NULL, DATE '2024-09-16', DATE '2024-11-29', 1000000, ARRAY['DGKC','MLCF','FCCL','FFC'], 0.001, 0.0005, FALSE, 'RUN'),
        (51, 'hamza@example.com', 'Trend Following', NULL, DATE '2024-09-16', DATE '2024-11-29', 1000000, ARRAY['KAPCO','SYS','TRG','NETSOL','ILP'], 0.001, 0.0005, FALSE, 'RUN'),
        (52, 'usman@example.com', 'Mean Reversion', NULL, DATE '2025-04-01', DATE '2025-06-27', 1000000, ARRAY['NETSOL','ILP','NML','SEARL','INDU'], 0.001, 0.0005, FALSE, 'PENDING'),
        (53, 'fatima@example.com', 'Mean Reversion', NULL, DATE '2025-04-01', DATE '2025-06-27', 1000000, ARRAY['COLG','ICI','PTC'], 0.001, 0.0005, FALSE, 'PENDING'),
        (54, 'taha@example.com', 'Mean Reversion', NULL, DATE '2025-04-01', DATE '2025-06-27', 1000000, ARRAY['BAFL','OGDC','PPL','PSO'], 0.001, 0.0005, FALSE, 'PENDING'),
        (55, 'sara@example.com', 'Momentum Breakout', NULL, DATE '2025-04-01', DATE '2025-06-27', 1000000, ARRAY['HBL','MEBL','MCB'], 0.001, 0.0005, FALSE, 'RUNNING');

DO $$
DECLARE
    r       RECORD;
    v_user  BIGINT;
    v_strat BIGINT;
    v_bt    BIGINT;
    v_res   TEXT;
BEGIN
    FOR r IN SELECT * FROM sim_plan ORDER BY seq LOOP
        SELECT u.user_id, s.strategy_id INTO v_user, v_strat
        FROM app_user u JOIN trading_strategy s USING (user_id)
        WHERE u.email = r.email AND s.strategy_name = r.strategy_name;

        v_bt := submit_backtest(v_user, v_strat, r.start_date, r.end_date, r.capital, r.symbols,
                                r.version_number, r.cost_rate, r.slippage);

        IF r.tight_limits THEN   -- stricter limits, so that some breaches are recorded
            UPDATE risk_limit SET threshold_value = CASE limit_type
                   WHEN 'MAX_DRAWDOWN' THEN 0.05 WHEN 'MAX_DAILY_LOSS' THEN 0.02 ELSE 0.25 END
            WHERE backtest_id = v_bt;
        END IF;

        IF r.action = 'RUN' THEN
            v_res := run_backtest(v_user, v_bt);
        ELSIF r.action = 'RUNNING' THEN
            CALL advance_backtest(v_user, v_bt, 'RUNNING');
        END IF;                      -- PENDING: left waiting in the queue
    END LOOP;
END $$;

DROP TABLE sim_plan;

COMMIT;
