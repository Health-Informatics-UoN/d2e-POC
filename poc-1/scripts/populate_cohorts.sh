#!/usr/bin/env bash
# PoC 1 · Populate the two synthetic external cohorts in the OMOP CDM schema of the Demo dataset.
#
# Runs, in order, against the demo OMOP Postgres (database "postgres", schema demo_cdm):
#   1. sql/00_check_baseline.sql            read-only: 2,694 persons; IDs 900001/900002 still free
#   2. sql/01_populate_external_cohorts.sql the only write: 2 definitions + 1,654 membership rows, one transaction
#   3. sql/02_check_counts.sql              read-only: 852 / 802 / 1,382 OR / 272 AND, by gender
#
# Run from the repository root:   bash poc-1/scripts/populate_cohorts.sh
# Optional: DEMODB_CONTAINER=<name> if your demo database container is not called d2e-demodb.
# Stops before writing if 900001/900002 already exist (the SQL would refuse anyway); nothing is overwritten.
set -euo pipefail
SQL_DIR="$(cd "$(dirname "$0")/../sql" && pwd)"
DB="${DEMODB_CONTAINER:-d2e-demodb}"
psql_run() { docker exec -i "$DB" psql -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }

docker inspect "$DB" >/dev/null 2>&1 || { echo "container $DB not found (set DEMODB_CONTAINER)" >&2; exit 2; }

echo "== 1/3 baseline (read-only)"
psql_run -f - < "$SQL_DIR/00_check_baseline.sql"

in_use=$(psql_run -At -c "SELECT count(*) FROM demo_cdm.cohort_definition WHERE cohort_definition_id IN (900001, 900002)")
if [ "$in_use" != 0 ]; then
  echo "Cohort IDs 900001/900002 already exist in demo_cdm: nothing to do (see the counts below)."
  echo "== 3/3 counts (read-only)"
  psql_run -f - < "$SQL_DIR/02_check_counts.sql"
  exit 0
fi

echo "== 2/3 populate cohorts 900001 and 900002 (write)"
psql_run -f - < "$SQL_DIR/01_populate_external_cohorts.sql"

echo "== 3/3 counts (read-only)"
psql_run -f - < "$SQL_DIR/02_check_counts.sql"
echo "Done. Expected: 852 (446 F / 406 M), 802 (401 F / 401 M), union_or 1382, intersection_and 272."
echo "Next: refresh the Demo dataset's cache (poc-1/README.md, Part 4)."
