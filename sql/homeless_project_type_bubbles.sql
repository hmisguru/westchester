-- Hand-written, NOT generated from a wcdash YAML -- feeds the Homeless
-- dashboard's Projects tab second bubble chart, per explicit request: a
-- bubble chart like sql/homeless_project_bubbles.sql's own, but one
-- bubble per (Project Type, Household Type) combination instead of one
-- per individual project -- "Length of Stay, Exits to Permanent Housing,
-- and Bed Count by Project Type and Household Type." Same three
-- encodings as that chart (x = average length of stay, y = % of exits to
-- permanent housing, size = bed count, color = project type), coarser
-- grain. Emergency Shelter (ProjectType 0 EE + 1 NbN combined) and
-- Transitional Housing (ProjectType 2) only, same as that chart -- Street
-- Outreach has no bed inventory and isn't part of either bubble chart.
-- No utilization ring, no unit/occupancy tooltip fields -- those were
-- later follow-up embellishments specific to the per-project chart, not
-- requested here; this chart is scoped to just the three metrics asked
-- for.
--
-- Per explicit request, and confirmed live: this produces exactly 3
-- bubbles for Emergency Shelter (Adults Only, Families with Children,
-- Unaccompanied Minors -- all 3 of this dashboard's own household-type
-- buckets have real ES bed inventory) and 2 for Transitional Housing
-- (Adults Only, Families with Children only -- no TH project anywhere in
-- this CoC has any Unaccompanied-Minors-designated bed inventory).
--
-- The x/y metrics (average length of stay, % of exits to permanent
-- housing) reuse this dashboard's own standard "exited clients with a
-- completed stay" population and household-type classification --
-- `household_members`/`household_ages`/`classified`, the exact same CTE
-- shapes sql/homeless_length_of_stay.sql already established -- grouped
-- by (project_type, household_type) at that file's own per-(PersonalID,
-- project_type) representative-enrollment grain (NOT per individual
-- ProjectID the way sql/homeless_project_bubbles.sql's own `rep` is),
-- since this chart aggregates every project of a given type into one
-- bubble per household type, not one bubble per project. "% of exits to
-- permanent housing" is the same `Destination BETWEEN 400 AND 499`
-- convention both this dashboard's other bubble chart and
-- sql/homeless_sankey.sql already use.
--
-- Bed count is the genuinely new design decision this chart needed: it
-- is NOT a per-project total apportioned across household types by
-- client composition (Inventory has no record of which specific clients
-- occupied which specific beds, so there would be no principled way to
-- split a project's own total bed count that way without guessing). It
-- instead reads `wchmiscsv.Inventory.HouseholdType` directly -- a
-- property of each BED INVENTORY RECORD itself (the population that
-- inventory is designated to serve), not a per-person computed fact the
-- way this dashboard's own client-side `household_type` classification
-- is. Confirmed live this field takes only codes 1, 3, and 4 in this
-- CoC's data (2 never appears), and, by cross-referencing real client
-- ages at specific projects against their own Inventory records,
-- confirmed these three codes map cleanly onto this dashboard's own
-- three household-type labels: 1 = Adults Only (e.g. Broadway DROP IN
-- Shelter, WestCOP OASIS Shelter -- congregate adult-only shelters), 3 =
-- Families with Children (e.g. Mt. Vernon Family Center: 296 of its own
-- representative enrollments this FY classify as Families with Children
-- via the usual age-based household composition test; Vernon Plaza: 172;
-- WCDSS EHAP Yonkers: 345), 4 = Unaccompanied Minors (CV BCP Shelter, the
-- only HouseholdType = 4 record in this CoC: 16 of 16 of its own
-- representative enrollments this FY classify as Unaccompanied Minors).
-- This is a different classification SYSTEM from the client-side one
-- (bed-level designation vs. person-level computed composition) that
-- happens, in this CoC's real data, to agree closely in practice -- not
-- a mathematical guarantee for every possible project, just confirmed
-- true for the projects checked here.
--
-- The final SELECT is driven by `beds` (bed-inventory existence), not by
-- which (project_type, household_type) combinations happen to have
-- exited clients -- a combination gets a bubble on this chart exactly
-- when real bed inventory exists for it, with the client-side metrics
-- LEFT JOINed on. Confirmed live this doesn't currently change which
-- combinations render (every bed-having combination also has exited
-- clients this FY, and Transitional Housing has literally zero exited
-- Unaccompanied-Minors-classified clients too, not just zero beds -- the
-- "only 2 bubbles for TH" result holds either way), but bed inventory is
-- the more defensible "does this service offering actually exist" test,
-- so it's the one the query structure enforces.
--
-- Ignores both of this page's own filters (Project Type, Household
-- Type), same reasoning and same resulting dedup-to-one-execution
-- mechanism sql/homeless_project_bubbles.sql's own header documents --
-- the whole point of this chart is comparing every project type AND
-- household type against each other at once, so narrowing either filter
-- would defeat it. Since neither `{{ filters.project_type }}` nor
-- `{{ filters.household_type }}` appears anywhere in this file, every one
-- of the loader's 16 filter-combination renders produces byte-identical
-- SQL and dedupes to a single BigQuery execution.
WITH bounds AS (
  SELECT
    @report_start AS cur_start,
    DATE_SUB(DATE_ADD(@report_start, INTERVAL 1 YEAR), INTERVAL 1 DAY) AS cur_end
),
qualifying_projects AS (
  SELECT
    p.ProjectID,
    CASE WHEN p.ProjectType IN (0, 1) THEN 'Emergency Shelter' WHEN p.ProjectType = 2 THEN 'Transitional Housing' END AS project_type
  FROM wchmiscsv.Project p
  WHERE p.ContinuumProject = 1 AND p.ProjectType IN (0, 1, 2)
),
active_enrollments AS (
  SELECT en.EnrollmentID, en.PersonalID, en.HouseholdID, en.EntryDate, ex.ExitDate, ex.Destination, qp.project_type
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
  SELECT PersonalID, project_type, HouseholdID, EntryDate, ExitDate, Destination FROM (
    SELECT PersonalID, project_type, HouseholdID, EntryDate, ExitDate, Destination,
      ROW_NUMBER() OVER (PARTITION BY PersonalID, project_type ORDER BY EntryDate DESC, EnrollmentID DESC) AS rn
    FROM active_enrollments
  )
  WHERE rn = 1
),
household_members AS (
  SELECT
    r.PersonalID AS rep_person, r.project_type, r.HouseholdID,
    cl.PersonalID AS member_person,
    CASE
      WHEN cl.DOB IS NULL THEN NULL
      ELSE DATE_DIFF(r.EntryDate, cl.DOB, YEAR)
        - IF(
            EXTRACT(MONTH FROM cl.DOB) * 100 + EXTRACT(DAY FROM cl.DOB)
              > EXTRACT(MONTH FROM r.EntryDate) * 100 + EXTRACT(DAY FROM r.EntryDate),
            1, 0
          )
    END AS age
  FROM rep r
  JOIN wchmiscsv.Enrollment en2 ON en2.HouseholdID = r.HouseholdID
  JOIN wchmiscsv.Project p2 ON en2.ProjectID = p2.ProjectID
  JOIN wchmiscsv.Client cl ON cl.PersonalID = en2.PersonalID
  LEFT JOIN wchmiscsv.Exit ex2 ON ex2.EnrollmentID = en2.EnrollmentID
  WHERE en2.EntryDate <= r.EntryDate
    AND (
      ex2.ExitDate IS NULL
      OR (p2.ProjectType = 4 AND ex2.ExitDate >= r.EntryDate)
      OR (p2.ProjectType != 4 AND ex2.ExitDate > r.EntryDate)
    )
),
household_ages AS (
  SELECT rep_person, project_type, HouseholdID,
    COUNTIF(age IS NOT NULL AND age >= 18) AS adult_cnt,
    COUNTIF(age IS NOT NULL AND age < 18) AS child_cnt
  FROM household_members
  GROUP BY rep_person, project_type, HouseholdID
),
classified AS (
  SELECT
    r.PersonalID, r.project_type, r.EntryDate, r.ExitDate, r.Destination,
    CASE
      WHEN ha.adult_cnt > 0 AND ha.child_cnt = 0 THEN 'Adults Only'
      WHEN ha.adult_cnt > 0 AND ha.child_cnt > 0 THEN 'Families with Children'
      WHEN ha.adult_cnt = 0 AND ha.child_cnt > 0 THEN 'Unaccompanied Minors'
      ELSE 'Unknown Household Type'
    END AS household_type
  FROM rep r
  LEFT JOIN household_ages ha ON ha.rep_person = r.PersonalID AND ha.project_type = r.project_type
),
per_type_household AS (
  SELECT
    project_type, household_type,
    COUNT(*) AS exited_clients,
    AVG(DATE_DIFF(ExitDate, EntryDate, DAY)) AS avg_length_of_stay_days,
    SAFE_DIVIDE(COUNTIF(Destination BETWEEN 400 AND 499), COUNT(*)) AS pct_exits_to_ph
  FROM classified
  WHERE household_type != 'Unknown Household Type'
  GROUP BY project_type, household_type
),
beds AS (
  -- One row per (project_type, household_type) combination that has
  -- real bed inventory for it, summed across every qualifying project of
  -- that type -- see this file's own header for why HouseholdType 1/3/4
  -- map onto Adults Only/Families with Children/Unaccompanied Minors.
  -- HouseholdType values outside {1, 3, 4} (none currently appear in
  -- this CoC's data, but the filter is explicit rather than assumed)
  -- are excluded rather than silently lumped into a bucket they don't
  -- belong to.
  SELECT
    qp.project_type,
    CASE i.HouseholdType
      WHEN 1 THEN 'Adults Only'
      WHEN 3 THEN 'Families with Children'
      WHEN 4 THEN 'Unaccompanied Minors'
    END AS household_type,
    SUM(i.BedInventory) AS bed_count,
    SUM(i.UnitInventory) AS unit_count
  FROM wchmiscsv.Inventory i
  JOIN qualifying_projects qp ON i.ProjectID = qp.ProjectID
  WHERE i.HouseholdType IN (1, 3, 4)
    AND i.InventoryStartDate <= DATE('{{ export_end }}')
    AND (i.InventoryEndDate IS NULL OR i.InventoryEndDate >= DATE('{{ export_end }}'))
  GROUP BY project_type, household_type
)
SELECT
  b.project_type,
  b.household_type,
  IFNULL(pth.exited_clients, 0) AS exited_clients,
  pth.avg_length_of_stay_days,
  pth.pct_exits_to_ph,
  b.bed_count,
  b.unit_count
FROM beds b
LEFT JOIN per_type_household pth ON pth.project_type = b.project_type AND pth.household_type = b.household_type
ORDER BY b.project_type, b.household_type
