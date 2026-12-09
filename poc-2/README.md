# PoC 2: PoC 1 cohorts through the OMOP results schema into D2E's original Cohort card

This PoC follows the route OMOP CDM → **Study Process** → OMOP results schema → DuckDB cache → D2E Patient Analytics:

1. The PoC 1 cohorts 900001 and 900002 are copied unchanged from `demo_cdm` to `demo_cdm_results` by a guarded SQL Study Process. Ids, `subject_id` values and both dates are preserved.
2. Only `demo_cdm_results.cohort` and `cohort_definition` are refreshed in the DuckDB cache, with D2E's own Prefect cache flow.
3. The cohorts are then usable in D2E's **original Cohort** filter card.

There is no D2E code or configuration change.

## Prerequisites

- **PoC 1 completed** (`../poc-1/README.md`, Parts 1–7):
  - cohorts 900001/900002 are in `demo_cdm` with the PoC tag;
  - the Demo dataset uses Cohort Builder config `OMOP_EXTERNAL_COHORT_POC`. That config keeps the original **Cohort** card unchanged; PoC 2 was demonstrated with it.
- **The same environment as PoC 1:** D2E 0.18.14-beta from this repository, the Demo dataset (`demo_cdm` / `demo_cdm_results`), default container names (project `d2e`, plus `d2e-trex` and `d2e-webapi-init`), and Docker, bash and Python 3 on the host. Run commands from the repository root.
- **Optional environment variables:**
  - `DATASET_ID`, if more than one dataset uses those schemas;
  - `D2E_BASE_URL`, only for `build_cache.py` (default `https://localhost`).

  No passwords or tokens go in the environment.

## Steps

### 1. Study Process: copy the cohorts to `demo_cdm_results`

```bash
docker exec -i d2e-demodb psql -U postgres -d postgres -v ON_ERROR_STOP=1 -e -f - < poc-2/sql/01_study_process_transfer.sql
```

**Expected:**

- `Guard passed`;
- `definitions inserted | 2`;
- `membership rows deleted | 0` and `membership rows inserted | 1654`;
- `Verified cohort 900001: 852 membership rows (852 subjects)` and `Verified cohort 900002: 802 membership rows (802 subjects)`;
- `COMMIT`.

**Runtime guards** (all inside one transaction; any failure commits nothing):

- The script writes only ids 900001 and 900002 in `demo_cdm_results`.
- It refuses if the source lacks the PoC tag, or if the destination holds a different cohort under those ids.
- It checks that destination = source before `COMMIT`.

A rerun on unchanged data inserts and deletes 0 rows.

### 2. Make the cohorts visible in the cache

**Normal case** (PoC 1 Part 4 used `build_cache.py`, so the results schema is already in the cache): refresh only the two results tables.

```bash
bash poc-2/scripts/refresh_results_cache.sh        # type RUN
```

It prints `flow run <id>: COMPLETED` after about 30–60 s. The script starts the Prefect flow `create_cachedb_file_plugin` with `prefect/results_only_options.json` (schema `demo_cdm_results`, tables `cohort` and `cohort_definition`), filling in the dataset's `databaseCode` and `cacheId`. It goes through the Prefect CLI in the worker container, because D2E's authenticated cache API always targets the CDM schema. It needs no password; Docker access on this host is the authorisation.

**Initial setup.** Use this if PoC 1 Part 4 used the portal's **Refresh cache**, which copies only the CDM schema, or if the cache has never been built with `build_cache.py`. The refresh script then refuses with "the cache has no demo_cdm_results tables yet". Run the full build instead. It copies the results schema, including the new rows, so no targeted refresh is needed afterwards.

```bash
python3 -I poc-2/scripts/build_cache.py            # type RUN CACHEDB, sign in as a D2E system administrator
```

The cache is **never refreshed automatically**. Repeat step 2 after every Study Process run that changes data. Do not use the portal's "Refresh cache" or ATLAS "Build Cache": they fail in 0.18.14-beta after a restart and detach the cache.

### 3. Open the cohorts in D2E

Open **Patient Analytics** for the Demo dataset. The base population is **2,694**; reload once if a chart shows `--`. Then add the original **Cohort** card.

| Filter | Patients |
|---|---|
| Cohort list | exactly *EXT-SIM Concussion (378001)* and *EXT-SIM Peptic ulcer (4027663)* |
| Cohort = Concussion | **852** (female 446, male 406) |
| Cohort = Peptic ulcer | **802** (female 401, male 401) |
| One Cohort card with both selected (OR) | **1,382** |
| Two Cohort cards, one per cohort (AND) | **272** |
| Concussion + Basic Data → Gender = FEMALE | **446** |

PoC 1's **External Cohort** card keeps working with the same numbers.

## Notes

- **Short query errors during the refresh.** Each table is dropped and re-created, so a Cohort-card query issued during the refresh can briefly fail. Refresh in a quiet moment.
- **Failed refresh.** If the refresh fails, don't change the cohort rows; re-run the script once the cause is fixed. The flow resumes tables it already finished, so it must see the same source data.
