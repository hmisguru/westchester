-- Hand-written, NOT generated from a wcdash YAML -- feeds the Homeless
-- dashboard's Overview tab "Single Adults by Project Type, Over Time" and
-- "Families by Project Type, Over Time" charts, per explicit request
-- ("create a version of 'People Served by Project Type, Over Time' but
-- for Single Adults. Do the same for 'Households Served by Project Type,
-- Over Time' but for Families"). The monthly trend-chart analog of
-- sql/homeless_single_family.sql, the same way sql/homeless_trend.sql is
-- the monthly analog of sql/homeless_reach.sql -- see that pairing for
-- the general pattern this file repeats.
--
-- 12 trailing COMPLETE calendar months, project_type as its own output
-- dimension (one row per month x project type, for the chart's own color
-- encoding) -- identical `export_info`/`latest_complete_month`/`months`/
-- `periods`/`qualifying_projects` CTEs to sql/homeless_trend.sql, copied
-- verbatim rather than factored out (this dashboard has no shared-SQL-
-- fragment mechanism; every sql/homeless_*.sql file is self-contained).
--
-- Single Adults / Families classification, household membership, and the
-- age reference date are copied from sql/homeless_single_family.sql
-- verbatim (its own header documents the full rationale, including why
-- the household-membership exit test needs a uniform inclusive `>=`
-- rather than this dashboard's usual Street-Outreach-only exemption) --
-- just with `period` now meaning a calendar MONTH instead of a fiscal
-- year, and `rep`/`household_members`/`household_size` all partitioned by
-- (PersonalID, period, project_type), matching sql/homeless_trend.sql's
-- own per-project-type partitioning rather than sql/homeless_single_family.sql's
-- own per-person-total-across-all-types partitioning -- needed here since
-- project_type is this chart's own dimension, not folded into a single
-- filtered total the way the Overview tab's own tiles collapse it.
--
-- This query never references the household_type filter at all (not even
-- by name in Jinja double-brace syntax anywhere in this header comment --
-- see sql/homeless_single_family.sql's own header for why), so both new
-- charts ignore that filter entirely, same as the two Single Adults/
-- Families tiles above them -- and the same filter-blind dedup benefit
-- applies (4 distinct executions per build instead of 16).
--
-- Every (month, project_type) combination the current Project Type filter
-- allows is in the output even when genuinely zero people qualify that
-- month, same `period_types` cross-join + LEFT JOIN zero-fill pattern
-- sql/homeless_trend.sql's own header documents.
WITH export_info AS (
  SELECT MAX(ExportEndDate) AS export_end FROM wchmiscsv.Export
),
latest_complete_month AS (
  SELECT IF(
    export_end = LAST_DAY(export_end, MONTH),
    DATE_TRUNC(export_end, MONTH),
    DATE_SUB(DATE_TRUNC(export_end, MONTH), INTERVAL 1 MONTH)
  ) AS m_start
  FROM export_info
),
months AS (
  SELECT DATE_SUB(m_start, INTERVAL n MONTH) AS month_start
  FROM latest_complete_month, UNNEST(GENERATE_ARRAY(0, 11)) AS n
),
periods AS (
  SELECT
    FORMAT_DATE('%b %Y', month_start) AS period,
    month_start AS period_start,
    DATE_SUB(DATE_ADD(month_start, INTERVAL 1 MONTH), INTERVAL 1 DAY) AS period_end
  FROM months
),
qualifying_projects AS (
  SELECT
    p.ProjectID,
    CASE
      WHEN p.ProjectType IN (0, 1) THEN 'Emergency Shelter'
      WHEN p.ProjectType = 2 THEN 'Transitional Housing'
      WHEN p.ProjectType = 4 THEN 'Street Outreach'
    END AS project_type
  FROM wchmiscsv.Project p
  WHERE p.ContinuumProject = 1 AND p.ProjectType IN (0, 1, 2, 4)
    AND ('{{ filters.project_type }}' = 'All Project Types' OR CASE
      WHEN p.ProjectType IN (0, 1) THEN 'Emergency Shelter'
      WHEN p.ProjectType = 2 THEN 'Transitional Housing'
      WHEN p.ProjectType = 4 THEN 'Street Outreach'
    END = '{{ filters.project_type }}')
),
active_enrollments AS (
  SELECT en.EnrollmentID, en.PersonalID, en.HouseholdID, en.EntryDate, en.RelationshipToHoH,
    ex.ExitDate, qp.project_type, pe.period, pe.period_end
  FROM wchmiscsv.Enrollment en
  JOIN qualifying_projects qp ON en.ProjectID = qp.ProjectID
  LEFT JOIN wchmiscsv.Exit ex ON en.EnrollmentID = ex.EnrollmentID
  CROSS JOIN periods pe
  WHERE (en.EnrollmentCoC = 'NY-604' OR en.EnrollmentCoC IS NULL)
    AND en.EntryDate <= pe.period_end
    AND (
      ex.ExitDate IS NULL
      OR (qp.project_type = 'Street Outreach' AND ex.ExitDate > pe.period_start)
      OR (qp.project_type != 'Street Outreach' AND ex.ExitDate > pe.period_start AND ex.ExitDate > en.EntryDate)
    )
),
rep AS (
  SELECT PersonalID, period, project_type, HouseholdID, RelationshipToHoH, ExitDate, period_end FROM (
    SELECT PersonalID, period, project_type, HouseholdID, RelationshipToHoH, ExitDate, period_end,
      ROW_NUMBER() OVER (PARTITION BY PersonalID, period, project_type ORDER BY EntryDate DESC, EnrollmentID DESC) AS rn
    FROM active_enrollments
  )
  WHERE rn = 1
),
household_members AS (
  -- Inclusive `>=` for every project type -- see sql/homeless_single_family.sql's
  -- own header for why this reference date (each rep's own end-of-enrollment
  -- date, not EntryDate) needs that instead of the usual Street-Outreach-only
  -- exemption.
  SELECT
    r.PersonalID AS rep_person, r.period, r.project_type, r.HouseholdID,
    cl.PersonalID AS member_person
  FROM rep r
  JOIN wchmiscsv.Enrollment en2 ON en2.HouseholdID = r.HouseholdID
  JOIN wchmiscsv.Client cl ON cl.PersonalID = en2.PersonalID
  LEFT JOIN wchmiscsv.Exit ex2 ON ex2.EnrollmentID = en2.EnrollmentID
  WHERE en2.EntryDate <= COALESCE(r.ExitDate, r.period_end)
    AND (ex2.ExitDate IS NULL OR ex2.ExitDate >= COALESCE(r.ExitDate, r.period_end))
),
household_size AS (
  SELECT rep_person, period, project_type, HouseholdID, COUNT(DISTINCT member_person) AS member_cnt
  FROM household_members
  GROUP BY rep_person, period, project_type, HouseholdID
),
flags AS (
  SELECT
    r.PersonalID, r.period, r.project_type, r.RelationshipToHoH, hs.member_cnt,
    CASE
      WHEN cl.DOB IS NULL THEN NULL
      ELSE DATE_DIFF(COALESCE(r.ExitDate, r.period_end), cl.DOB, YEAR)
        - IF(
            EXTRACT(MONTH FROM cl.DOB) * 100 + EXTRACT(DAY FROM cl.DOB)
              > EXTRACT(MONTH FROM COALESCE(r.ExitDate, r.period_end)) * 100 + EXTRACT(DAY FROM COALESCE(r.ExitDate, r.period_end)),
            1, 0
          )
    END AS age_at_ref
  FROM rep r
  JOIN wchmiscsv.Client cl ON cl.PersonalID = r.PersonalID
  LEFT JOIN household_size hs ON hs.rep_person = r.PersonalID AND hs.period = r.period AND hs.project_type = r.project_type
),
counts AS (
  SELECT period, project_type,
    COUNT(DISTINCT IF(age_at_ref >= 18 AND member_cnt = 1, PersonalID, NULL)) AS single_adults,
    COUNT(DISTINCT IF(RelationshipToHoH = 1 AND age_at_ref >= 18 AND member_cnt > 1, PersonalID, NULL)) AS families
  FROM flags
  GROUP BY period, project_type
),
period_types AS (
  SELECT pe.period, pe.period_start, qp.project_type
  FROM periods pe
  CROSS JOIN (SELECT DISTINCT project_type FROM qualifying_projects) qp
)
SELECT pt.period, pt.project_type,
  COALESCE(c.single_adults, 0) AS single_adults,
  COALESCE(c.families, 0) AS families
FROM period_types pt
LEFT JOIN counts c ON c.period = pt.period AND c.project_type = pt.project_type
ORDER BY pt.period_start, pt.project_type
