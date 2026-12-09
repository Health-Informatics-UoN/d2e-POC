-- PoC 1 · Step 3: check the inserted cohorts (read-only).
-- Expected: 900001 = 852 (446 female, 406 male); 900002 = 802 (401 female, 401 male); union_or = 1382; intersection_and = 272.
SET default_transaction_read_only = on;

SELECT d.cohort_definition_id, d.cohort_definition_name,
       COUNT(DISTINCT c.subject_id) AS patients,
       COUNT(DISTINCT CASE WHEN p.gender_concept_id = 8532
                           THEN c.subject_id END) AS female,
       COUNT(DISTINCT CASE WHEN p.gender_concept_id = 8507
                           THEN c.subject_id END) AS male
FROM demo_cdm.cohort_definition d
LEFT JOIN demo_cdm.cohort c USING (cohort_definition_id)
LEFT JOIN demo_cdm.person p ON p.person_id = c.subject_id
WHERE d.cohort_definition_id IN (900001, 900002)
GROUP BY d.cohort_definition_id, d.cohort_definition_name
ORDER BY d.cohort_definition_id;

SELECT COUNT(DISTINCT subject_id) AS union_or
FROM demo_cdm.cohort
WHERE cohort_definition_id IN (900001, 900002);

SELECT COUNT(*) AS intersection_and
FROM (
  SELECT subject_id FROM demo_cdm.cohort
  WHERE cohort_definition_id IN (900001, 900002)
  GROUP BY subject_id
  HAVING COUNT(DISTINCT cohort_definition_id) = 2
) s;
