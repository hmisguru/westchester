-- Hand-written, NOT generated from a wcdash YAML -- feeds the Homeless
-- dashboard's Projects tab "Equity Gap Analysis" chart, per explicit
-- request: Emergency Shelter use and outcomes compared between clients
-- with a disabling condition and clients without one, rendered as a
-- dumbbell chart (two connected dots per metric). Scoped to Emergency
-- Shelter only (ProjectType 0 EE + 1 NbN combined, the same ES definition
-- sql/homeless_reach.sql uses) -- Transitional Housing and Street Outreach
-- are out of scope for this specific comparison, per the user's own
-- framing ("ES use and outcomes").
--
-- Disability status is each person's own `Enrollment.DisablingCondition`
-- on their representative ES enrollment this FY -- the same field and the
-- same "most recent record as of their own representative enrollment"
-- convention sql/homeless_priority_households.sql's own Disabled row
-- already established on this exact dashboard (switched there from a
-- Disabilities-table definition to this single Enrollment-level field,
-- confirmed live to be a materially different, not just differently-
-- labeled, population -- see that file's own header for the full
-- history). Reused unchanged here. `DisablingCondition` also takes 8
-- (client doesn't know), 9 (refused), and 99 (data not collected) --
-- confirmed live, 39 of this FY's 1,776 representative ES enrollments
-- carry one of those instead of a real 0/1 answer. Rather than silently
-- folding those 39 into "non-disabled" (what a plain `!= 1` test would
-- do), this file excludes anyone whose own answer isn't literally 0 or 1
-- from BOTH groups, so the comparison is between two populations whose
-- disability status is actually known, not "known-disabled" vs.
-- "everyone else including unknowns."
--
-- Two of the three metrics (avg length of stay, % of exits to permanent
-- housing) are computed over this FY's own exited-clients-with-a-
-- completed-stay population, the same convention
-- sql/homeless_length_of_stay.sql and sql/homeless_project_bubbles.sql
-- both already use, scoped here to ES only and split by disability
-- instead of project type/household type -- the same per-PersonalID
-- representative-enrollment dedup, just one level coarser than
-- homeless_project_bubbles.sql's own per-(PersonalID, ProjectID) version
-- (PARTITION BY PersonalID alone here), since this chart aggregates every
-- ES project into two groups, not one bubble per project.
--
-- The third metric (% returned to homelessness within 2 years) is a
-- near-verbatim reuse of sql/m2_returns.sql's own HUD SPM Measure 2
-- pipeline (lookback_exits -> ph_exits -> bucketed -> candidates ->
-- matches -> with_days -> universe_summary/return_summary), copied
-- structurally unchanged -- same CoC-wide re-entry scan
-- (`coc_projects`), same 730-day lookback window, same 14-day PH-
-- placement grace period, same stacked-PH-subsidy exclusion -- scoped to
-- ES-sourced exits only (`lookback_exits` joins `es_projects` instead of
-- that file's own unrestricted `qualifying_projects`) and grouped by
-- disability (`is_disabled`) instead of by exit-source-type
-- (`row_bucket`). `pct_returns_within_2yr` is that file's own `pct_total`
-- column under a clearer name -- the single 0-730-day window, not broken
-- into 6/12/24-month sub-buckets, since this chart only needs one number
-- per group. This metric's own population is NOT the same cohort as the
-- other two rows: `m2_returns.sql`'s own lookback window only considers
-- exits that already happened roughly two years before the current FY
-- (so a full 2-year look-ahead exists in the export), not this FY's own
-- exits -- the same trailing-window shape that file already uses
-- elsewhere on this dashboard's Overview tab. Documented here so the
-- three rows' own "which period of exits" isn't assumed to match across
-- metrics.
--
-- Ignores both of this page's own filters (Project Type, Household
-- Type), same reasoning and same resulting dedup-to-one-execution
-- mechanism sql/homeless_project_bubbles.sql's own header documents --
-- comparing disabled against non-disabled ES clients is the whole point,
-- so there's no Project Type left to narrow to, and Household Type is a
-- separate concept from disability status.
WITH bounds AS (
  SELECT
    @report_start AS cur_start,
    DATE_SUB(DATE_ADD(@report_start, INTERVAL 1 YEAR), INTERVAL 1 DAY) AS cur_end
),
es_projects AS (
  SELECT p.ProjectID
  FROM wchmiscsv.Project p
  WHERE p.ContinuumProject = 1 AND p.ProjectType IN (0, 1)
),
active_enrollments AS (
  SELECT en.EnrollmentID, en.PersonalID, en.EntryDate, en.DisablingCondition, ex.ExitDate, ex.Destination
  FROM wchmiscsv.Enrollment en
  CROSS JOIN bounds b
  JOIN es_projects ep ON en.ProjectID = ep.ProjectID
  JOIN wchmiscsv.Exit ex ON en.EnrollmentID = ex.EnrollmentID
  WHERE (en.EnrollmentCoC = 'NY-604' OR en.EnrollmentCoC IS NULL)
    AND en.EntryDate <= b.cur_end
    AND ex.ExitDate > b.cur_start
    AND ex.ExitDate > en.EntryDate
),
rep AS (
  SELECT PersonalID, EntryDate, ExitDate, Destination, DisablingCondition FROM (
    SELECT PersonalID, EntryDate, ExitDate, Destination, DisablingCondition,
      ROW_NUMBER() OVER (PARTITION BY PersonalID ORDER BY EntryDate DESC, EnrollmentID DESC) AS rn
    FROM active_enrollments
  )
  WHERE rn = 1
    AND DisablingCondition IN (0, 1)
),
outcomes AS (
  SELECT
    DisablingCondition = 1 AS is_disabled,
    COUNT(*) AS exited_clients,
    AVG(DATE_DIFF(ExitDate, EntryDate, DAY)) AS avg_length_of_stay_days,
    SAFE_DIVIDE(COUNTIF(Destination BETWEEN 400 AND 499), COUNT(*)) AS pct_exits_to_ph
  FROM rep
  GROUP BY is_disabled
),
coc_projects AS (
  SELECT p.ProjectID, p.ProjectType
  FROM wchmiscsv.Project p
  WHERE p.ContinuumProject = 1 AND p.ProjectType IN (0, 1, 2, 3, 4, 8, 9, 10, 13)
),
lookback_exits AS (
  SELECT en.PersonalID, en.EnrollmentID, en.DisablingCondition, ex.ExitDate, ex.Destination, b.cur_end
  FROM wchmiscsv.Enrollment en
  JOIN es_projects ep ON en.ProjectID = ep.ProjectID
  JOIN wchmiscsv.Exit ex ON en.EnrollmentID = ex.EnrollmentID
  CROSS JOIN bounds b
  WHERE ex.ExitDate >= DATE_SUB(b.cur_start, INTERVAL 730 DAY)
    AND ex.ExitDate <= DATE_SUB(b.cur_end, INTERVAL 730 DAY)
    AND (en.EnrollmentCoC = 'NY-604' OR en.EnrollmentCoC IS NULL)
    AND en.DisablingCondition IN (0, 1)
),
ph_exits AS (
  SELECT *, ROW_NUMBER() OVER (PARTITION BY PersonalID ORDER BY ExitDate ASC, EnrollmentID ASC) AS rn
  FROM lookback_exits
  WHERE Destination BETWEEN 400 AND 499
),
bucketed AS (
  SELECT PersonalID, EnrollmentID, ExitDate, cur_end, DisablingCondition = 1 AS is_disabled
  FROM ph_exits
  WHERE rn = 1
),
candidates AS (
  -- CoC-wide re-entry scan, unfiltered by the ES-only scope above -- per
  -- the HUD SPM Measure 2 programming specs sql/m2_returns.sql's own
  -- header already documents, a return to homelessness is checked
  -- against every relevant project type in the CoC, not just the
  -- project type that produced the original exit.
  SELECT en2.PersonalID, en2.EnrollmentID, en2.EntryDate, qp2.ProjectType,
    (ex2.ExitDate IS NULL OR ex2.ExitDate > en2.EntryDate) AS has_duration
  FROM wchmiscsv.Enrollment en2
  JOIN coc_projects qp2 ON en2.ProjectID = qp2.ProjectID
  LEFT JOIN wchmiscsv.Exit ex2 ON en2.EnrollmentID = ex2.EnrollmentID
  WHERE (en2.EnrollmentCoC = 'NY-604' OR en2.EnrollmentCoC IS NULL)
),
matches AS (
  SELECT
    b.PersonalID, b.is_disabled, b.ExitDate AS orig_exit,
    MIN(c.EntryDate) AS return_date
  FROM bucketed b
  JOIN candidates c
    ON c.PersonalID = b.PersonalID
   AND c.EnrollmentID != b.EnrollmentID
   AND c.EntryDate >= b.ExitDate
   AND c.EntryDate <= b.cur_end
  WHERE
    c.ProjectType = 4
    OR (c.ProjectType IN (0, 1, 2, 8) AND c.has_duration)
    OR (
      c.ProjectType IN (3, 9, 10, 13)
      AND c.has_duration
      AND c.EntryDate > DATE_ADD(b.ExitDate, INTERVAL 14 DAY)
      AND NOT EXISTS (
        SELECT 1
        FROM wchmiscsv.Enrollment en3
        JOIN coc_projects qp3 ON en3.ProjectID = qp3.ProjectID
        LEFT JOIN wchmiscsv.Exit ex3 ON en3.EnrollmentID = ex3.EnrollmentID
        WHERE en3.PersonalID = b.PersonalID
          AND qp3.ProjectType IN (3, 9, 10, 13)
          AND en3.EnrollmentID != c.EnrollmentID
          AND c.EntryDate >= DATE_ADD(en3.EntryDate, INTERVAL 1 DAY)
          AND c.EntryDate <= LEAST(COALESCE(DATE_ADD(ex3.ExitDate, INTERVAL 14 DAY), DATE_ADD(en3.EntryDate, INTERVAL 14 DAY)), b.cur_end)
      )
      AND NOT EXISTS (
        SELECT 1
        FROM wchmiscsv.Enrollment en0
        JOIN coc_projects qp0 ON en0.ProjectID = qp0.ProjectID
        LEFT JOIN wchmiscsv.Exit ex0 ON en0.EnrollmentID = ex0.EnrollmentID
        WHERE en0.PersonalID = b.PersonalID
          AND qp0.ProjectType IN (3, 9, 10, 13)
          AND ex0.ExitDate IS NULL
          AND en0.EntryDate <= DATE_ADD(b.ExitDate, INTERVAL 14 DAY)
      )
    )
  GROUP BY b.PersonalID, b.is_disabled, b.ExitDate
),
with_days AS (
  SELECT PersonalID, is_disabled, DATE_DIFF(return_date, orig_exit, DAY) AS days_elapsed
  FROM matches
),
universe_summary AS (
  SELECT is_disabled, COUNT(DISTINCT PersonalID) AS total_exited
  FROM bucketed
  GROUP BY is_disabled
),
return_summary AS (
  SELECT is_disabled, COUNT(DISTINCT CASE WHEN days_elapsed BETWEEN 0 AND 730 THEN PersonalID END) AS total_returned
  FROM with_days
  GROUP BY is_disabled
)
SELECT
  o.is_disabled,
  o.exited_clients,
  o.avg_length_of_stay_days,
  o.pct_exits_to_ph,
  u.total_exited AS returns_universe,
  SAFE_DIVIDE(COALESCE(rs.total_returned, 0), u.total_exited) AS pct_returns_within_2yr
FROM outcomes o
LEFT JOIN universe_summary u ON u.is_disabled = o.is_disabled
LEFT JOIN return_summary rs ON rs.is_disabled = o.is_disabled
ORDER BY o.is_disabled
