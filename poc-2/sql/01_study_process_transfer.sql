-- PoC 2 · Phase 2 · Study Process v0: copy external cohorts 900001 and 900002 from the OMOP CDM schema
-- (demo_cdm) into the OMOP results schema (demo_cdm_results), preserving exact membership.
--
-- WRITE SCRIPT (demo_cdm_results only). Run from the repository root:
--   docker exec -i d2e-demodb psql -U postgres -d postgres -v ON_ERROR_STOP=1 -e -f - < poc-2/sql/01_study_process_transfer.sql
--
-- Guarantees:
--   * One transaction. Every check raises an exception on failure; psql stops (ON_ERROR_STOP) and nothing is committed.
--   * Reads demo_cdm.cohort / demo_cdm.cohort_definition; never writes them.
--   * Writes only rows with cohort_definition_id 900001 or 900002 in demo_cdm_results.cohort / cohort_definition.
--   * Copies every column unchanged: cohort_definition_id, subject_id (integer -> bigint, same value),
--     cohort_start_date, cohort_end_date; and all 7 cohort_definition columns.
--   * Aborts, changing nothing, if the destination already holds
--       - a definition for these ids that differs from the source (an unrelated cohort), or
--       - membership rows for these ids without a definition (e.g. an ATLAS-generated cohort).
--   * Idempotent: a rerun on unchanged source data inserts 0 and deletes 0 rows. If the source membership of a
--     PoC cohort changed, that cohort's destination membership is replaced (its definition must still match).
--   * Verifies, inside the transaction, that destination = source before COMMIT.

BEGIN;

-- 1. Guard (reads only) ---------------------------------------------------------------------------
DO $guard$
DECLARE
  ids CONSTANT int[] := ARRAY[900001, 900002];
  n   bigint;
  r   record;
BEGIN
  -- 1a. Source definitions: exactly one per id, each carrying the PoC provenance marker.
  FOR r IN SELECT i AS id, (SELECT count(*) FROM demo_cdm.cohort_definition d WHERE d.cohort_definition_id = i) AS defs
             FROM unnest(ids) i LOOP
    IF r.defs <> 1 THEN
      RAISE EXCEPTION 'Source: cohort % has % definition rows in demo_cdm.cohort_definition (expected 1)', r.id, r.defs;
    END IF;
  END LOOP;
  SELECT count(*) INTO n FROM demo_cdm.cohort_definition
   WHERE cohort_definition_id = ANY (ids)
     AND coalesce(cohort_definition_syntax, '') NOT LIKE '%"poc":"d2e-external-cohort"%';
  IF n > 0 THEN
    RAISE EXCEPTION 'Source: % definition(s) for % lack the PoC provenance marker; refusing to copy', n, ids;
  END IF;

  -- 1b. Source membership: every id has members; no exact duplicate rows.
  FOR r IN SELECT i AS id, (SELECT count(*) FROM demo_cdm.cohort c WHERE c.cohort_definition_id = i) AS rows_
             FROM unnest(ids) i LOOP
    IF r.rows_ = 0 THEN
      RAISE EXCEPTION 'Source: cohort % has no membership rows', r.id;
    END IF;
  END LOOP;
  SELECT count(*) - count(DISTINCT (cohort_definition_id, subject_id, cohort_start_date, cohort_end_date)) INTO n
    FROM demo_cdm.cohort WHERE cohort_definition_id = ANY (ids);
  IF n > 0 THEN
    RAISE EXCEPTION 'Source: % exact duplicate membership row(s) for %', n, ids;
  END IF;

  -- 1c. Destination definitions: absent, or exactly one row identical to the source.
  FOR r IN SELECT i AS id, (SELECT count(*) FROM demo_cdm_results.cohort_definition d WHERE d.cohort_definition_id = i) AS defs
             FROM unnest(ids) i LOOP
    IF r.defs > 1 THEN
      RAISE EXCEPTION 'Destination: cohort % has % definition rows in demo_cdm_results.cohort_definition', r.id, r.defs;
    END IF;
  END LOOP;
  SELECT count(*) INTO n
    FROM demo_cdm_results.cohort_definition d
   WHERE d.cohort_definition_id = ANY (ids)
     AND NOT EXISTS (
           SELECT 1 FROM demo_cdm.cohort_definition s
            WHERE s.cohort_definition_id = d.cohort_definition_id
              AND s.cohort_definition_name        IS NOT DISTINCT FROM d.cohort_definition_name
              AND s.cohort_definition_description IS NOT DISTINCT FROM d.cohort_definition_description
              AND s.definition_type_concept_id    IS NOT DISTINCT FROM d.definition_type_concept_id
              AND s.cohort_definition_syntax      IS NOT DISTINCT FROM d.cohort_definition_syntax
              AND s.subject_concept_id            IS NOT DISTINCT FROM d.subject_concept_id
              AND s.cohort_initiation_date        IS NOT DISTINCT FROM d.cohort_initiation_date);
  IF n > 0 THEN
    RAISE EXCEPTION 'Destination: % definition(s) for % differ from the source (unrelated cohort); refusing to overwrite', n, ids;
  END IF;

  -- 1d. Destination membership must belong to a destination definition (otherwise it is not ours).
  SELECT count(*) INTO n
    FROM demo_cdm_results.cohort c
   WHERE c.cohort_definition_id = ANY (ids)
     AND NOT EXISTS (SELECT 1 FROM demo_cdm_results.cohort_definition d WHERE d.cohort_definition_id = c.cohort_definition_id);
  IF n > 0 THEN
    RAISE EXCEPTION 'Destination: % membership row(s) for % have no definition (unrelated cohort, e.g. ATLAS-generated); refusing to overwrite', n, ids;
  END IF;

  RAISE NOTICE 'Guard passed: source has the PoC cohorts %; destination is free or holds an identical PoC copy', ids;
END
$guard$;

-- 2. Definitions: insert the ones that are not there yet (an identical copy is left as is) -------------
WITH ins AS (
  INSERT INTO demo_cdm_results.cohort_definition
         (cohort_definition_id, cohort_definition_name, cohort_definition_description, definition_type_concept_id,
          cohort_definition_syntax, subject_concept_id, cohort_initiation_date)
  SELECT s.cohort_definition_id, s.cohort_definition_name, s.cohort_definition_description, s.definition_type_concept_id,
         s.cohort_definition_syntax, s.subject_concept_id, s.cohort_initiation_date
    FROM demo_cdm.cohort_definition s
   WHERE s.cohort_definition_id IN (900001, 900002)
     AND NOT EXISTS (SELECT 1 FROM demo_cdm_results.cohort_definition d WHERE d.cohort_definition_id = s.cohort_definition_id)
  RETURNING cohort_definition_id
)
SELECT 'definitions inserted' AS step, count(*) AS n FROM ins;

-- 3. Membership: for each PoC id whose destination rows differ from the source (as multisets),
--    replace that id's destination rows with the source rows. Identical ids are left untouched.
WITH ids(id) AS (VALUES (900001), (900002)),
changed AS (
  SELECT i.id
    FROM ids i
   WHERE EXISTS (
           (SELECT cohort_definition_id, subject_id::bigint, cohort_start_date, cohort_end_date
              FROM demo_cdm.cohort WHERE cohort_definition_id = i.id
            EXCEPT ALL
            SELECT cohort_definition_id, subject_id, cohort_start_date, cohort_end_date
              FROM demo_cdm_results.cohort WHERE cohort_definition_id = i.id)
           UNION ALL
           (SELECT cohort_definition_id, subject_id, cohort_start_date, cohort_end_date
              FROM demo_cdm_results.cohort WHERE cohort_definition_id = i.id
            EXCEPT ALL
            SELECT cohort_definition_id, subject_id::bigint, cohort_start_date, cohort_end_date
              FROM demo_cdm.cohort WHERE cohort_definition_id = i.id))
),
del AS (
  DELETE FROM demo_cdm_results.cohort d USING changed WHERE d.cohort_definition_id = changed.id RETURNING 1
),
ins AS (
  INSERT INTO demo_cdm_results.cohort (cohort_definition_id, subject_id, cohort_start_date, cohort_end_date)
  SELECT c.cohort_definition_id, c.subject_id, c.cohort_start_date, c.cohort_end_date
    FROM demo_cdm.cohort c JOIN changed ON c.cohort_definition_id = changed.id
  RETURNING 1
)
SELECT 'membership rows deleted' AS step, (SELECT count(*) FROM del) AS n
UNION ALL
SELECT 'membership rows inserted', (SELECT count(*) FROM ins);

-- 4. Verify inside the transaction; any mismatch rolls everything back ------------------------------
DO $verify$
DECLARE
  ids CONSTANT int[] := ARRAY[900001, 900002];
  n   bigint;
  r   record;
BEGIN
  SELECT count(*) INTO n FROM (
    (SELECT cohort_definition_id, subject_id::bigint, cohort_start_date, cohort_end_date
       FROM demo_cdm.cohort WHERE cohort_definition_id = ANY (ids)
     EXCEPT ALL
     SELECT cohort_definition_id, subject_id, cohort_start_date, cohort_end_date
       FROM demo_cdm_results.cohort WHERE cohort_definition_id = ANY (ids))
    UNION ALL
    (SELECT cohort_definition_id, subject_id, cohort_start_date, cohort_end_date
       FROM demo_cdm_results.cohort WHERE cohort_definition_id = ANY (ids)
     EXCEPT ALL
     SELECT cohort_definition_id, subject_id::bigint, cohort_start_date, cohort_end_date
       FROM demo_cdm.cohort WHERE cohort_definition_id = ANY (ids))) diff;
  IF n > 0 THEN
    RAISE EXCEPTION 'Verification failed: % membership row(s) differ between source and destination; rolled back', n;
  END IF;

  SELECT count(*) INTO n
    FROM demo_cdm_results.cohort_definition d
    JOIN demo_cdm.cohort_definition s ON s.cohort_definition_id = d.cohort_definition_id
   WHERE d.cohort_definition_id = ANY (ids)
     AND s.cohort_definition_name        IS NOT DISTINCT FROM d.cohort_definition_name
     AND s.cohort_definition_description IS NOT DISTINCT FROM d.cohort_definition_description
     AND s.definition_type_concept_id    IS NOT DISTINCT FROM d.definition_type_concept_id
     AND s.cohort_definition_syntax      IS NOT DISTINCT FROM d.cohort_definition_syntax
     AND s.subject_concept_id            IS NOT DISTINCT FROM d.subject_concept_id
     AND s.cohort_initiation_date        IS NOT DISTINCT FROM d.cohort_initiation_date;
  IF n <> array_length(ids, 1)
     OR (SELECT count(*) FROM demo_cdm_results.cohort_definition WHERE cohort_definition_id = ANY (ids)) <> array_length(ids, 1) THEN
    RAISE EXCEPTION 'Verification failed: destination definitions for % are not exactly one identical copy each; rolled back', ids;
  END IF;

  FOR r IN SELECT cohort_definition_id AS id, count(*) AS rows_, count(DISTINCT subject_id) AS subjects
             FROM demo_cdm_results.cohort WHERE cohort_definition_id = ANY (ids) GROUP BY 1 ORDER BY 1 LOOP
    RAISE NOTICE 'Verified cohort %: % membership rows (% subjects) identical to the source; definition identical', r.id, r.rows_, r.subjects;
  END LOOP;
END
$verify$;

COMMIT;
