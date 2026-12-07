-- Hand-written, NOT generated from a wcdash YAML -- feeds the Homeless
-- dashboard's Demographics tab "Age of People Served — Recent Fiscal
-- Year" histogram only (Current FY), per explicit request to switch its
-- own color/group dimension from the standard "household type" convention
-- (Adults Only/Families with Children/Unaccompanied Minors, still used
-- everywhere else on this dashboard) to the Single Adults/Families
-- convention `sql/homeless_single_family.sql` established. The "Age of
-- People Served" QoQ table below that same chart reads the ORIGINAL
-- `sql/homeless_age.sql`/"age" query, unaffected by this file -- it was
-- never broken out by household type to begin with (a plain Current-vs-
-- Previous-FY age total), so there was nothing about it to convert.
--
-- Same report universe, Active Clients convention, and age-bucket
-- boundaries as sql/homeless_age.sql (age computed relative to the
-- fiscal year's own start/end dates, not each person's own entry date,
-- including the "17 year-olds who turned 18" transition bucket) --
-- copied verbatim. Only the GROUPING dimension differs: every active
-- person is classified by their OWN household's Single Adults/Families
-- status (not just a household's designated head), inheriting that
-- classification the same way sql/homeless_age.sql's own `classified`
-- CTE already inherits the old household_type to every member -- a
-- family's own children and non-HoH adults show up in "Families" here as
-- well, not just its head of household (matching the old convention's
-- own "Families with Children" bucket, which likewise included every
-- member, not only the HoH).
--
-- Single Adults: a person 18+ (as of the same end-of-enrollment-or-
-- period reference date sql/homeless_single_family.sql uses) with no one
-- else enrolled in their household as of that date. Families: every
-- member (any age) of a household with more than one person enrolled,
-- whose own head of household is themselves 18+ as of that date. A
-- person who fits neither -- an unaccompanied minor living alone, or a
-- member of a household whose own head of household is a minor -- is
-- dropped from this chart entirely, per explicit request ("We can
-- continue to drop unaccompanied minors who don't fit the new convention
-- given it's such a small population"), the same population this
-- dashboard's Single Adults/Families tiles already exclude.
--
-- Never references the household_type filter at all (this is the
-- replacement for that axis, not a narrower view of it) -- same
-- filter-blind dedup benefit sql/homeless_single_family.sql already gets.
--
-- `household_members`'s own exit test uses a single inclusive `>=` for
-- every project type, same uniform fix sql/homeless_single_family.sql's
-- own header explains in full: this query's reference date is each rep
-- person's own END of enrollment (ExitDate or period end), not their
-- EntryDate, so a strict `>` would wrongly exclude a lone adult from
-- their own household's membership count on the exact day they left it.
WITH bounds AS (
  SELECT
    @report_start AS cur_start,
    DATE_SUB(DATE_ADD(@report_start, INTERVAL 1 YEAR), INTERVAL 1 DAY) AS cur_end,
    DATE_SUB(@report_start, INTERVAL 1 YEAR) AS prev_start,
    DATE_SUB(@report_start, INTERVAL 1 DAY) AS prev_end
),
periods AS (
  SELECT 'Previous FY' AS period, prev_start AS period_start, prev_end AS period_end FROM bounds
  UNION ALL
  SELECT 'Current FY', cur_start, cur_end FROM bounds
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
    ex.ExitDate, qp.project_type, pe.period, pe.period_start, pe.period_end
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
  SELECT PersonalID, period, project_type, HouseholdID, RelationshipToHoH, ExitDate, period_start, period_end FROM (
    SELECT PersonalID, period, project_type, HouseholdID, RelationshipToHoH, ExitDate, period_start, period_end,
      ROW_NUMBER() OVER (PARTITION BY PersonalID, period, project_type ORDER BY EntryDate DESC, EnrollmentID DESC) AS rn
    FROM active_enrollments
  )
  WHERE rn = 1
),
household_members AS (
  SELECT
    r.PersonalID AS rep_person, r.period, r.project_type, r.HouseholdID,
    cl.PersonalID AS member_person, en2.RelationshipToHoH AS member_relationship_to_hoh,
    CASE
      WHEN cl.DOB IS NULL THEN NULL
      ELSE DATE_DIFF(COALESCE(r.ExitDate, r.period_end), cl.DOB, YEAR)
        - IF(
            EXTRACT(MONTH FROM cl.DOB) * 100 + EXTRACT(DAY FROM cl.DOB)
              > EXTRACT(MONTH FROM COALESCE(r.ExitDate, r.period_end)) * 100 + EXTRACT(DAY FROM COALESCE(r.ExitDate, r.period_end)),
            1, 0
          )
    END AS member_age
  FROM rep r
  JOIN wchmiscsv.Enrollment en2 ON en2.HouseholdID = r.HouseholdID
  JOIN wchmiscsv.Client cl ON cl.PersonalID = en2.PersonalID
  LEFT JOIN wchmiscsv.Exit ex2 ON ex2.EnrollmentID = en2.EnrollmentID
  WHERE en2.EntryDate <= COALESCE(r.ExitDate, r.period_end)
    AND (ex2.ExitDate IS NULL OR ex2.ExitDate >= COALESCE(r.ExitDate, r.period_end))
),
household_composition AS (
  SELECT rep_person, period, project_type, HouseholdID,
    COUNT(DISTINCT member_person) AS member_cnt,
    LOGICAL_OR(member_relationship_to_hoh = 1 AND member_age >= 18) AS hoh_is_adult
  FROM household_members
  GROUP BY rep_person, period, project_type, HouseholdID
),
classified AS (
  SELECT
    r.PersonalID, r.period, r.project_type, r.period_start, r.period_end,
    CASE
      WHEN cl.DOB IS NULL THEN NULL
      ELSE DATE_DIFF(COALESCE(r.ExitDate, r.period_end), cl.DOB, YEAR)
        - IF(
            EXTRACT(MONTH FROM cl.DOB) * 100 + EXTRACT(DAY FROM cl.DOB)
              > EXTRACT(MONTH FROM COALESCE(r.ExitDate, r.period_end)) * 100 + EXTRACT(DAY FROM COALESCE(r.ExitDate, r.period_end)),
            1, 0
          )
    END AS rep_age_at_ref,
    hc.member_cnt, hc.hoh_is_adult
  FROM rep r
  JOIN wchmiscsv.Client cl ON cl.PersonalID = r.PersonalID
  LEFT JOIN household_composition hc ON hc.rep_person = r.PersonalID AND hc.period = r.period AND hc.project_type = r.project_type
),
grouped AS (
  SELECT
    PersonalID, period, period_start, period_end,
    CASE
      WHEN rep_age_at_ref >= 18 AND member_cnt = 1 THEN 'Single Adults'
      WHEN member_cnt > 1 AND hoh_is_adult THEN 'Families'
      ELSE NULL
    END AS family_group
  FROM classified
),
filtered AS (
  SELECT DISTINCT PersonalID, period, period_start, period_end, family_group
  FROM grouped
  WHERE family_group IS NOT NULL
),
aged AS (
  SELECT
    f.period,
    f.family_group,
    f.PersonalID,
    CASE WHEN cl.DOB IS NULL THEN NULL ELSE
      DATE_DIFF(f.period_start, cl.DOB, YEAR)
        - IF(EXTRACT(MONTH FROM cl.DOB) * 100 + EXTRACT(DAY FROM cl.DOB) > EXTRACT(MONTH FROM f.period_start) * 100 + EXTRACT(DAY FROM f.period_start), 1, 0)
    END AS age_start,
    CASE WHEN cl.DOB IS NULL THEN NULL ELSE
      DATE_DIFF(f.period_end, cl.DOB, YEAR)
        - IF(EXTRACT(MONTH FROM cl.DOB) * 100 + EXTRACT(DAY FROM cl.DOB) > EXTRACT(MONTH FROM f.period_end) * 100 + EXTRACT(DAY FROM f.period_end), 1, 0)
    END AS age_end
  FROM filtered f
  JOIN wchmiscsv.Client cl ON cl.PersonalID = f.PersonalID
)
SELECT period, family_group, age_bucket, COUNT(DISTINCT PersonalID) AS persons
FROM (
  SELECT period, family_group, PersonalID,
    CASE
      WHEN age_end IS NULL THEN NULL
      WHEN age_start = 17 AND age_end = 18 THEN '17 year-olds who turned 18'
      WHEN age_end < 1 THEN '<1'
      WHEN age_end <= 2 THEN '1 to 2'
      WHEN age_end <= 5 THEN '3 to 5'
      WHEN age_end <= 17 THEN '6 to 17'
      WHEN age_end <= 21 THEN '18 to 21'
      WHEN age_end <= 24 THEN '22 to 24'
      WHEN age_end <= 34 THEN '25 to 34'
      WHEN age_end <= 44 THEN '35 to 44'
      WHEN age_end <= 54 THEN '45 to 54'
      WHEN age_end <= 64 THEN '55 to 64'
      ELSE '65 and Older'
    END AS age_bucket
  FROM aged
)
WHERE age_bucket IS NOT NULL
GROUP BY period, family_group, age_bucket
ORDER BY period, family_group,
  CASE age_bucket
    WHEN '<1' THEN 1 WHEN '1 to 2' THEN 2 WHEN '3 to 5' THEN 3 WHEN '6 to 17' THEN 4
    WHEN '17 year-olds who turned 18' THEN 5 WHEN '18 to 21' THEN 6 WHEN '22 to 24' THEN 7
    WHEN '25 to 34' THEN 8 WHEN '35 to 44' THEN 9 WHEN '45 to 54' THEN 10
    WHEN '55 to 64' THEN 11 ELSE 12
  END
