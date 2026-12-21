ALGORITHMIC TRADING STRATEGY BACKTESTING & EXECUTION ENGINE - DATABASE SCRIPTS
DBMS: PostgreSQL 16 (15 or newer)

INSTALL (empty database, run in this order, each file once)
  01_schema_and_data.sql   22 tables, constraints, indexes, base data (users, stocks, prices, strategies)
  02_views.sql             7 views and the restricted role reporting_user (needs CREATEROLE)
  03_database_logic.sql    audit log, stored routines, triggers, the backtest engine
  04_simulation.sql        55 backtests created and executed by the engine
  05_queries.sql           Q01-Q57 (queries used for the report)
  06_indexes.sql           two indexes with EXPLAIN before/after (psql). 06_indexes_pgadmin.sql is the same for pgAdmin.

CHECK
  ./verify_all.sh          builds a fresh database and runs tests/ (constraint_tests, rule_tests, view_tests, full_audit)

MAIN ENTRY POINTS
  CALL/SELECT submit_backtest(...)   create a PENDING backtest with configuration, stocks, risk limits
  SELECT run_backtest(user, id)      run it: COMPLETED or FAILED (a failed run leaves no partial results)
  SELECT create_strategy_version(...), CALL set_user_role(...), CALL correct_market_data(...)

NOTE: the random price series uses setseed(); use PostgreSQL 15+ for identical numbers.
