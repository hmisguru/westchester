-- Hand-written, NOT generated from a wcdash YAML -- feeds the Homeless
-- dashboard's new "Projects" tab bubble chart, per explicit request:
-- one bubble per Emergency Shelter or Transitional Housing project,
-- x = average length of stay, y = % of exits to permanent housing,
-- size = bed count, color = project type. Street Outreach has no bed
-- inventory and isn't part of this chart, so it's excluded entirely
-- (unlike every other sql/homeless_*.sql file, which includes it).
--
-- One row per person per PROJECT (not per project type) -- the same
-- per-(PersonalID, project_type) representative-enrollment dedup
-- sql/homeless_length_of_stay.sql's own `rep` CTE uses, just one level
-- finer here (PARTITION BY PersonalID, ProjectID instead of PersonalID,
-- project_type), since a person active in two *different* ES projects
-- this FY must contribute to each project's own bubble, not just
-- whichever one started most recently overall.
--
-- Per the same "exited clients with a completed stay only" convention
-- sql/homeless_length_of_stay.sql now uses (see its own header for
-- that change's history), still-enrolled people aren't counted here
-- either -- a bubble's own average length of stay and % of exits to
-- permanent housing are only meaningful over people whose stay has
-- actually finished. ES/TH's own Active Clients test already requires
-- `ExitDate > EntryDate`, so (unlike Street Outreach elsewhere in this
-- dashboard) there's no negative-length-of-stay irregularity to floor
-- here, and the exit join can be an inner JOIN rather than a LEFT JOIN
-- + NULL-exclusion -- every qualifying row already has a real exit.
--
-- "% of exits to permanent housing" reuses sql/homeless_sankey.sql's
-- own `Destination BETWEEN 400 AND 499` = permanent convention (see
-- its own header), computed per project over this same completed-stay
-- population, not the dashboard's separate HUD SPM 7b.1 measure
-- (sql/m7b1_placement.sql), which additionally handles move-in dates
-- and a different exclude-code list -- this chart's own simpler
-- Destination-based bucketing matches the Sankey's own established
-- convention already used elsewhere on this exact dashboard.
--
-- Bed count is `wchmiscsv.Inventory.BedInventory`, summed per project,
-- active as of the HMIS export's own `MAX(ExportEndDate)` -- the same
-- "active as of the export's own latest date" snapshot convention the
-- sibling hmisguru/baltimore repo's own inventory.json.py/city-
-- performance.json.py use for their own bed counts. A project with
-- real completed exits this FY but zero current beds (confirmed live:
-- two such projects, each with a handful of exits) still gets its own
-- bubble, just a near-invisible one at size 0 -- a real, if unusual,
-- state (the project served people earlier in the FY but has since
-- wound down its own active inventory), not something to drop or
-- floor.
--
-- Ignores both of this page's own filters (Project Type, Household
-- Type) entirely -- the whole point of this chart is comparing ES
-- projects against TH projects at once, so narrowing to a single
-- project type would defeat it, and Household Type has no natural
-- per-project-bubble meaning the way it does for a per-person chart.
-- Since neither `{{ filters.project_type }}` nor
-- `{{ filters.household_type }}` appears anywhere in this file, every
-- one of the loader's 16 filter-combination renders produces byte-
-- identical SQL and dedupes to a single BigQuery execution -- no
-- special-casing needed in src/data/homelessness.json.py itself;
-- the page's own renderer just always reads the "All Project
-- Types|All Household Types" combo's own precomputed result,
-- regardless of the page's current filter selections.
--
-- `utilization_rate` (bed nights provided over bed nights available,
-- this FY) feeds a progress-arc ring drawn around each bubble, per
-- explicit follow-up request. Unlike `per_project`'s own exited-only,
-- per-(PersonalID, ProjectID)-deduplicated population, this is deliberately
-- a *different*, broader population: `nightly_activity` counts every
-- qualifying enrollment active on any night in the FY -- including
-- people still enrolled, with no per-person dedup -- since a bed
-- genuinely occupied by two overlapping stays (back-to-back re-entries,
-- or a real data-entry overlap) is still two occupied bed-nights, not
-- one. Nights are counted HUD-style, exit day excluded, entry day
-- included (`DATE_DIFF(effective_end, effective_start)`, no +1): a
-- still-enrolled person (no Exit row) is counted straight through
-- `cur_end` inclusive, by treating a NULL ExitDate as `cur_end + 1 day`
-- for this formula alone. Bed nights available is `bed_count` (the
-- same point-in-time snapshot already used for the bubble's own size,
-- see above) times the number of days in the FY -- a deliberate
-- simplification assuming the bed count held steady across the whole
-- period, same as the sibling hmisguru/baltimore repo's own
-- `inventory.json.py` point-in-time convention, rather than a true
-- time-weighted HIC figure that tracks every inventory change
-- mid-year. `utilization_rate` is NULL exactly when `bed_count` is 0
-- (`SAFE_DIVIDE`'s own zero-denominator behavior) -- the same two
-- zero-bed projects noted above, where there's nothing to compute a
-- rate against; the page skips the ring for those rather than showing
-- a misleading 0%.
WITH bounds AS (
  SELECT
    @report_start AS cur_start,
    DATE_SUB(DATE_ADD(@report_start, INTERVAL 1 YEAR), INTERVAL 1 DAY) AS cur_end
),
qualifying_projects AS (
  SELECT
    p.ProjectID,
    p.ProjectName,
    CASE WHEN p.ProjectType IN (0, 1) THEN 'Emergency Shelter' ELSE 'Transitional Housing' END AS project_type
  FROM wchmiscsv.Project p
  WHERE p.ContinuumProject = 1 AND p.ProjectType IN (0, 1, 2)
),
active_enrollments AS (
  SELECT
    en.EnrollmentID, en.PersonalID, en.EntryDate, ex.ExitDate, ex.Destination,
    qp.ProjectID, qp.ProjectName, qp.project_type
  FROM wchmiscsv.Enrollment en
  CROSS JOIN bounds b
  JOIN qualifying_projects qp ON en.ProjectID = qp.ProjectID
  JOIN wchmiscsv.Exit ex ON en.EnrollmentID = ex.EnrollmentID
  WHERE (en.EnrollmentCoC = 'NY-604' OR en.EnrollmentCoC IS NULL)
    AND en.EntryDate <= b.cur_end
    AND ex.ExitDate > b.cur_start
    AND ex.ExitDate > en.EntryDate
),
rep AS (
  SELECT PersonalID, ProjectID, ProjectName, project_type, EntryDate, ExitDate, Destination FROM (
    SELECT PersonalID, ProjectID, ProjectName, project_type, EntryDate, ExitDate, Destination,
      ROW_NUMBER() OVER (PARTITION BY PersonalID, ProjectID ORDER BY EntryDate DESC, EnrollmentID DESC) AS rn
    FROM active_enrollments
  )
  WHERE rn = 1
),
per_project AS (
  SELECT
    ProjectID,
    ANY_VALUE(ProjectName) AS project_name,
    ANY_VALUE(project_type) AS project_type,
    COUNT(*) AS exited_clients,
    AVG(DATE_DIFF(ExitDate, EntryDate, DAY)) AS avg_length_of_stay_days,
    SAFE_DIVIDE(COUNTIF(Destination BETWEEN 400 AND 499), COUNT(*)) AS pct_exits_to_ph
  FROM rep
  GROUP BY ProjectID
),
beds AS (
  SELECT ProjectID, SUM(BedInventory) AS bed_count
  FROM wchmiscsv.Inventory
  WHERE InventoryStartDate <= DATE('{{ export_end }}')
    AND (InventoryEndDate IS NULL OR InventoryEndDate >= DATE('{{ export_end }}'))
  GROUP BY ProjectID
),
nightly_activity AS (
  SELECT
    qp.ProjectID,
    GREATEST(DATE_DIFF(
      LEAST(IFNULL(ex.ExitDate, DATE_ADD(b.cur_end, INTERVAL 1 DAY)), DATE_ADD(b.cur_end, INTERVAL 1 DAY)),
      GREATEST(en.EntryDate, b.cur_start),
      DAY
    ), 0) AS nights_in_period
  FROM wchmiscsv.Enrollment en
  CROSS JOIN bounds b
  JOIN qualifying_projects qp ON en.ProjectID = qp.ProjectID
  LEFT JOIN wchmiscsv.Exit ex ON en.EnrollmentID = ex.EnrollmentID
  WHERE (en.EnrollmentCoC = 'NY-604' OR en.EnrollmentCoC IS NULL)
    AND en.EntryDate <= b.cur_end
    AND (ex.ExitDate IS NULL OR ex.ExitDate > b.cur_start)
),
utilization AS (
  SELECT ProjectID, SUM(nights_in_period) AS bed_nights_provided
  FROM nightly_activity
  GROUP BY ProjectID
)
SELECT
  pp.ProjectID AS project_id,
  pp.project_name,
  pp.project_type,
  pp.exited_clients,
  pp.avg_length_of_stay_days,
  pp.pct_exits_to_ph,
  IFNULL(b.bed_count, 0) AS bed_count,
  SAFE_DIVIDE(u.bed_nights_provided, IFNULL(b.bed_count, 0) * (DATE_DIFF(bnd.cur_end, bnd.cur_start, DAY) + 1)) AS utilization_rate
FROM per_project pp
CROSS JOIN bounds bnd
LEFT JOIN beds b ON b.ProjectID = pp.ProjectID
LEFT JOIN utilization u ON u.ProjectID = pp.ProjectID
ORDER BY pp.project_type, pp.project_name
