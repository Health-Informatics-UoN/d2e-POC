# PoC 1: externally generated (Bunny-style) cohorts in D2E Patient Analytics

Issue: [Health-Informatics-UoN/d2e-deployment#3](https://github.com/Health-Informatics-UoN/d2e-deployment/issues/3)

**Question.** If an external process writes cohort definitions and exact patient membership into the OMOP CDM cohort tables, can D2E discover those cohorts, filter patients, show analytics and persist the selected filters? The test conditions are that Bunny never calls D2E and the cohorts are not regenerated in ATLAS.

**How.** Two synthetic cohorts are written into `demo_cdm.cohort_definition` and `demo_cdm.cohort`. D2E's cache refresh copies them into DuckDB, and an additional **External Cohort** filter card reads them in Patient Analytics. There is no D2E code change, and the original configurations stay untouched.

| Cohort id | Name | Membership rule | Patients |
|---|---|---|---|
| 900001 | `EXT-SIM Concussion (378001)` | At least one `condition_occurrence` with concept 378001 | 852 (446 F / 406 M) |
| 900002 | `EXT-SIM Peptic ulcer (4027663)` | At least one `condition_occurrence` with concept 4027663 | 802 (401 F / 401 M) |

Each person enters each cohort once:

- **Start date:** the earliest diagnosis date for that concept.
- **End date:** the end of the observation period covering the start date, or the start date itself if no period covers it.
- **Who is included:** only persons present in `demo_cdm.person`.

## Overview

| Part | Where | What |
|---|---|---|
| 1 | Terminal | Install and start D2E 0.18.14-beta |
| 2 | Terminal + browser | Load the Demo dataset, sign in, look at the starting point |
| 3 | Terminal | **Populate the database**: `bash poc-1/scripts/populate_cohorts.sh` |
| 4 | Browser (or terminal) | Refresh the Demo dataset's DuckDB cache |
| 5 | Browser | Create the CDM configuration `OMOP_DM_EXTERNAL_COHORT_POC` |
| 6 | Browser | Create the Cohort Builder configuration `OMOP_EXTERNAL_COHORT_POC` |
| 7 | Browser | Assign it to the Demo dataset |
| 8 | Browser | Test in Patient Analytics (Tests 1–8) |

Run every terminal command from the repository root. You need Docker, bash and Python 3 (standard library only).

## Part 1: install and start D2E (terminal)

Follow the repository `README.md`. In short:

1. Download the `d2e` CLI for your platform, save it as `./d2e`, and run `chmod +x ./d2e`.
2. Run the setup commands:

```bash
./d2e init          # once per install: creates .env / .env.keys (never commit them)
./d2e -e pull
./d2e -e start
```

Wait until the containers are healthy:

```bash
docker ps -a --filter label=com.docker.compose.project=d2e --format '{{.Names}}\t{{.Status}}'
```

The scripts assume the default container names, in particular `d2e-demodb` (the demo OMOP Postgres) and `d2e-minerva-postgres-1`. If yours differ, set `DEMODB_CONTAINER` for Part 3.

## Part 2: load the Demo dataset and sign in

1. **Terminal:** run `./d2e setupdemo`. This loads the demo OMOP data and creates one dataset, **Demo dataset**, with CDM schema `demo_cdm` and results schema `demo_cdm_results`.
2. **Browser:** open <https://localhost> and accept the self-signed certificate warning. It redirects to `/d2e/portal/`.
3. Sign in as `admin` with the default password from the repository `README.md`, then change it. You need this **System Admin** account for Parts 4–7.
4. Open **System admin → Dataset overview** (`/d2e/portal/systemadmin/dataset-overview`) and check that **Demo dataset** is listed.
5. *Optional starting point:* open **Cohorts → New cohort** (`/d2e/portal/researcher/cohort`) with Demo dataset selected. The counter shows **2,694 / 2,694**. Adding the original **Cohort** card does not work on this dataset: the count shows `--` and the cohort list never loads. That card reads the OMOP *results* schema, which the cache does not contain. This is why PoC 1 adds a separate card.

## Part 3: populate the database (terminal)

```bash
bash poc-1/scripts/populate_cohorts.sh
```

The script runs three SQL files against `d2e-demodb`, in order. You can also run them one at a time with `docker exec -i d2e-demodb psql -U postgres -d postgres -v ON_ERROR_STOP=1 -f - < <file>`.

| File | Kind | Expected |
|---|---|---|
| `sql/00_check_baseline.sql` | read-only | `total_patients` = **2694**; no rows for 900001/900002 |
| `sql/01_populate_external_cohorts.sql` | **write**, one transaction | `INSERT 0 2`, `INSERT 0 1654`, `COMMIT`. It aborts, changing nothing, if 900001/900002 are already in use |
| `sql/02_check_counts.sql` | read-only | 900001 = **852** (446 F, 406 M); 900002 = **802** (401 F, 401 M); `union_or` = **1382**; `intersection_and` = **272** |

The definitions carry `"poc":"d2e-external-cohort"` in `cohort_definition_syntax`. Keep it: PoC 2 uses it to recognise these cohorts.

Patient Analytics does not see the new rows yet, because it queries D2E's DuckDB cache, not Postgres.

## Part 4: refresh the Demo dataset's cache

First, find out whether the portal's **Refresh cache** is safe to use. The check is read-only and prints only `t` or `f`:

```bash
docker exec d2e-minerva-postgres-1 psql -U postgres -d alp -At -c "SELECT bool_or(password LIKE 'ENC(%') FROM webapi.source"
```

**`f` (the normal case right after `setupdemo`, with no D2E restart since):** use the portal button.

1. Open **System admin → Dataset overview** (`/d2e/portal/systemadmin/dataset-overview`) and find **Demo dataset**.
2. Open its action menu, select **Refresh cache**, and confirm. Click it **once**.
3. Wait 1–2 minutes before testing. The button returns immediately, but copying continues in the background.

**`t` (D2E has been restarted since `setupdemo`):** do **not** use **Refresh cache** or ATLAS **Build Cache**. In 0.18.14-beta they then fail on encrypted source credentials and detach the dataset's cache. Use D2E's Prefect cache flow instead:

```bash
python3 -I poc-1/scripts/build_cache.py     # type RUN CACHEDB, sign in as admin; waits until "COMPLETED" (about 1 minute)
```

**Expected either way:** the `demo_cdm` schema is copied into DuckDB, including `cohort` (1,654 rows) and `cohort_definition` (2 rows). Part 8 confirms it from the user's side.

## Part 5: create the CDM configuration (browser)

This step leaves `OMOP_DM` untouched. *Duplicate* makes a copy, and *Import* on the copy's row adds a new version to the copy only. `config/cdm_config_import.json` is the stock `OMOP_DM` plus the `cdmcohort` interaction, whose `@CDMCOHORT` maps to `$$SCHEMA$$.cohort`. The names are looked up through D2E's built-in `@CDM_COHORT_DEF`.

1. Open **System admin → CDM config** (route `…/systemadmin/cdm-config`).
2. On the **OMOP_DM** row, click **Duplicate**. Base it on its active version and name it `OMOP_DM_EXTERNAL_COHORT_POC`.
3. In the editor that opens, click **Save** without changing anything.
4. On the **`OMOP_DM_EXTERNAL_COHORT_POC`** row (**not** `OMOP_DM`), click **Import**.
   - Check that the name field shows the copy's name.
   - Paste the whole contents of `poc-1/config/cdm_config_import.json`.
   - Click **Import**.
5. Check that the filter card **External Cohort** and the placeholder `@CDMCOHORT` are present. Then **Save** and **Activate** this new version.

If you see "Configuration name already exists", you clicked Import on the wrong row. Each extra Import only adds another version, so activate the right one.

## Part 6: create the Cohort Builder configuration (browser)

1. Open **System admin → Cohort builder config** (route `…/systemadmin/pa-config`).
2. In **Data model configuration** (top left), select `OMOP_DM_EXTERNAL_COHORT_POC` and its active version.
3. Click **Import configuration** in the top toolbar, paste the whole contents of `poc-1/config/cohort_builder_config_import.json`, and click **Import**.
4. On the **Details** tab, set the name to `OMOP_EXTERNAL_COHORT_POC`.
5. On the **Filter cards** tab:
   - **External Cohort** is present alongside the original **Cohort** card, listed after it, and visible/enabled. It does not need to be a default card.
   - It refers to `patient.interactions.cdmcohort` and shows four fields: *External Cohort Definition*, *Subject ID*, *Start Date* and *End Date*.
6. **Save**. If your UI shows a separate **Activate** control, activate the configuration as well.

## Part 7: assign it to the Demo dataset (browser)

1. Open **System admin → Datasets / Dataset overview**. Find **Demo dataset** and choose **Actions → Update dataset**; some builds call it **Update dataset metadata**.
2. Set **Patient Analysis config / Cohort builder config** to `OMOP_EXTERNAL_COHORT_POC`.
3. Leave every other setting unchanged and click **Save**. Confirm the success message.

Only the Demo dataset changes. Other datasets keep the original configurations.

## Part 8: test in Patient Analytics (browser)

Open **Cohorts → New cohort** (`/d2e/portal/researcher/cohort`) with **Demo dataset** selected. Clear any optional inclusion/exclusion cards, and leave **Basic Data → Gender = All**. If a chart shows `--` on the first load, reload the page once.

| # | Test | Steps | Expected |
|---|---|---|---|
| 1 | Baseline | Look at the patient counter (top right) | **2,694 / 2,694** |
| 2 | Discover the cohorts | **Add Filters** (bottom left) → **External Cohort**; it appears as *External Cohort A*. Open **External Cohort Definition** with an empty search | Both *EXT-SIM Concussion (378001)* and *EXT-SIM Peptic ulcer (4027663)* are listed |
| 3 | Concussion | Select only Concussion | **852 / 2,694**. Gender × Age chart: 446 female, 406 male |
| 4 | Peptic ulcer | Remove Concussion (× on its chip) and select only Peptic ulcer | **802 / 2,694**. 401 female, 401 male |
| 5 | Either cohort (OR) | Keep one card and select **both** values in it | **1,382 / 2,694** |
| 6 | Both cohorts (AND) | Leave only Concussion in card A. Add a second External Cohort card (B) with Peptic ulcer; keep both in the inclusion group | **272 / 2,694** |
| 7 | With gender | Remove card B (card menu); the count returns to 852. In the existing **Basic Data → Gender** at the top of the sidebar (not via Add Filters), select Female | **446 / 2,694**. Back to All gives 852 |
| 8 | Bookmark | With Concussion only and Gender = All (852), click **Save** (bottom left) and name it `EXT-SIM concussion PoC`. Reload or go back to Cohorts, then reopen it | The External Cohort = Concussion filter is restored; **852 / 2,694** |

**Always pick values from the dropdown.** Text that is typed but not picked becomes a literal filter. Typed search is fuzzy: `Concussion` finds 900001 only, and `Peptic` finds 900002 only.

The charts and the Patient List work with the External Cohort columns. The original **Cohort** card still reads the results schema, so it lists nothing; PoC 2 changes that.

## Re-running

- **Part 3** is safe to re-run. When 900001/900002 already exist, the script only prints the current counts.
- **To start Part 3 from scratch** (only before PoC 2, which copies these rows to `demo_cdm_results`), delete the two cohorts in `demo_cdm` first, then run Part 4 again:

  ```sql
  DELETE FROM demo_cdm.cohort WHERE cohort_definition_id IN (900001, 900002);
  DELETE FROM demo_cdm.cohort_definition WHERE cohort_definition_id IN (900001, 900002);
  ```

- **After any change to the cohort rows**, run Part 4 again. The cache is never refreshed automatically.

## Files

| Path | Purpose |
|---|---|
| `scripts/populate_cohorts.sh` | Part 3: runs the three SQL files in order |
| `sql/00_check_baseline.sql`, `sql/01_populate_external_cohorts.sql`, `sql/02_check_counts.sql` | Part 3: baseline (read-only), populate (write), counts (read-only) |
| `scripts/build_cache.py` | Part 4 when Refresh cache is unsafe: D2E's Prefect cache flow via `/jobplugins/cachedb/create-file`, signing in as a system admin |
| `config/cdm_config_import.json` | Part 5: stock `OMOP_DM` plus the External Cohort interaction (additions only) |
| `config/cohort_builder_config_import.json` | Part 6: stock `OMOP` Cohort Builder config plus the External Cohort card (additions only) |
