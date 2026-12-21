-- =====================================================================
-- VIEW TESTS: contents of the seven views, and the restricted reporting role.
-- =====================================================================
\ir harness.sql

-- Contents: each view is compared with the same figure computed from the base tables
SELECT pg_temp.ck('views', 'user_strategy_overview: every user, every strategy',
  (SELECT COUNT(*) FROM user_strategy_overview) = (SELECT COUNT(*) FROM app_user u LEFT JOIN trading_strategy s USING (user_id))
  AND (SELECT COUNT(DISTINCT strategy_id) FROM user_strategy_overview) = (SELECT COUNT(*) FROM trading_strategy));
SELECT pg_temp.ck('views', 'user_strategy_overview: users without strategies appear once',
  (SELECT COUNT(*) FROM user_strategy_overview WHERE strategy_id IS NULL) = (SELECT COUNT(*) FROM app_user u WHERE NOT EXISTS (SELECT 1 FROM trading_strategy s WHERE s.user_id=u.user_id)));
SELECT pg_temp.ck('views', 'backtest_lifecycle_view: one row per backtest',
  (SELECT COUNT(*) FROM backtest_lifecycle_view) = (SELECT COUNT(*) FROM backtest));
SELECT pg_temp.ck('views', 'backtest_lifecycle_view: failed runs carry their error text',
  (SELECT COUNT(*) FROM backtest_lifecycle_view WHERE execution_status='FAILED' AND error_details IS NOT NULL) = (SELECT COUNT(*) FROM backtest WHERE execution_status='FAILED'));
SELECT pg_temp.ck('views', 'backtest_configuration_view: one row per backtest',
  (SELECT COUNT(*) FROM backtest_configuration_view) = (SELECT COUNT(*) FROM backtest_configuration));
SELECT pg_temp.ck('views', 'backtest_selected_stocks_view: one row per selected stock',
  (SELECT COUNT(*) FROM backtest_selected_stocks_view) = (SELECT COUNT(*) FROM backtest_stock));
SELECT pg_temp.ck('views', 'portfolio_performance_view: only COMPLETED backtests, portfolio-level metrics',
  (SELECT COUNT(*) FROM portfolio_performance_view) = (SELECT COUNT(*) FROM performance_metric m JOIN backtest b USING (backtest_id) WHERE b.execution_status='COMPLETED' AND m.listing_id IS NULL)
  AND NOT EXISTS (SELECT 1 FROM portfolio_performance_view WHERE execution_status<>'COMPLETED'));
SELECT pg_temp.ck('views', 'failed_import_details_view: errors of failed or rejected imports',
  (SELECT COUNT(*) FROM failed_import_details_view) = (SELECT COUNT(*) FROM import_error));
SELECT pg_temp.ck('views', 'user_account_summary_view: one row per user, no personal data',
  (SELECT COUNT(*) FROM user_account_summary_view) = (SELECT COUNT(*) FROM app_user)
  AND (SELECT COUNT(*) FROM information_schema.columns WHERE table_name='user_account_summary_view') = 3);
SELECT pg_temp.ck('views', 'no view exposes password_hash',
  NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name LIKE '%\_view' ESCAPE '\' AND column_name LIKE '%password%')
  AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='user_strategy_overview' AND column_name LIKE '%password%'));
SELECT pg_temp.ck('views', 'seven views exist',
  (SELECT COUNT(*) FROM pg_views WHERE schemaname='public') = 7);

-- Security: the reporting role sees the summary view and nothing else
SELECT pg_temp.ck('security', 'reporting_user role exists, cannot create roles or databases',
  EXISTS (SELECT 1 FROM pg_roles WHERE rolname='reporting_user' AND NOT rolsuper AND NOT rolcreaterole AND NOT rolcreatedb));
SELECT pg_temp.ck('security', 'reporting_user may read user_account_summary_view',
  has_table_privilege('reporting_user','user_account_summary_view','SELECT'));
SELECT pg_temp.err('security', 'reporting_user can really read the summary view',
  $q$SET LOCAL ROLE reporting_user; SELECT COUNT(*) FROM user_account_summary_view; RESET ROLE$q$, 'XX999');
SELECT pg_temp.err('security', 'reporting_user cannot read app_user (password hashes)',
  $q$SET LOCAL ROLE reporting_user; SELECT password_hash FROM app_user$q$, '42501');
SELECT pg_temp.err('security', 'reporting_user cannot read the other views',
  $q$SET LOCAL ROLE reporting_user; SELECT * FROM user_strategy_overview$q$, '42501');
SELECT pg_temp.err('security', 'reporting_user cannot read business tables',
  $q$SET LOCAL ROLE reporting_user; SELECT * FROM backtest$q$, '42501');
SELECT pg_temp.err('security', 'reporting_user cannot change data',
  $q$SET LOCAL ROLE reporting_user; DELETE FROM market_data$q$, '42501');
SELECT pg_temp.err('security', 'reporting_user cannot run the stored routines',
  $q$SET LOCAL ROLE reporting_user; SELECT run_backtest(1,1)$q$, '42501');
SELECT pg_temp.ck('security', 'no routine is executable by PUBLIC',
  NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace='public'::regnamespace AND p.prokind IN ('f','p')
              AND has_function_privilege('public', p.oid, 'EXECUTE')));
SELECT pg_temp.ck('security', 'every routine pins its search_path',
  NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace='public'::regnamespace AND p.prosecdef
              AND NOT EXISTS (SELECT 1 FROM unnest(p.proconfig) c WHERE c LIKE 'search_path=%')));

\ir summary.sql
