#!/usr/bin/env bash
# Walks one test lot through all three Bison apps on a scratch Postgres database (never the live hub):
# Lot Pipeline -> under contract -> Job Tracker job -> PO -> invoice -> paid -> build starts -> lead closed.
# Usage: PGHOST=... PGPORT=... PGUSER=postgres tests/hub-e2e/run.sh <job-tracker dir> <buildtrack dir> <lead-gen dir>
set -euo pipefail
JT=${1:-.}; BT=${2:-../construction-invoice-processor}; LG=${3:-../bison-lead-gen}
HERE=$(cd "$(dirname "$0")" && pwd)
DB=bison_hub_e2e
psql -q -d postgres -c "drop database if exists $DB" -c "create database $DB"
P="psql -q -d $DB -v ON_ERROR_STOP=1"
$P -f "$HERE/supabase-shim.sql" 2>&1 | grep -v "wal_level\|HINT" || true
$P -f "$JT/supabase/sql/hub.sql" >/dev/null
$P -f "$BT/supabase/bt.sql" >/dev/null
$P -f "$LG/supabase/sql/lead_gen.sql" >/dev/null
$P -f "$LG/supabase/sql/lead_gen.sql" >/dev/null   # safe to run again
$P -f "$HERE/seed.sql" >/dev/null
psql -q -d $DB -f "$HERE/walkthrough.sql" >/dev/null 2>&1 || true
psql -d $DB -c "select n, case when ok then 'PASS' else 'FAIL' end as result, step from _results order by n"
fails=$(psql -At -d $DB -c "select count(*) from _results where not ok")
total=$(psql -At -d $DB -c "select count(*) from _results")
[ "$total" -ge 38 ] || { echo "Only $total steps ran (expected 38)"; exit 1; }
[ "$fails" = 0 ] || { echo "$fails step(s) failed"; exit 1; }
echo "All $total steps passed"
