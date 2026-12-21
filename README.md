# Algorithmic Trading Strategy Backtesting & Execution Engine

Database Systems semester project, PUCIT (Allama Iqbal Campus).
Author: Umar, roll number BCSF25M014.

A PostgreSQL database that stores PSX-style daily prices, versioned trading strategies, backtest runs and their
results. The database runs and audits the backtests itself with stored routines, and every rule is enforced by
constraints, triggers and routines, not by an application.

## At a glance

| | |
|---|---|
| Entities | 22, plus an `audit_log` table (23 tables) |
| Foreign keys | 33, all `ON UPDATE / ON DELETE RESTRICT` |
| Triggers | 32 |
| Stored functions and procedures | 25, including the engine `submit_backtest` and `run_backtest` |
| Views | 7, plus a restricted `reporting_user` role |
| Business rules | 20, each with its enforcing object listed in the Phase 3 document |
| Queries | 61 blocks (Q01 to Q57 and four variants) |
| Automated checks | 174 (29 constraint, 69 rule, 21 view, 55 audit) |
| Sample data | 30 users, 30 stocks, 6,300 daily prices, 55 backtests, 743 signals and orders |

## How a backtest runs

1. `submit_backtest` records a run in status `PENDING` with its full configuration.
2. `run_backtest` moves it to `RUNNING`, reads the strategy version and its parameters, generates signals and
   orders (executed at the next day's open), builds trades, positions, daily portfolio snapshots, performance
   metrics and risk breaches, then marks it `COMPLETED`.
3. If anything fails, all partial results are rolled back, the run is marked `FAILED` and the error text is stored.
4. A strategy version becomes immutable once a backtest uses it.

Five strategy types are supported: moving-average crossover, RSI reversal, momentum breakout, mean reversion
and trend following. Trading is long only, whole shares, equal capital per stock.

## Repository layout

| Folder | What it holds |
|---|---|
| `database/` | SQL scripts `01` to `06`, `demo.sql`, `verify_all.sh`, install notes (`README.txt`) and the `tests/` folder |
| `docs/` | Phase 1 to Phase 7 documents (Word) |
| `presentation/` | The project presentation |

### Database scripts

| Script | Purpose |
|---|---|
| `01_schema_and_data.sql` | Tables, constraints and base data |
| `02_views.sql` | The 7 views and the reporting role |
| `03_database_logic.sql` | Audit table, routines, triggers and the backtest engine |
| `04_simulation.sql` | Runs 55 backtests through the engine |
| `05_queries.sql` | The 61 query blocks |
| `06_indexes.sql` | Indexes with `EXPLAIN ANALYZE` evidence (`06_indexes_pgadmin.sql` is the pgAdmin version) |
| `demo.sql` | Live demo of a backtest and blocked rule violations |
| `tests/` | Constraint, rule, view and full audit tests |

## Quick start

Needs PostgreSQL (developed and tested on 16) and a user who can create databases and roles.

```bash
cd database
./verify_all.sh      # builds a fresh database, runs all 61 queries and the 174 checks
```

Manual install order: `01_schema_and_data.sql`, `02_views.sql`, `03_database_logic.sql`, `04_simulation.sql`,
then `05_queries.sql` and `06_indexes.sql`.

Live demo (run on a freshly built database, because it changes data):

```bash
psql -d <database> -f database/demo.sql
```

## Phases

| Phase | Document |
|---|---|
| 1 | Project proposal |
| 2 | SRS |
| 3 | Entities and relationships |
| 4 | ERD |
| 5 | Relational schema and normalization |
| 6 | Implementation and data dictionary |
| 7 | Queries, views and indexes |

## Notes

- Prices are synthetic (random-walk) data in the PSX format, so strategy returns are not meaningful market results.
- There is no application layer; the deliverable is the database.
