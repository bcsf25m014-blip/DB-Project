-- =====================================================================
-- CONSTRAINT TESTS: declarative rules (PRIMARY/UNIQUE/FOREIGN KEY, CHECK, NOT NULL).
-- Each statement must be rejected with the SQLSTATE shown. Nothing is changed.
--   23502 not-null   23503 foreign key   23505 unique   23514 check
-- =====================================================================
\ir harness.sql

-- app_user
SELECT pg_temp.err('app_user', 'e-mail unique ignoring case',
  $q$INSERT INTO app_user(full_name,email,password_hash) VALUES ('X','ALI@EXAMPLE.COM','h')$q$, '23505');
SELECT pg_temp.err('app_user', 'role must be USER or ADMIN',
  $q$INSERT INTO app_user(full_name,email,password_hash,role) VALUES ('X','x1@example.com','h','BOSS')$q$, '23514');
SELECT pg_temp.err('app_user', 'status must be a known value',
  $q$INSERT INTO app_user(full_name,email,password_hash,account_status) VALUES ('X','x2@example.com','h','GONE')$q$, '23514');
SELECT pg_temp.err('app_user', 'e-mail is mandatory',
  $q$INSERT INTO app_user(full_name,password_hash) VALUES ('X','h')$q$, '23502');
SELECT pg_temp.err('app_user', 'user with strategies cannot be deleted',
  $q$DELETE FROM app_user WHERE email='ali@example.com'$q$, '23503');

-- market data
SELECT pg_temp.err('market_data', 'one price row per listing and day',
  $q$INSERT INTO market_data(listing_id,import_id,trading_date,open_price,high_price,low_price,close_price,volume)
     SELECT listing_id,import_id,trading_date,open_price,high_price,low_price,close_price,volume FROM market_data LIMIT 1$q$, '23505');
SELECT pg_temp.err('market_data', 'high price cannot be below low price',
  $q$INSERT INTO market_data(listing_id,import_id,trading_date,open_price,high_price,low_price,close_price,volume)
     SELECT listing_id,import_id,DATE '2030-01-01',1.5,1,2,1.5,10 FROM market_data LIMIT 1$q$, '23514');
SELECT pg_temp.err('market_data', 'listing must exist',
  $q$INSERT INTO market_data(listing_id,import_id,trading_date,open_price,high_price,low_price,close_price,volume)
     SELECT 999999,import_id,DATE '2030-01-01',1,2,1,1,10 FROM market_data LIMIT 1$q$, '23503');
SELECT pg_temp.err('market_data', 'import must exist',
  $q$INSERT INTO market_data(listing_id,import_id,trading_date,open_price,high_price,low_price,close_price,volume)
     SELECT listing_id,999999,DATE '2030-01-01',1,2,1,1,10 FROM market_data LIMIT 1$q$, '23503');
SELECT pg_temp.err('market_data', 'stock with listings cannot be deleted',
  $q$DELETE FROM stock WHERE stock_id=(SELECT stock_id FROM instrument_listing LIMIT 1)$q$, '23503');
SELECT pg_temp.err('market_data', 'exchange with listings cannot be deleted',
  $q$DELETE FROM exchange$q$, '23503');
SELECT pg_temp.err('data_import', 'accepted records cannot exceed total',
  $q$UPDATE data_import SET accepted_records = total_records + 1 WHERE import_id=(SELECT MIN(import_id) FROM data_import)$q$, '23514');

-- strategy versions and parameters
SELECT pg_temp.err('strategy', 'strategy name unique per owner',
  $q$INSERT INTO trading_strategy(user_id,strategy_name,description,strategy_type)
     SELECT user_id,strategy_name,'d',strategy_type FROM trading_strategy LIMIT 1$q$, '23505');
SELECT pg_temp.err('strategy', 'strategy type must be one of the five',
  $q$INSERT INTO trading_strategy(user_id,strategy_name,description,strategy_type)
     SELECT user_id,'Zed','d','MAGIC' FROM trading_strategy LIMIT 1$q$, '23514');
SELECT pg_temp.err('strategy', 'parent version must belong to the same strategy',
  $q$INSERT INTO strategy_version(strategy_id,version_number,parent_version_id,trading_logic)
     SELECT a.strategy_id,99,b.version_id,'x'
     FROM trading_strategy a JOIN strategy_version b ON b.strategy_id<>a.strategy_id LIMIT 1$q$, '23503');
SELECT pg_temp.err('strategy', 'parent must be an earlier version',
  $q$INSERT INTO strategy_version(strategy_id,version_number,parent_version_id,trading_logic)
     SELECT strategy_id,99,999999,'x' FROM trading_strategy LIMIT 1$q$, '23514');
SELECT pg_temp.err('strategy', 'version 1 has no parent, later versions have one',
  $q$INSERT INTO strategy_version(strategy_id,version_number,parent_version_id,trading_logic)
     SELECT strategy_id,1,version_id,'x' FROM strategy_version LIMIT 1$q$, '23514');
SELECT pg_temp.err('strategy', 'version number unique per strategy',
  $q$INSERT INTO strategy_version(strategy_id,version_number,parent_version_id,trading_logic)
     SELECT strategy_id,version_number,parent_version_id,'x' FROM strategy_version WHERE version_number>1 LIMIT 1$q$, '23505,23514');
SELECT pg_temp.err('strategy', 'parameter name pattern',
  $q$INSERT INTO strategy_parameter SELECT version_id,'Bad Name',1 FROM strategy_version v
     WHERE NOT EXISTS (SELECT 1 FROM backtest b WHERE b.version_id=v.version_id) LIMIT 1$q$, '23514');
SELECT pg_temp.err('strategy', 'parameter name unique per version',
  $q$INSERT INTO strategy_parameter SELECT p.version_id,p.parameter_name,5 FROM strategy_parameter p
     WHERE NOT EXISTS (SELECT 1 FROM backtest b WHERE b.version_id=p.version_id) LIMIT 1$q$, '23505');
SELECT pg_temp.err('strategy', 'parameter version must exist',
  $q$INSERT INTO strategy_parameter VALUES (999999,'abc',1)$q$, '23503');

-- backtest configuration and risk
SELECT pg_temp.err('backtest', 'transaction cost rate cannot be negative',
  $q$UPDATE backtest_configuration SET transaction_cost_rate=-1 WHERE backtest_id=(SELECT MIN(backtest_id) FROM backtest)$q$, '23514');
SELECT pg_temp.err('backtest', 'risk limit threshold must be positive',
  $q$INSERT INTO risk_limit(backtest_id,limit_type,threshold_value) SELECT backtest_id,limit_type,-1 FROM risk_limit LIMIT 1$q$, '23514');
SELECT pg_temp.err('backtest', 'one risk limit of each type per backtest',
  $q$INSERT INTO risk_limit(backtest_id,limit_type,threshold_value) SELECT backtest_id,limit_type,0.5 FROM risk_limit LIMIT 1$q$, '23505');
SELECT pg_temp.err('backtest', 'selected stock must exist',
  $q$INSERT INTO backtest_stock VALUES ((SELECT MIN(backtest_id) FROM backtest), 999999)$q$, '23503');
SELECT pg_temp.err('backtest', 'stock selected only once',
  $q$INSERT INTO backtest_stock SELECT backtest_id,listing_id FROM backtest_stock LIMIT 1$q$, '23505');
SELECT pg_temp.ck('backtest', 'lifecycle CHECK (status vs timestamps) exists',
  EXISTS (SELECT 1 FROM pg_constraint WHERE conname='chk_backtest_lifecycle' AND contype='c'));
SELECT pg_temp.ck('backtest', 'period CHECK (end after start) exists',
  EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='backtest'::regclass AND contype='c' AND pg_get_constraintdef(oid) ILIKE '%start_date < end_date%'));

-- NOT VALID / disabled constraints must not exist
SELECT pg_temp.ck('catalog', 'all constraints are validated',
  NOT EXISTS (SELECT 1 FROM pg_constraint WHERE connamespace='public'::regnamespace AND NOT convalidated));

\ir summary.sql
