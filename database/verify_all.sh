#!/usr/bin/env bash
# Builds a fresh database from the scripts, runs every test script and prints one summary.
# Usage:  ./verify_all.sh [database_name]      (connection settings: PGHOST, PGPORT, PGUSER, PGPASSWORD)
# Needs PostgreSQL 15 or newer and a user who may create databases and roles.
set -u
DB="${1:-bt_verify}"
cd "$(dirname "$0")"
PSQL="psql -X -q -v ON_ERROR_STOP=1"
$PSQL -d postgres -c "DROP DATABASE IF EXISTS $DB" -c "CREATE DATABASE $DB" || exit 1
for f in 01_schema_and_data 02_views 03_database_logic 04_simulation; do
  echo "building $f.sql"; $PSQL -d "$DB" -f "$f.sql" >/dev/null 2>build_errors.txt || { cat build_errors.txt; exit 1; }
done
rm -f build_errors.txt
echo "running queries (05_queries.sql)"
if psql -X -q -d "$DB" -f 05_queries.sql 2>&1 >/dev/null | grep -i "error"; then echo "QUERY ERRORS"; exit 1; fi
fail=0
for t in constraint_tests rule_tests view_tests full_audit; do
  out=$(psql -X -q -d "$DB" -f "tests/$t.sql" 2>&1)
  line=$(echo "$out" | grep "TOTAL:")
  printf '%-18s %s\n' "$t" "$line"
  echo "$line" | grep -q " 0 failed" || { fail=1; echo "$out" | sed -n '/FAILURES/,/SUMMARY/p'; }
done
[ $fail -eq 0 ] && echo "ALL TESTS PASSED" || { echo "SOME TESTS FAILED"; exit 1; }
