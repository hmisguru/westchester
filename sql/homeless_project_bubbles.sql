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
-- `utilization_rate` (household/unit nights provided over unit nights
-- available, this FY) feeds a progress-arc ring drawn around each
-- bubble. Reworked, per explicit follow-up request, from a per-PERSON,
-- per-BED comparison to a per-HOUSEHOLD, per-UNIT one: a family of four
-- occupies one unit for one night regardless of how many beds that
-- unit happens to have, so comparing total person-nights against total
-- bed count overstated occupancy for exactly the family-type projects
-- where unit size varies most (confirmed live: unit counts diverge
-- substantially from bed counts for several of these projects, e.g.
-- Mt. Vernon Family Center at 138 beds vs. 46 units, Coachman Family
-- Center at 300 beds vs. 100 units). `nightly_activity` now counts
-- nights only for enrollments with `RelationshipToHoH = 1` -- one row
-- per household, not per person -- still with no additional per-person
-- dedup beyond that, since a household genuinely occupying two
-- overlapping enrollments (back-to-back re-entries, or a real
-- data-entry overlap) is still two occupied unit-nights, not one.
-- Every other CTE in this file (`per_project`'s own avg length of stay
-- and % of exits to permanent housing) is untouched by this change --
-- it's scoped to `nightly_activity`/`utilization`/`beds` alone.
--
-- `nightly_activity` is a UNION ALL of two different methods, per an
-- earlier explicit follow-up request that ES-NbN (Night-by-Night,
-- ProjectType = 1) be counted differently from ES-EE/TH -- see its own
-- two branches' comments for the full reasoning, now updated for the
-- household/unit rework. ES-EE and TH count nights HUD-style over the
-- head of household's own enrollment date range (exit day excluded,
-- entry day included, a still-enrolled household counted straight
-- through `cur_end` inclusive). ES-NbN instead counts the head of
-- household's own real `Services.csv` "Bed Night" records, since
-- occupancy there isn't continuous between entry and exit at all --
-- confirmed live that heads of household are reliably tracked with
-- their own bed-night records (94.8% of this FY's ES-NbN HoH
-- enrollments have at least one), so filtering this branch to HoH
-- doesn't silently drop most of the population the way it would if
-- bed-night tracking were done for some other, non-HoH representative
-- member instead.
--
-- Unit nights available is `beds`' own `capacity_count`, summed per
-- project from the same point-in-time Inventory snapshot as the
-- bubble's own bed count above, times the number of days in the FY --
-- the same deliberate steady-capacity-all-year simplification as
-- before, same posture as the sibling hmisguru/baltimore repo's own
-- `inventory.json.py` point-in-time convention rather than a true
-- time-weighted HIC figure.
--
-- `capacity_count` is a hybrid, per-inventory-record choice between
-- `UnitInventory` and `BedInventory`, per explicit follow-up request
-- after live verification showed a plain unit count breaking down for
-- two real projects: WestCOP OASIS Shelter (72 beds, 2 units) and YWCA
-- Yonkers Womens Shelter (50 beds, 1 unit) would have shown utilization
-- over 3,800%. Both are congregate, dorm-style inventory for single
-- adults (`Inventory.HouseholdType = 1`, "households without
-- children") where HUD's own data standard allows recording the whole
-- open dorm space as a single "unit," since there's no per-household
-- partition to count -- a legitimate HMIS convention, not a data
-- error, but one that makes a unit-based denominator meaningless for
-- that inventory. Every other `HouseholdType = 1` record in this
-- dataset runs close to 1:1 beds-to-units already (confirmed live),
-- so those two are a real, if narrow, exception rather than evidence
-- the whole convention is unreliable. `HouseholdType` values other
-- than 1 (3 and 4 are the only others present in this data) belong to
-- family-type inventory where units and beds diverge in exactly the
-- meaningful way this rework is for (confirmed live against actual
-- enrollment ages at two such projects: predominantly adult+child or
-- children-heavy household composition, not singles) -- `capacity_count`
-- uses `UnitInventory` for those records and `BedInventory` only for
-- `HouseholdType = 1`. `bed_count` itself (the bubble's own size
-- encoding) is unchanged by any of this -- only the utilization
-- calculation's own denominator is affected.
-- `utilization_rate` is NULL exactly when `capacity_count` is 0
-- (`SAFE_DIVIDE`'s own zero-denominator behavior) -- the same two
-- zero-bed projects noted above also have zero units, so there's still
-- nothing to compute a rate against; the page skips the ring for those
-- rather than showing a misleading 0%.
--
-- `unit_count`, `avg_households_per_night`, and `avg_people_per_night`
-- are tooltip-only additions, per explicit follow-up request, and feed
-- no other part of this chart. `unit_count` is `beds`'s own plain
-- `SUM(UnitInventory)` -- the raw, unblended figure, distinct from
-- `capacity_count`'s own HouseholdType-gated hybrid used for the
-- utilization rate's math, so the tooltip can show both "how many
-- units this project has" and "what its utilization is computed
-- against" without conflating the two. `avg_households_per_night` is
-- `unit_nights_provided` (the same HoH-only sum `utilization_rate`'s
-- own numerator already uses) divided by days in the FY; it has no
-- capacity denominator of its own, so it's a plain average occupancy
-- count, not a rate. `avg_people_per_night` is the same average but
-- over `person_nights_provided` -- every household member's own
-- nights, not just the HoH's -- computed by `utilization`'s own
-- `nightly_activity` rows via an `is_hoh` flag rather than a second,
-- separately-filtered copy of both `nightly_activity` branches; see
-- that CTE's own comment for why a real per-person count (not an
-- estimate from household size) is reliable here.
WITH bounds AS (
  SELECT
    @report_start AS cur_start,
    DATE_SUB(DATE_ADD(@report_start, INTERVAL 1 YEAR), INTERVAL 1 DAY) AS cur_end
),
qualifying_projects AS (
  SELECT
    p.ProjectID,
    p.ProjectName,
    p.ProjectType AS project_type_code,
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
  -- `capacity_count` is a hybrid, per-inventory-record choice between
  -- units and beds, per explicit follow-up request after live
  -- verification showed a plain SUM(UnitInventory) breaking down for
  -- congregate/dorm-style inventory -- see this CTE's own reference
  -- in the file header for the full reasoning and the two confirmed
  -- real-world cases (WestCOP OASIS Shelter, YWCA Yonkers Womens
  -- Shelter) that would otherwise show utilization over 3,800%.
  SELECT
    ProjectID,
    SUM(BedInventory) AS bed_count,
    SUM(UnitInventory) AS unit_count,
    SUM(CASE WHEN HouseholdType = 1 THEN BedInventory ELSE UnitInventory END) AS capacity_count
  FROM wchmiscsv.Inventory
  WHERE InventoryStartDate <= DATE('{{ export_end }}')
    AND (InventoryEndDate IS NULL OR InventoryEndDate >= DATE('{{ export_end }}'))
  GROUP BY ProjectID
),
nightly_activity AS (
  -- ES-EE (0) and TH (2): occupancy is assumed for every night between
  -- entry and exit, same continuous date-range overlap as before, now
  -- scoped to the head of household's own enrollment only
  -- (`RelationshipToHoH = 1`) -- one row of nights per household, not
  -- per person, since a household occupies one unit together.
  SELECT
    qp.ProjectID,
    GREATEST(DATE_DIFF(
      LEAST(IFNULL(ex.ExitDate, DATE_ADD(b.cur_end, INTERVAL 1 DAY)), DATE_ADD(b.cur_end, INTERVAL 1 DAY)),
      GREATEST(en.EntryDate, b.cur_start),
      DAY
    ), 0) AS nights_in_period,
    en.RelationshipToHoH = 1 AS is_hoh
  FROM wchmiscsv.Enrollment en
  CROSS JOIN bounds b
  JOIN qualifying_projects qp ON en.ProjectID = qp.ProjectID AND qp.project_type_code != 1
  LEFT JOIN wchmiscsv.Exit ex ON en.EnrollmentID = ex.EnrollmentID
  WHERE (en.EnrollmentCoC = 'NY-604' OR en.EnrollmentCoC IS NULL)
    AND en.EntryDate <= b.cur_end
    AND (ex.ExitDate IS NULL OR ex.ExitDate > b.cur_start)

  UNION ALL

  -- ES-NbN (1): occupancy is NOT continuous between entry and exit -- a
  -- household has to be logged present on a specific night via a
  -- Services.csv "Bed Night" record against its own head of
  -- household's enrollment, so using the date-range overlap above
  -- would overcount (confirmed live: every ES-NbN project's real
  -- bed-night total came in lower than the date-range method would have
  -- given it, e.g. YWCA Yonkers Mens Shelter at 25,293 real bed nights
  -- vs. 36,936 the date-range method would have claimed). RecordType =
  -- 200 is HUD's own "Bed Night" service type -- confirmed live that
  -- every RecordType-200 row in this dataset belongs to a ProjectType=1
  -- enrollment, none to any other project type, so no further type
  -- filtering is needed beyond the join to qualifying_projects below.
  -- `RelationshipToHoH = 1` (applied after joining Enrollment, since
  -- Services itself carries no household-role information) scopes this
  -- to the household's own representative bed-night record -- confirmed
  -- live that heads of household are reliably tracked with their own
  -- bed-night records (94.8% of this FY's ES-NbN HoH enrollments have
  -- at least one), not some other non-HoH household member instead.
  -- Each distinct (EnrollmentID, DateProvided) pair within the FY is one
  -- real occupied unit-night; DISTINCT guards a small number of literal
  -- duplicate rows confirmed live (1,583,407 total vs. 1,583,313
  -- distinct pairs CoC-wide, before the HoH restriction).
  SELECT qp.ProjectID, 1 AS nights_in_period, en.RelationshipToHoH = 1 AS is_hoh
  FROM (
    SELECT DISTINCT s.EnrollmentID, s.DateProvided
    FROM wchmiscsv.Services s
    CROSS JOIN bounds b
    WHERE s.RecordType = 200
      AND s.DateProvided BETWEEN b.cur_start AND b.cur_end
  ) nbn
  JOIN wchmiscsv.Enrollment en ON en.EnrollmentID = nbn.EnrollmentID
  JOIN qualifying_projects qp ON en.ProjectID = qp.ProjectID AND qp.project_type_code = 1
  WHERE (en.EnrollmentCoC = 'NY-604' OR en.EnrollmentCoC IS NULL)
),
utilization AS (
  -- `unit_nights_provided` (HoH-only, feeds `utilization_rate`) and
  -- `person_nights_provided` (every household member, feeds the
  -- tooltip's own average-people-in-residence figure) are now computed
  -- from the SAME underlying nightly rows, per explicit follow-up
  -- request to surface average households/people in residence on a
  -- given night -- confirmed live beforehand that non-HoH household
  -- members are independently tracked with their own ES-NbN bed-night
  -- records at essentially the same rate as HoH (96.2% vs. 94.8%), so
  -- a real person-level count is reliable here, not just an estimate.
  SELECT
    ProjectID,
    SUM(IF(is_hoh, nights_in_period, 0)) AS unit_nights_provided,
    SUM(nights_in_period) AS person_nights_provided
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
  IFNULL(b.unit_count, 0) AS unit_count,
  SAFE_DIVIDE(u.unit_nights_provided, (DATE_DIFF(bnd.cur_end, bnd.cur_start, DAY) + 1)) AS avg_households_per_night,
  SAFE_DIVIDE(u.person_nights_provided, (DATE_DIFF(bnd.cur_end, bnd.cur_start, DAY) + 1)) AS avg_people_per_night,
  SAFE_DIVIDE(u.unit_nights_provided, IFNULL(b.capacity_count, 0) * (DATE_DIFF(bnd.cur_end, bnd.cur_start, DAY) + 1)) AS utilization_rate
FROM per_project pp
CROSS JOIN bounds bnd
LEFT JOIN beds b ON b.ProjectID = pp.ProjectID
LEFT JOIN utilization u ON u.ProjectID = pp.ProjectID
ORDER BY pp.project_type, pp.project_name
