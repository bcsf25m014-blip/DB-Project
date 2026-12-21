-- =====================================================================
-- RULE TESTS: business rules enforced by triggers and stored routines.
-- Every violation must be rejected with its own error code (class BT);
-- every test is rolled back, so the data is left exactly as it was.
-- =====================================================================
\ir harness.sql

CREATE TEMP TABLE k AS
SELECT
  (SELECT MIN(user_id) FROM app_user WHERE role='ADMIN' AND account_status='ACTIVE')           AS admin_id,
  (SELECT user_id FROM app_user WHERE email='ali@example.com')                                  AS user_id,
  (SELECT MIN(user_id) FROM app_user WHERE account_status='SUSPENDED')                          AS susp_id,
  (SELECT MIN(user_id) FROM app_user WHERE role='USER' AND account_status='ACTIVE' AND email<>'ali@example.com') AS other_id,
  (SELECT MIN(strategy_id) FROM trading_strategy WHERE user_id=(SELECT user_id FROM app_user WHERE email='ali@example.com') AND strategy_status='ACTIVE') AS strat_id,
  (SELECT MIN(strategy_id) FROM trading_strategy WHERE strategy_status='ARCHIVED')              AS arch_id,
  (SELECT MIN(backtest_id) FROM backtest WHERE execution_status='COMPLETED')                    AS bt_done,
  (SELECT MIN(backtest_id) FROM backtest WHERE execution_status='PENDING')                      AS bt_pend,
  (SELECT MIN(backtest_id) FROM backtest WHERE execution_status='RUNNING')                      AS bt_run,
  (SELECT MIN(listing_symbol) FROM instrument_listing)                                          AS sym,
  (SELECT MIN(market_data_id) FROM market_data)                                                 AS md_id;

-- ---- BT001 / BT002 / BT003 / BT004 : backtest rules --------------------------------
SELECT pg_temp.err('BT001-004 backtest', 'BT001 suspended user cannot create a backtest',
 $q$INSERT INTO backtest(user_id,strategy_id,version_id,start_date,end_date,initial_capital)
    SELECT susp_id,strat_id,(SELECT MIN(version_id) FROM strategy_version WHERE strategy_id=k.strat_id),DATE '2025-02-03',DATE '2025-03-31',1000 FROM k$q$, 'BT001');
SELECT pg_temp.err('BT001-004 backtest', 'BT002 archived strategy cannot be backtested',
 $q$INSERT INTO backtest(user_id,strategy_id,version_id,start_date,end_date,initial_capital)
    SELECT user_id,arch_id,(SELECT MIN(version_id) FROM strategy_version WHERE strategy_id=k.arch_id),DATE '2025-02-03',DATE '2025-03-31',1000 FROM k$q$, 'BT002');
SELECT pg_temp.err('BT001-004 backtest', 'BT003 new backtest must start PENDING',
 $q$INSERT INTO backtest(user_id,strategy_id,version_id,start_date,end_date,initial_capital,execution_status,started_at)
    SELECT user_id,strat_id,(SELECT MIN(version_id) FROM strategy_version WHERE strategy_id=k.strat_id),DATE '2025-02-03',DATE '2025-03-31',1000,'RUNNING',now() FROM k$q$, 'BT003');
SELECT pg_temp.err('BT001-004 backtest', 'BT003 completed backtest cannot change',
 $q$UPDATE backtest SET error_details='x' WHERE backtest_id=(SELECT bt_done FROM k)$q$, 'BT003');
SELECT pg_temp.err('BT001-004 backtest', 'BT003 PENDING cannot jump to COMPLETED',
 $q$UPDATE backtest SET execution_status='COMPLETED',started_at=now(),finished_at=now() WHERE backtest_id=(SELECT bt_pend FROM k)$q$, 'BT003');
SELECT pg_temp.err('BT001-004 backtest', 'BT004 run parameters locked once started',
 $q$UPDATE backtest SET initial_capital=initial_capital+1 WHERE backtest_id=(SELECT bt_run FROM k)$q$, 'BT004');

-- ---- BT005 : trade validation ----------------------------------------------------------
SELECT pg_temp.err('BT005-008 data rules', 'BT005 order must be PENDING to be filled',
 $q$INSERT INTO simulated_trade(order_id,executed_quantity,execution_price,execution_time,transaction_cost)
    SELECT order_id,quantity,1,now(),0 FROM simulated_order WHERE order_status='FILLED' LIMIT 1$q$, 'BT005');
SELECT pg_temp.err('BT005-008 data rules', 'BT006 strategy version cannot be edited',
 $q$UPDATE strategy_version SET trading_logic='changed'$q$, 'BT006');
SELECT pg_temp.err('BT005-008 data rules', 'BT006 strategy version cannot be deleted',
 $q$DELETE FROM strategy_version$q$, 'BT006');
SELECT pg_temp.err('BT005-008 data rules', 'BT006 strategy parameter cannot be edited',
 $q$UPDATE strategy_parameter SET parameter_value=parameter_value+1$q$, 'BT006');
SELECT pg_temp.err('BT005-008 data rules', 'BT006 strategy parameter cannot be deleted',
 $q$DELETE FROM strategy_parameter$q$, 'BT006');
SELECT pg_temp.err('BT005-008 data rules', 'BT007 audit log cannot be updated',
 $q$UPDATE audit_log SET table_name='x'$q$, 'BT007');
SELECT pg_temp.err('BT005-008 data rules', 'BT007 audit log cannot be deleted',
 $q$DELETE FROM audit_log$q$, 'BT007');
SELECT pg_temp.err('BT005-008 data rules', 'BT007 audit log cannot be truncated',
 $q$TRUNCATE audit_log$q$, 'BT007');
SELECT pg_temp.err('BT005-008 data rules', 'BT008 prices cannot be edited directly',
 $q$UPDATE market_data SET close_price=close_price+1 WHERE market_data_id=(SELECT MIN(market_data_id) FROM market_data)$q$, 'BT008');

-- ---- BT011 : results only while RUNNING --------------------------------------------------
SELECT pg_temp.err('BT011-013 results', 'BT011 signal on a COMPLETED backtest',
 $q$INSERT INTO trading_signal(backtest_id,listing_id,signal_type,signal_time,signal_details)
    SELECT backtest_id,listing_id,signal_type,signal_time,signal_details FROM trading_signal WHERE backtest_id=(SELECT bt_done FROM k) LIMIT 1$q$, 'BT011');
SELECT pg_temp.err('BT011-013 results', 'BT011 snapshot on a COMPLETED backtest',
 $q$INSERT INTO portfolio_record(backtest_id,cash_balance,invested_value,recorded_at)
    SELECT (SELECT bt_done FROM k),1,1,now()$q$, 'BT011');
SELECT pg_temp.err('BT011-013 results', 'BT011 metric on a PENDING backtest',
 $q$INSERT INTO performance_metric(backtest_id,metric_name,metric_value) SELECT bt_pend,'TOTAL_RETURN',1 FROM k$q$, 'BT011');
SELECT pg_temp.err('BT011-013 results', 'BT011 order on a COMPLETED backtest',
 $q$INSERT INTO simulated_order(signal_id,order_type,order_side,quantity,order_status)
    SELECT signal_id,'MARKET',signal_type,1,'PENDING' FROM trading_signal WHERE backtest_id=(SELECT bt_done FROM k) LIMIT 1$q$, 'BT011');
SELECT pg_temp.err('BT011-013 results', 'BT012 new order must be PENDING',
 $q$WITH s AS (INSERT INTO trading_signal(backtest_id,listing_id,signal_type,signal_time)
        SELECT k.bt_run,bs.listing_id,'BUY',(SELECT MIN(trading_date) FROM market_data md WHERE md.listing_id=bs.listing_id AND trading_date>=b.start_date)
        FROM k JOIN backtest b ON b.backtest_id=k.bt_run JOIN backtest_stock bs ON bs.backtest_id=b.backtest_id LIMIT 1 RETURNING signal_id)
    INSERT INTO simulated_order(signal_id,order_type,order_side,quantity,order_status) SELECT signal_id,'MARKET','BUY',1,'FILLED' FROM s$q$, 'BT012');
SELECT pg_temp.err('BT011-013 results', 'BT013 backtest without configuration or stocks',
 $q$INSERT INTO backtest(user_id,strategy_id,version_id,start_date,end_date,initial_capital)
    SELECT user_id,strat_id,(SELECT MIN(version_id) FROM strategy_version WHERE strategy_id=k.strat_id),DATE '2025-02-03',DATE '2025-03-31',1000 FROM k;
    SET CONSTRAINTS ALL IMMEDIATE$q$, 'BT013');

-- ---- BT014 / BT015 : roles and administrators ----------------------------------------
SELECT pg_temp.err('BT014-015 roles', 'BT014 role cannot be edited directly',
 $q$UPDATE app_user SET role='ADMIN' WHERE user_id=(SELECT user_id FROM k)$q$, 'BT014');
SELECT pg_temp.err('BT014-015 roles', 'BT015 ordinary user cannot change roles',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL set_user_role(v.user_id,v.other_id,'ADMIN'); END $d$$q$, 'BT015');
SELECT pg_temp.err('BT014-015 roles', 'BT015 nobody changes their own role',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL set_user_role(v.admin_id,v.admin_id,'USER'); END $d$$q$, 'BT015');
SELECT pg_temp.err('BT014-015 roles', 'BT015 unknown role name',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL set_user_role(v.admin_id,v.user_id,'GOD'); END $d$$q$, 'BT015');
SELECT pg_temp.err('BT014-015 roles', 'BT015 data import needs an administrator',
 $q$INSERT INTO data_import(admin_user_id,file_name,total_records,accepted_records,rejected_records,import_status)
    SELECT user_id,'x.csv',0,0,0,'VALIDATING' FROM k$q$, 'BT015');
SELECT pg_temp.err('BT014-015 roles', 'BT015 price correction needs an administrator',
 $q$INSERT INTO market_data_correction(market_data_id,admin_user_id,column_name,old_value,new_value,correction_reason)
    SELECT (SELECT MIN(market_data_id) FROM market_data),user_id,'close_price',1,2,'x' FROM k$q$, 'BT015');

-- ---- BT016 / BT017 / BT018 / BT019 / BT020 -----------------------------------------------
SELECT pg_temp.err('BT016-020 results', 'BT016 breach must exceed its limit',
 $q$INSERT INTO risk_breach(risk_limit_id,backtest_id,listing_id,observed_value,description)
    SELECT risk_limit_id,backtest_id,NULL,threshold_value,'x' FROM risk_limit WHERE backtest_id=(SELECT bt_run FROM k) LIMIT 1$q$, 'BT016');
SELECT pg_temp.err('BT016-020 results', 'BT017 parameters frozen once a backtest uses the version',
 $q$INSERT INTO strategy_parameter SELECT version_id,'zzz',1 FROM backtest LIMIT 1$q$, 'BT017');
SELECT pg_temp.err('BT016-020 results', 'BT018 signal outside the backtest period',
 $q$INSERT INTO trading_signal(backtest_id,listing_id,signal_type,signal_time)
    SELECT k.bt_run,bs.listing_id,'BUY',DATE '2030-01-01' FROM k JOIN backtest_stock bs ON bs.backtest_id=k.bt_run LIMIT 1$q$, 'BT018');
SELECT pg_temp.err('BT016-020 results', 'BT019 signal is immutable', $q$UPDATE trading_signal SET signal_details='x'$q$, 'BT019');
SELECT pg_temp.err('BT016-020 results', 'BT019 trade is immutable', $q$DELETE FROM simulated_trade$q$, 'BT019');
SELECT pg_temp.err('BT016-020 results', 'BT019 position is immutable', $q$UPDATE position SET quantity=quantity$q$, 'BT019');
SELECT pg_temp.err('BT016-020 results', 'BT019 portfolio snapshot is immutable', $q$DELETE FROM portfolio_record$q$, 'BT019');
SELECT pg_temp.err('BT016-020 results', 'BT019 metric is immutable', $q$UPDATE performance_metric SET metric_value=0$q$, 'BT019');
SELECT pg_temp.err('BT016-020 results', 'BT019 order cannot be deleted', $q$DELETE FROM simulated_order$q$, 'BT019');
SELECT pg_temp.err('BT016-020 results', 'BT020 only the order status can change',
 $q$UPDATE simulated_order SET quantity=quantity+1 WHERE order_id=(SELECT MIN(order_id) FROM simulated_order)$q$, 'BT020');
SELECT pg_temp.err('BT016-020 results', 'BT020 a FILLED order is final',
 $q$UPDATE simulated_order SET order_status='CANCELLED' WHERE order_status='FILLED'$q$, 'BT020');

-- ---- create_strategy_version (BT101-BT104) ---------------------------------------------
SELECT pg_temp.err('BT101-104 versions', 'BT101 unknown strategy',
 $q$SELECT create_strategy_version((SELECT user_id FROM k),999999,'x','{"a":1}')$q$, 'BT101');
SELECT pg_temp.err('BT101-104 versions', 'BT102 not the owner',
 $q$SELECT create_strategy_version((SELECT other_id FROM k),(SELECT strat_id FROM k),'x','{"a":1}')$q$, 'BT102');
SELECT pg_temp.err('BT101-104 versions', 'BT103 archived strategy',
 $q$SELECT create_strategy_version((SELECT user_id FROM trading_strategy WHERE strategy_id=(SELECT arch_id FROM k)),(SELECT arch_id FROM k),'x','{"a":1}')$q$, 'BT103');
SELECT pg_temp.err('BT101-104 versions', 'BT104 blank logic',
 $q$SELECT create_strategy_version((SELECT user_id FROM k),(SELECT strat_id FROM k),'  ','{"a":1}')$q$, 'BT104');
SELECT pg_temp.err('BT101-104 versions', 'BT104 parameter value not numeric',
 $q$SELECT create_strategy_version((SELECT user_id FROM k),(SELECT strat_id FROM k),'x','{"a":"high"}')$q$, 'BT104');

-- ---- submit_backtest (BT201-BT210) -------------------------------------------------------
SELECT pg_temp.err('BT201-210 submit', 'BT201 suspended user',
 $q$SELECT submit_backtest((SELECT susp_id FROM k),(SELECT strat_id FROM k),DATE '2025-03-03',DATE '2025-06-30',1000,ARRAY[(SELECT sym FROM k)])$q$, 'BT201');
SELECT pg_temp.err('BT201-210 submit', 'BT202 start not before end',
 $q$SELECT submit_backtest((SELECT user_id FROM k),(SELECT strat_id FROM k),DATE '2025-06-30',DATE '2025-03-03',1000,ARRAY[(SELECT sym FROM k)])$q$, 'BT202');
SELECT pg_temp.err('BT201-210 submit', 'BT203 capital must be positive',
 $q$SELECT submit_backtest((SELECT user_id FROM k),(SELECT strat_id FROM k),DATE '2025-03-03',DATE '2025-06-30',0,ARRAY[(SELECT sym FROM k)])$q$, 'BT203');
SELECT pg_temp.err('BT201-210 submit', 'BT204 bad cost rate',
 $q$SELECT submit_backtest((SELECT user_id FROM k),(SELECT strat_id FROM k),DATE '2025-03-03',DATE '2025-06-30',1000,ARRAY[(SELECT sym FROM k)],NULL,-1,0)$q$, 'BT204');
SELECT pg_temp.err('BT201-210 submit', 'BT205 no stock selected',
 $q$SELECT submit_backtest((SELECT user_id FROM k),(SELECT strat_id FROM k),DATE '2025-03-03',DATE '2025-06-30',1000,ARRAY[]::TEXT[])$q$, 'BT205');
SELECT pg_temp.err('BT201-210 submit', 'BT206 unknown symbol',
 $q$SELECT submit_backtest((SELECT user_id FROM k),(SELECT strat_id FROM k),DATE '2025-03-03',DATE '2025-06-30',1000,ARRAY['NOPE'])$q$, 'BT206');
SELECT pg_temp.err('BT201-210 submit', 'BT208 no market data for the period',
 $q$SELECT submit_backtest((SELECT user_id FROM k),(SELECT strat_id FROM k),DATE '2031-03-03',DATE '2031-06-30',1000,ARRAY[(SELECT sym FROM k)])$q$, 'BT208,BT209');
SELECT pg_temp.err('BT201-210 submit', 'BT210 version number does not exist',
 $q$SELECT submit_backtest((SELECT user_id FROM k),(SELECT strat_id FROM k),DATE '2025-03-03',DATE '2025-06-30',1000,ARRAY[(SELECT sym FROM k)],99)$q$, 'BT210');

-- ---- advance_backtest (BT301-BT303) and correct_market_data (BT401-BT406) -------------------
SELECT pg_temp.err('BT301-406 routines', 'BT301 unknown backtest',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL advance_backtest(v.user_id,999999,'RUNNING',NULL); END $d$$q$, 'BT301');
SELECT pg_temp.err('BT301-406 routines', 'BT302 not the owner',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL advance_backtest(v.other_id,v.bt_pend,'RUNNING',NULL); END $d$$q$, 'BT302');
SELECT pg_temp.err('BT301-406 routines', 'BT303 status cannot be requested',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL advance_backtest(v.admin_id,v.bt_pend,'BOGUS',NULL); END $d$$q$, 'BT303');
SELECT pg_temp.err('BT301-406 routines', 'BT401 correction needs an administrator',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL correct_market_data(v.md_id,v.user_id,'close_price',5,'x'); END $d$$q$, 'BT401');
SELECT pg_temp.err('BT301-406 routines', 'BT402 column cannot be corrected',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL correct_market_data(v.md_id,v.admin_id,'trading_date',5,'x'); END $d$$q$, 'BT402');
SELECT pg_temp.err('BT301-406 routines', 'BT403 reason required',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL correct_market_data(v.md_id,v.admin_id,'close_price',5,''); END $d$$q$, 'BT403');
SELECT pg_temp.err('BT301-406 routines', 'BT404 negative value',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL correct_market_data(v.md_id,v.admin_id,'close_price',-5,'x'); END $d$$q$, 'BT404');
SELECT pg_temp.err('BT301-406 routines', 'BT405 unknown price row',
 $q$DO $d$ DECLARE v k%ROWTYPE; BEGIN SELECT * INTO v FROM k; CALL correct_market_data(999999999,v.admin_id,'close_price',5,'x'); END $d$$q$, 'BT405');

-- ---- run_backtest (BT501-BT503) ---------------------------------------------------------------
SELECT pg_temp.err('BT501-505 engine', 'BT501 unknown backtest', $q$SELECT run_backtest((SELECT user_id FROM k),999999)$q$, 'BT501');
SELECT pg_temp.err('BT501-505 engine', 'BT502 not the owner', $q$SELECT run_backtest((SELECT other_id FROM k),(SELECT bt_pend FROM k))$q$, 'BT502');
SELECT pg_temp.err('BT501-505 engine', 'BT503 only PENDING can be started', $q$SELECT run_backtest((SELECT admin_id FROM k),(SELECT bt_done FROM k))$q$, 'BT503');
SELECT pg_temp.err('BT501-505 engine', 'BT201 suspended actor', $q$SELECT run_backtest((SELECT susp_id FROM k),(SELECT bt_pend FROM k))$q$, 'BT201');

-- ---- engine scenarios (each is rolled back) ---------------------------------------------------------
-- A good run, a run with unusable parameters (BT504), a run without enough history (BT505).
DO $$
DECLARE
  r RECORD; v_owner BIGINT; v_strat BIGINT; v_ver INT; v_bt BIGINT; v_res TEXT; v_err TEXT;
  v_sig BIGINT; v_met BIGINT; v_rows BIGINT; v_sym TEXT;
  v_ok BOOLEAN;
BEGIN
  SELECT ts.user_id, ts.strategy_id INTO v_owner, v_strat FROM trading_strategy ts
   WHERE ts.strategy_type='MA_CROSSOVER' AND ts.strategy_status='ACTIVE' ORDER BY 1,2 LIMIT 1;
  SELECT MIN(listing_symbol) INTO v_sym FROM instrument_listing;

  -- good run
  BEGIN
    v_ver := create_strategy_version(v_owner, v_strat, 'test', '{"short_window":5,"long_window":20}');
    v_bt  := submit_backtest(v_owner, v_strat, DATE '2025-03-03', DATE '2025-06-30', 100000, ARRAY[v_sym], v_ver);
    v_res := run_backtest(v_owner, v_bt);
    SELECT COUNT(*) INTO v_sig FROM trading_signal WHERE backtest_id=v_bt;
    SELECT COUNT(*) INTO v_met FROM performance_metric WHERE backtest_id=v_bt;
    SELECT COUNT(*) INTO v_rows FROM portfolio_record WHERE backtest_id=v_bt;
    v_ok := v_res='COMPLETED' AND v_met >= 6 AND v_rows > 50;
    RAISE EXCEPTION 'rollback' USING ERRCODE='XX999';
  EXCEPTION WHEN SQLSTATE 'XX999' THEN NULL; END;
  PERFORM pg_temp.ck('engine scenarios', 'valid strategy runs to COMPLETED with metrics and daily snapshots', v_ok,
                     format('result=%s metrics=%s snapshots=%s', v_res, v_met, v_rows));

  -- BT504 : short window longer than long window
  BEGIN
    v_ver := create_strategy_version(v_owner, v_strat, 'test', '{"short_window":30,"long_window":10}');
    v_bt  := submit_backtest(v_owner, v_strat, DATE '2025-03-03', DATE '2025-06-30', 100000, ARRAY[v_sym], v_ver);
    v_res := run_backtest(v_owner, v_bt);
    SELECT error_details INTO v_err FROM backtest WHERE backtest_id=v_bt;
    SELECT COUNT(*) INTO v_rows FROM trading_signal WHERE backtest_id=v_bt;
    v_ok := v_res='FAILED' AND v_err LIKE 'MA_CROSSOVER needs%' AND v_rows=0;
    RAISE EXCEPTION 'rollback' USING ERRCODE='XX999';
  EXCEPTION WHEN SQLSTATE 'XX999' THEN NULL; END;
  PERFORM pg_temp.ck('engine scenarios', 'BT504 bad parameters: run FAILED, error stored, no partial results', v_ok, v_res||' / '||COALESCE(v_err,'-'));

  -- BT505 : start right at the beginning of the price history
  BEGIN
    v_ver := create_strategy_version(v_owner, v_strat, 'test', '{"short_window":5,"long_window":20}');
    v_bt  := submit_backtest(v_owner, v_strat, DATE '2024-09-03', DATE '2025-06-30', 100000, ARRAY[v_sym], v_ver);
    v_res := run_backtest(v_owner, v_bt);
    SELECT error_details INTO v_err FROM backtest WHERE backtest_id=v_bt;
    SELECT COUNT(*) INTO v_rows FROM trading_signal WHERE backtest_id=v_bt;
    v_ok := v_res='FAILED' AND v_err LIKE 'Not enough price history%' AND v_rows=0;
    RAISE EXCEPTION 'rollback' USING ERRCODE='XX999';
  EXCEPTION WHEN SQLSTATE 'XX999' THEN NULL; END;
  PERFORM pg_temp.ck('engine scenarios', 'BT505 too little history: run FAILED, error stored, no partial results', v_ok, v_res||' / '||COALESCE(v_err,'-'));

  -- new version is chained to its parent and keeps the parameters as rows
  BEGIN
    v_ver := create_strategy_version(v_owner, v_strat, 'test', '{"short_window":7,"long_window":21}');
    SELECT (SELECT COUNT(*) FROM strategy_parameter p WHERE p.version_id=sv.version_id)=2
       AND sv.parent_version_id = (SELECT version_id FROM strategy_version WHERE strategy_id=v_strat AND version_number=v_ver-1)
      INTO v_ok FROM strategy_version sv WHERE sv.strategy_id=v_strat AND sv.version_number=v_ver;
    RAISE EXCEPTION 'rollback' USING ERRCODE='XX999';
  EXCEPTION WHEN SQLSTATE 'XX999' THEN NULL; END;
  PERFORM pg_temp.ck('engine scenarios', 'create_strategy_version links parent and writes parameter rows', v_ok);

  -- administrator role change succeeds, is audited, and works only through the routine
  BEGIN
    SELECT user_id INTO v_owner FROM app_user WHERE email='ali@example.com';
    SELECT MIN(user_id) INTO v_sig FROM app_user WHERE role='ADMIN' AND account_status='ACTIVE';
    CALL set_user_role(v_sig, v_owner, 'ADMIN');
    v_ok := (SELECT role FROM app_user WHERE user_id=v_owner)='ADMIN';
    RAISE EXCEPTION 'rollback' USING ERRCODE='XX999';
  EXCEPTION WHEN SQLSTATE 'XX999' THEN NULL; END;
  PERFORM pg_temp.ck('engine scenarios', 'set_user_role by an administrator succeeds', v_ok);

  -- no short selling : a SELL without holdings is rejected (BT005)
  BEGIN
    SELECT b.backtest_id, bs.listing_id INTO r FROM backtest b JOIN backtest_stock bs USING (backtest_id)
      WHERE b.execution_status='RUNNING' LIMIT 1;
    INSERT INTO trading_signal(backtest_id,listing_id,signal_type,signal_time)
      SELECT r.backtest_id, r.listing_id, 'SELL', (SELECT MIN(trading_date) FROM market_data WHERE listing_id=r.listing_id
             AND trading_date >= (SELECT start_date FROM backtest WHERE backtest_id=r.backtest_id)) RETURNING signal_id INTO v_sig;
    INSERT INTO simulated_order(signal_id,order_type,order_side,quantity,order_status) VALUES (v_sig,'MARKET','SELL',10,'PENDING') RETURNING order_id INTO v_met;
    INSERT INTO simulated_trade(order_id,executed_quantity,execution_price,execution_time,transaction_cost)
      SELECT v_met,10,md.open_price,(md.trading_date::timestamp AT TIME ZONE 'Asia/Karachi'),0
      FROM market_data md WHERE md.listing_id=r.listing_id AND md.trading_date = next_trading_date(r.listing_id,
           (SELECT signal_time FROM trading_signal WHERE signal_id=v_sig));
    v_ok := FALSE; v_err := 'sell without holdings was accepted';
    RAISE EXCEPTION 'rollback' USING ERRCODE='XX999';
  EXCEPTION
    WHEN SQLSTATE 'XX999' THEN NULL;
    WHEN SQLSTATE 'BT005' THEN v_ok := SQLERRM LIKE '%short selling%'; v_err := SQLERRM;
  END;
  PERFORM pg_temp.ck('engine scenarios', 'BT005 SELL larger than the shares held is rejected (no short selling)', v_ok, v_err);
END $$;

\ir summary.sql
