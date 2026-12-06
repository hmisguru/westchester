-- Hand-written, NOT generated from a wcdash YAML -- feeds the Homeless
-- dashboard's Overview tab "Single Adults"/"Families" tiles, per explicit
-- request. Same report universe and Active Clients convention as
-- sql/homeless_reach.sql (ES = ProjectType 0/1, TH = ProjectType 2,
-- Street Outreach = ProjectType 4, ContinuumProject = 1).
--
-- Deliberately a SEPARATE classification axis from sql/homeless_reach.sql's
-- own "Adults Only"/"Families with Children"/"Unaccompanied Minors"
-- `household_type` (adult/child composition, aged as of each rep
-- enrollment's own EntryDate) -- per explicit request ("This is different
-- logic than the Household Type filter"), confirmed this file's own two
-- tiles should IGNORE that filter entirely and respond only to Project
-- Type, the same way sql/homeless_project_bubbles.sql and others on this
-- dashboard are filter-blind on one dimension. This query never
-- references the household_type filter at all -- not even by name in
-- Jinja double-brace syntax anywhere in this header comment, since
-- Jinja2 renders this entire file as a template: writing that syntax out
-- literally would silently substitute the filter's own current value
-- into the comment text on every render instead of staying as written.
--
-- Age and household composition are evaluated "at the end of their
-- enrollment or report period" (per explicit request) -- each rep
-- enrollment's own most recent ExitDate if it's exited, or the period's
-- own end date if still active -- the same reference-date convention
-- sql/homeless_priority_households.sql's own "Youth (18 - 24)" row
-- already established (`COALESCE(ExitDate, period_end)`), NOT the
-- age-at-EntryDate convention sql/homeless_reach.sql itself uses for its
-- own household_type classification.
--
-- Single Adults: a person 18+ as of that reference date with no one else
-- enrolled in their household as of that same date (household size 1).
-- Families: the head of household (Enrollment.RelationshipToHoH = 1 on
-- their own representative enrollment), themselves 18+ as of the
-- reference date -- per explicit follow-up ("Families' head of household
-- must be an adult") -- for any household with more than one person
-- enrolled as of that date, regardless of the other members' own ages.
-- Counted by person (one row per qualifying head of household), which is
-- equivalent to counting by household here since at most one person per
-- household normally carries RelationshipToHoH = 1 on their own
-- representative enrollment for a given period (same tiny, documented,
-- not-fixed imprecision sql/homeless_reach.sql's own header already
-- accepts for its own per-person household classification, when two
-- members of the same household have different own representative
-- enrollments). A person who is neither an adult living alone nor an
-- adult head of household of a multi-person household (e.g. an
-- unaccompanied minor living alone, or a non-HoH adult whose own
-- household's HoH is a minor) counts under neither tile, by design --
-- not every Active Client is expected to land in one of these two
-- buckets.
--
-- `household_members`'s own exit test uses a single inclusive `>=`
-- regardless of project type, UNLIKE every other household-membership
-- check in this dashboard (which use `>` for non-Street-Outreach members,
-- reserving `>=` only for Street Outreach's own legitimate same-day
-- contacts). Those checks all evaluate membership as of a rep
-- enrollment's own ENTRY date, which always precedes any member's own
-- exit, so the distinction never bites. This query's own reference date
-- is instead each rep's own EXIT date (or period end) -- so for the rep
-- person's own household record, their own ExitDate is EQUAL to the
-- reference date by construction; a strict `>` there would wrongly
-- exclude someone from their own household's membership count on the
-- exact day they left it, undercounting a true solo adult's own
-- household size to 0 instead of 1. Using `>=` uniformly here reads "as
-- of the end of this enrollment" as inclusive of that final day for
-- every member, not just Street Outreach's.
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
  -- One representative enrollment per (PersonalID, period), same
  -- most-recently-started tie-break as every other file in this
  -- dashboard.
  SELECT PersonalID, period, HouseholdID, RelationshipToHoH, ExitDate, period_end FROM (
    SELECT PersonalID, period, HouseholdID, RelationshipToHoH, ExitDate, period_end,
      ROW_NUMBER() OVER (PARTITION BY PersonalID, period ORDER BY EntryDate DESC, EnrollmentID DESC) AS rn
    FROM active_enrollments
  )
  WHERE rn = 1
),
household_members AS (
  SELECT
    r.PersonalID AS rep_person, r.period, r.HouseholdID,
    cl.PersonalID AS member_person
  FROM rep r
  JOIN wchmiscsv.Enrollment en2 ON en2.HouseholdID = r.HouseholdID
  JOIN wchmiscsv.Client cl ON cl.PersonalID = en2.PersonalID
  LEFT JOIN wchmiscsv.Exit ex2 ON ex2.EnrollmentID = en2.EnrollmentID
  WHERE en2.EntryDate <= COALESCE(r.ExitDate, r.period_end)
    AND (ex2.ExitDate IS NULL OR ex2.ExitDate >= COALESCE(r.ExitDate, r.period_end))
),
household_size AS (
  SELECT rep_person, period, HouseholdID, COUNT(DISTINCT member_person) AS member_cnt
  FROM household_members
  GROUP BY rep_person, period, HouseholdID
),
flags AS (
  SELECT
    r.PersonalID, r.period, r.RelationshipToHoH, hs.member_cnt,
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
  LEFT JOIN household_size hs ON hs.rep_person = r.PersonalID AND hs.period = r.period
)
SELECT
  period,
  COUNT(DISTINCT IF(age_at_ref >= 18 AND member_cnt = 1, PersonalID, NULL)) AS single_adults,
  COUNT(DISTINCT IF(RelationshipToHoH = 1 AND age_at_ref >= 18 AND member_cnt > 1, PersonalID, NULL)) AS families,
  -- Average household size (people) among the same qualifying Families
  -- above, per explicit request ("add 'average size: n people'
  -- somewhere on the Families tile") -- same qualifying condition as the
  -- families count, just averaging member_cnt instead of counting
  -- distinct PersonalID, so this is the mean size of each counted
  -- family's own household, not of every active household regardless of
  -- size.
  ROUND(AVG(IF(RelationshipToHoH = 1 AND age_at_ref >= 18 AND member_cnt > 1, member_cnt, NULL)), 1) AS avg_family_size
FROM flags
GROUP BY period
