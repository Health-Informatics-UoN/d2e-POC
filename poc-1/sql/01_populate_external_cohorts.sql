-- PoC 1 · Step 2: create two synthetic "Bunny-style" external cohorts in the OMOP CDM schema (the only write).
--   900001 'EXT-SIM Concussion (378001)'      persons with >= 1 condition_occurrence of concept 378001   (852)
--   900002 'EXT-SIM Peptic ulcer (4027663)'   persons with >= 1 condition_occurrence of concept 4027663  (802)
-- Each person enters each cohort once. Start date = earliest diagnosis date for the concept; end date = end of the
-- observation period covering that date (or the start date if none covers it). Only persons in demo_cdm.person.
-- One transaction. Aborts, changing nothing, if 900001/900002 are already in use.
-- The "poc":"d2e-external-cohort" tag in cohort_definition_syntax is required by PoC 2's Study Process.
BEGIN;

-- Abort instead of overwriting an existing cohort.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM demo_cdm.cohort_definition
    WHERE cohort_definition_id IN (900001, 900002)
  ) OR EXISTS (
    SELECT 1 FROM demo_cdm.cohort
    WHERE cohort_definition_id IN (900001, 900002)
  ) THEN
    RAISE EXCEPTION 'PoC cohort IDs 900001/900002 are already in use';
  END IF;
END $$;

INSERT INTO demo_cdm.cohort_definition (
  cohort_definition_id, cohort_definition_name,
  cohort_definition_description, definition_type_concept_id,
  cohort_definition_syntax, subject_concept_id, cohort_initiation_date
) VALUES
  (900001, 'EXT-SIM Concussion (378001)',
   'Synthetic external cohort for a local D2E test', 0,
   '{"source":"bunny-simulated","poc":"d2e-external-cohort","criteria":{"condition_concept_id":378001}}',
   0, CURRENT_DATE),
  (900002, 'EXT-SIM Peptic ulcer (4027663)',
   'Synthetic external cohort for a local D2E test', 0,
   '{"source":"bunny-simulated","poc":"d2e-external-cohort","criteria":{"condition_concept_id":4027663}}',
   0, CURRENT_DATE);

WITH target_cohorts (cohort_definition_id, condition_concept_id) AS (
  VALUES (900001, 378001), (900002, 4027663)
), first_diagnosis AS (
  SELECT t.cohort_definition_id,
         p.person_id,
         MIN(c.condition_start_date)::date AS start_date
  FROM target_cohorts AS t
  JOIN demo_cdm.condition_occurrence AS c
    ON c.condition_concept_id = t.condition_concept_id
  JOIN demo_cdm.person AS p ON p.person_id = c.person_id
  WHERE c.condition_start_date IS NOT NULL
  GROUP BY t.cohort_definition_id, p.person_id
)
INSERT INTO demo_cdm.cohort (
  cohort_definition_id, subject_id, cohort_start_date, cohort_end_date
)
SELECT f.cohort_definition_id,
       f.person_id,
       f.start_date,
       COALESCE((
         SELECT op.observation_period_end_date
         FROM demo_cdm.observation_period AS op
         WHERE op.person_id = f.person_id
           AND f.start_date BETWEEN op.observation_period_start_date
                                AND op.observation_period_end_date
         ORDER BY op.observation_period_end_date DESC,
                  op.observation_period_id
         LIMIT 1
       ), f.start_date)
FROM first_diagnosis AS f;

COMMIT;
