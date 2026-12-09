#!/usr/bin/env bash
# PoC 2 · Targeted cache refresh: copy ONLY demo_cdm_results.cohort and demo_cdm_results.cohort_definition into the
# Demo dataset's DuckDB cache with D2E's own Prefect flow (create_cachedb_file_plugin). The ~40 demo_cdm tables, the
# other results tables and the search indexes are not rebuilt. Each of the two tables is dropped, re-created from
# Postgres, row-count checked by the flow, and its indexes copied.
#
# Run from the repository root, in bash, after poc-2/sql/01_study_process_transfer.sql:
#   bash poc-2/scripts/refresh_results_cache.sh          # asks you to type RUN
#   bash poc-2/scripts/refresh_results_cache.sh --yes    # no prompt
#
# How it is triggered: Prefect's CLI inside D2E's worker container (`prefect deployment run ... --params -`), because
# D2E's authenticated cache API always targets the dataset's CDM schema. No D2E password or token is used: the
# worker already talks to its internal Prefect server. Authorisation is therefore Docker access on this host.
#
# Runtime guards (refuses to start unless all hold):
#   * local Docker only, and the worker belongs to compose project "d2e";
#   * exactly one dataset uses schemas demo_cdm / demo_cdm_results (or DATASET_ID is set);
#   * the cache catalog is attached and already holds demo_cdm_results tables (otherwise run build_cache.py first);
#   * no create_cachedb_file_plugin run is active, and no copy-checkpoint table is left in the cache (the flow would
#     otherwise skip tables marked COMPLETE);
#   * one refresh at a time (lock directory).
# Assumes the default container names of this repository's docker-compose (project name "d2e").
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
DEPLOYMENT=create_cachedb_file_plugin/create_cachedb_file_plugin
WORKER=d2e-dataflow-gen-worker
TEMPLATE="$HERE/prefect/results_only_options.json"
LOCK="${TMPDIR:-/tmp}/poc2-results-refresh.lock"

alp() {  # read-only query against D2E's own database (portal and Prefect metadata); never selects run parameters
  docker exec -i d2e-minerva-postgres-1 psql -U postgres -d alp -v ON_ERROR_STOP=1 -At \
    -c "SET default_transaction_read_only=on" -c "$1" | grep -v '^SET$'
}
cacheq() {  # one read-only statement against trex's DuckDB over pgwire; the password is passed via the environment only
  PGPASSWORD="$(docker exec d2e-trex printenv TREX_SQL_PASSWORD)" docker exec -e PGPASSWORD d2e-webapi-init \
    psql -h d2e-trex -p 5433 -U postgres -d postgres -At -c "$1"
}
die() { echo "refusing: $*" >&2; exit 3; }

# --- guards ---------------------------------------------------------------------------------------------------
[ -z "${DOCKER_HOST:-}" ] || die "DOCKER_HOST is set; this script runs against the local D2E stack only"
[ "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$WORKER" 2>/dev/null)" = d2e ] \
  || die "$WORKER is not a container of compose project d2e"
if [ -n "${DATASET_ID:-}" ]; then
  row=$(alp "SELECT database_code || '|' || cache_id FROM portal.dataset WHERE id = '$DATASET_ID'")
else
  [ "$(alp "SELECT count(*) FROM portal.dataset WHERE schema_name = 'demo_cdm' AND result_schema_name = 'demo_cdm_results'")" = 1 ] \
    || die "expected exactly one dataset with schemas demo_cdm / demo_cdm_results; set DATASET_ID"
  row=$(alp "SELECT database_code || '|' || cache_id FROM portal.dataset WHERE schema_name = 'demo_cdm' AND result_schema_name = 'demo_cdm_results'")
fi
DB_CODE="${row%%|*}"; CACHE_ID="${row##*|}"
[[ "$DB_CODE" =~ ^[A-Za-z0-9_]+$ && "$CACHE_ID" =~ ^[A-Za-z0-9_]+$ ]] || die "could not read databaseCode / cacheId of the dataset"
[ "$(cacheq "SELECT count(*) FROM duckdb_databases() WHERE database_name = '$CACHE_ID'")" = 1 ] \
  || die "cache catalog $CACHE_ID is not attached"
[ "$(cacheq "SELECT count(*) FROM duckdb_tables() WHERE database_name = '$CACHE_ID' AND schema_name = 'demo_cdm_results'")" -gt 0 ] \
  || die "the cache has no demo_cdm_results tables yet; run the initial build first: python3 -I poc-2/scripts/build_cache.py"
[ "$(cacheq "SELECT count(*) FROM duckdb_tables() WHERE database_name = '$CACHE_ID' AND schema_name = 'demo_cdm_results' AND table_name IN ('table_copy_status', 'copy_run_status')")" = 0 ] \
  || die "copy-checkpoint tables from an earlier cache run are left in the cache; investigate before refreshing"
[ "$(alp "SELECT count(*) FROM public.flow_run fr JOIN public.flow f ON f.id = fr.flow_id WHERE f.name = 'create_cachedb_file_plugin' AND fr.state_type IN ('SCHEDULED','PENDING','RUNNING','PAUSED','CANCELLING')")" = 0 ] \
  || die "a create_cachedb_file_plugin flow run is already active"
mkdir "$LOCK" 2>/dev/null || die "another refresh holds $LOCK"
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

PARAMS=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); o=d["options"]; o["databaseCode"]=sys.argv[2]; o["cacheId"]=sys.argv[3]; o["dryRun"]=False; print(json.dumps(d))' \
  "$TEMPLATE" "$DB_CODE" "$CACHE_ID") || die "cannot build the flow parameters"
echo "dataset databaseCode=$DB_CODE cacheId=$CACHE_ID; tables: demo_cdm_results.cohort, demo_cdm_results.cohort_definition"
if [ "${1:-}" != "--yes" ]; then
  read -r -p "Type RUN to start the Prefect flow run: " answer
  [ "$answer" = RUN ] || { echo "aborted; nothing started"; exit 4; }
fi

# --- run ------------------------------------------------------------------------------------------------------
RUN_NAME="poc2-results-only-run-$(date -u +%Y%m%dT%H%M%SZ)"   # unique: the run is found by this name, not by CLI output
# TZ=UTC for this CLI process only: the worker image's /etc/timezone ("/UTC") makes the Prefect CLI crash AFTER it has
# created the flow run, while printing its confirmation. Completion is therefore read from Prefect's database.
printf '%s' "$PARAMS" | docker exec -i -e TZ=UTC "$WORKER" pixi run --manifest-path /opt/worker/pyproject.toml \
  prefect deployment run "$DEPLOYMENT" --params - --flow-run-name "$RUN_NAME" > /dev/null 2>&1
run_id=$(alp "SELECT id FROM public.flow_run WHERE name = '$RUN_NAME'")
[ "$(printf '%s' "$run_id" | grep -c .)" = 1 ] || { echo "flow run $RUN_NAME was not created; the cache is unchanged" >&2; exit 5; }
echo "flow run $run_id ($RUN_NAME) created; waiting ..."
state=""; waited=0
while [ "$waited" -le 1800 ]; do
  state=$(alp "SELECT state_type FROM public.flow_run WHERE id = '$run_id'")
  case "$state" in COMPLETED|FAILED|CRASHED|CANCELLED) break ;; esac
  sleep 5; waited=$((waited + 5))
done
echo "flow run $run_id: ${state:-unknown} after about ${waited}s"
[ "$state" = COMPLETED ] && exit 0
echo "The refresh did not complete. Do not change the cohort data; re-run this script once the cause is fixed (the flow resumes)." >&2
exit 6
