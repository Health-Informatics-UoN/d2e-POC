-- PoC 1 · Step 1: check the demo population and that cohort IDs 900001/900002 are still free (read-only).
-- Expected: total_patients = 2694, and no rows for 900001/900002 in either query.
SET default_transaction_read_only = on;

SELECT COUNT(*) AS total_patients FROM demo_cdm.person;

SELECT cohort_definition_id, cohort_definition_name
FROM demo_cdm.cohort_definition
WHERE cohort_definition_id IN (900001, 900002);

SELECT cohort_definition_id, COUNT(*) AS membership_rows
FROM demo_cdm.cohort
WHERE cohort_definition_id IN (900001, 900002)
GROUP BY cohort_definition_id;
