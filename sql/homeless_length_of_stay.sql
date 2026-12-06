-- Hand-written, NOT generated from a wcdash YAML -- feeds the Homeless
-- dashboard's Overview tab "Length of Stay by Project Type" tiles. Same
-- report universe, Active Clients convention, and project-type
-- definitions as every other sql/homeless_*.sql file (see
-- sql/homeless_reach.sql's own header), EXCEPT that Street Outreach and
-- the Emergency Shelter/Transitional Housing pair now use two genuinely
-- different methodologies -- see the HYBRID REDESIGN section below.
--
-- RESCOPED from Current FY only to Current vs. Previous FY, per explicit
-- request: "add year over year change in days for the median and
-- averages days in SO, ES, and TH." This reverses the file's own
-- original posture ("a box plot is a single-snapshot distribution, not
-- a current-vs-previous comparison the way the QoQ tables are") -- the
-- tiles that replaced the box plot (see this file's own history further
-- down) can show a YoY change even though a single-FY box plot couldn't
-- usefully have.
--
-- HYBRID REDESIGN, per explicit request ("Let's blend these two
-- approaches. Apply a continuous homelessness definition to people in ES
-- and TH, but measure them separately for distinct ES and TH figures.
-- For SO, you can use the simple reverted methodology combining stayers
-- and leavers for the FY"), itself prompted by a follow-up to the
-- "exited clients only" scoping below ("Let's change 'Length of Stay for
-- Leavers' ... include leavers and stayers ... consistent with the KPI
-- measure 1"):
--
-- * Street Outreach reverts to this file's own ORIGINAL (pre-PR-#93/#94)
--   shape: entry date to exit date for leavers, entry date to the
--   period's own end for stayers (`so_classified`'s
--   `LEAST(COALESCE(ExitDate, period_end), period_end)` -- a leaver whose
--   real exit happened after the period closed is still capped at the
--   period's own end, same "as of the fiscal year's own end" posture
--   as this period's stayers, not their own eventual total stay length).
--   Still one row per person per period (not per continuous episode --
--   SO is a single-enrollment measure, same as every other tile on this
--   dashboard), via the same per-(PersonalID, period) representative-
--   enrollment dedup as before, just with the `ExitDate IS NULL OR` exit
--   test restored so still-enrolled people are included again.
--
-- * Emergency Shelter and Transitional Housing each get their own
--   independent "continuous homelessness" figure, adapted from HUD
--   Measure 1a's own methodology in sql/m1_length_of_time.sql: nights
--   accumulate across however many separate enrollments/episodes a
--   person has (not just one representative enrollment), a stay is
--   negated once the person moves into Permanent Housing (`ph_negation`,
--   ProjectType IN (3, 9, 10, 13) -- PH ends homelessness even though the
--   night being counted is an ES/TH night), [[client end date]] must be
--   the person's own latest qualifying night that falls WITHIN the
--   period (Active Clients Method 5 / HUD step 3), and the final window
--   extends back through an unbroken "island" of nights to a 7-year
--   lookback floor (HUD step 6b's own gaps-and-islands). `entry_criteria`
--   / `hoh_movein` / `ph_negation` are computed ONCE, shared by both ES
--   and TH (both need the same PH move-in negation and the same
--   HoH-move-in-date inheritance -- see m1_length_of_time.sql's own
--   comment on that rule), only diverging at `all_nights`, which is
--   where ES (ProjectType IN (0, 1): date-range nights for ES-EE,
--   real Services.csv bed-nights for ES-NbN) and TH (ProjectType = 2:
--   date-range nights only, same method as ES-EE) split into two
--   separate, NON-nested project_type buckets.
--
--   Three deliberate departures from m1_length_of_time.sql's own shape,
--   since that file computes one combined, cumulative ES+SH(+TH)(+PH)
--   figure across 4 nested rows, not two independent per-type ones:
--   - Safe Haven (ProjectType 8) is left out of both ES and TH entirely,
--     not folded into either -- this dashboard's own `project_type`
--     convention (see `qualifying_projects` below and every other
--     sql/homeless_*.sql file) has never bucketed Safe Haven into
--     "Emergency Shelter" or anywhere else; nothing about this request
--     asked to introduce it, so it stays out, consistent with the rest
--     of this dashboard.
--   - No TH-negates-ES/ES-negates-TH cross logic (m1's own
--     `negated_by_th`, which exists only to stop m1's own "ES+SH alone"
--     row from double-counting a night its own "+TH" row also claims --
--     relevant only because those two rows are nested/cumulative). Since
--     ES and TH are now two fully independent, non-nested figures, each
--     one's own continuous-homelessness clock counts every one of its
--     own qualifying nights regardless of same-day activity in the
--     other, so this negation has no analog here.
--   - No HUD step 5 self-report backdating (Measure 1b; DateToStreetESSH)
--     -- the KPI dashboard's own "Average length of time homeless" this
--     redesign is meant to be consistent with is explicitly Measure 1a
--     (spm.json.py's own `"measure": "Measure 1a"`), which per
--     m1_length_of_time.sql's own comment "never sees self-reported
--     data" either.
--
--   `client_household`/`continuous_household_members` recover each
--   qualifying person's own household composition as of their own
--   [client end date] (the closest analog to the single "EntryDate"
--   every other reference-date-based classification in this dashboard
--   uses), via whichever of their own qualifying nights actually lands
--   on that date -- ties (two enrollments covering the exact same
--   calendar night, which real data practically never produces) break
--   on the larger EnrollmentID, the same "pick one, deterministically"
--   convention `rep`/`so_rep` below already use.
--
--   Jinja-gated on `{{ filters.project_type }}` so a Project Type filter
--   narrowed to "Street Outreach" skips the ES/TH continuous pipeline's
--   own (considerably heavier, 7-year-lookback, per-enrollment
--   GENERATE_DATE_ARRAY) CTEs entirely, and vice versa -- the ES and TH
--   figures stay unioned together under that same gate rather than each
--   getting its own, since they already share the expensive
--   `entry_criteria`/`ph_negation` derivation and splitting only at
--   `all_nights` costs little beyond what computing either alone already
--   does.
--
-- `GREATEST(..., 0)` in `so_classified` guards against the same genuine
-- HMIS data irregularity sql/homeless_reach.sql's own header documents
-- (an enrollment with its ExitDate recorded before its own EntryDate) --
-- confirmed live (before this redesign), it surfaced as a single Street
-- Outreach row with a -13-day stay before this floor. Emergency
-- Shelter/Transitional Housing never needed this floor even before the
-- redesign (their own Active Clients test required `ExitDate > EntryDate`);
-- Street Outreach's own test deliberately omits that (a legitimate
-- same-day contact has `ExitDate = EntryDate`), so it alone still needs
-- this floor under the new continuous ES/TH pipeline too, which counts
-- nights (never negative by construction) rather than a raw date diff.
WITH bounds AS (
  SELECT
    @report_start AS cur_start,
    DATE_SUB(DATE_ADD(@report_start, INTERVAL 1 YEAR), INTERVAL 1 DAY) AS cur_end,
    DATE_SUB(@report_start, INTERVAL 1 YEAR) AS prev_start,
    DATE_SUB(@report_start, INTERVAL 1 DAY) AS prev_end
),
periods AS (
  SELECT 'Previous FY' AS period, prev_start AS period_start, prev_end AS period_end,
    DATE_SUB(prev_start, INTERVAL 7 YEAR) AS lookback_stop
  FROM bounds
  UNION ALL
  SELECT 'Current FY', cur_start, cur_end, DATE_SUB(cur_start, INTERVAL 7 YEAR)
  FROM bounds
)
{% if filters.project_type in ('All Project Types', 'Street Outreach') %}
,
-- ---------- Street Outreach: simple leavers + stayers revert ----------
so_projects AS (
  SELECT p.ProjectID
  FROM wchmiscsv.Project p
  WHERE p.ContinuumProject = 1 AND p.ProjectType = 4
),
so_active_enrollments AS (
  SELECT en.EnrollmentID, en.PersonalID, en.HouseholdID, en.EntryDate, ex.ExitDate, pe.period, pe.period_end
  FROM wchmiscsv.Enrollment en
  CROSS JOIN periods pe
  JOIN so_projects sp ON en.ProjectID = sp.ProjectID
  LEFT JOIN wchmiscsv.Exit ex ON en.EnrollmentID = ex.EnrollmentID
  WHERE (en.EnrollmentCoC = 'NY-604' OR en.EnrollmentCoC IS NULL)
    AND en.EntryDate <= pe.period_end
    AND (ex.ExitDate IS NULL OR ex.ExitDate > pe.period_start)
),
so_rep AS (
  SELECT PersonalID, period, HouseholdID, EntryDate, ExitDate, period_end FROM (
    SELECT PersonalID, period, HouseholdID, EntryDate, ExitDate, period_end,
      ROW_NUMBER() OVER (PARTITION BY PersonalID, period ORDER BY EntryDate DESC, EnrollmentID DESC) AS rn
    FROM so_active_enrollments
  ) WHERE rn = 1
),
so_household_members AS (
  SELECT
    r.PersonalID AS rep_person, r.period, r.HouseholdID,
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
  FROM so_rep r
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
so_household_ages AS (
  SELECT rep_person, period, HouseholdID,
    COUNTIF(age IS NOT NULL AND age >= 18) AS adult_cnt,
    COUNTIF(age IS NOT NULL AND age < 18) AS child_cnt
  FROM so_household_members
  GROUP BY rep_person, period, HouseholdID
),
so_classified AS (
  SELECT
    r.period,
    'Street Outreach' AS project_type,
    CASE
      WHEN ha.adult_cnt > 0 AND ha.child_cnt = 0 THEN 'Adults Only'
      WHEN ha.adult_cnt > 0 AND ha.child_cnt > 0 THEN 'Families with Children'
      WHEN ha.adult_cnt = 0 AND ha.child_cnt > 0 THEN 'Unaccompanied Minors'
      ELSE 'Unknown Household Type'
    END AS household_type,
    GREATEST(DATE_DIFF(LEAST(COALESCE(r.ExitDate, r.period_end), r.period_end), r.EntryDate, DAY), 0) AS length_of_stay_days
  FROM so_rep r
  LEFT JOIN so_household_ages ha ON ha.rep_person = r.PersonalID AND ha.period = r.period
)
{% endif %}
{% if filters.project_type in ('All Project Types', 'Emergency Shelter', 'Transitional Housing') %}
,
-- ---------- Emergency Shelter / Transitional Housing: continuous homelessness ----------
nights_qualifying_projects AS (
  SELECT p.ProjectID, p.ProjectType
  FROM wchmiscsv.Project p
  WHERE p.ContinuumProject = 1 AND p.ProjectType IN (0, 1, 2, 3, 9, 10, 13)
),
entry_criteria_raw AS (
  SELECT
    en.EnrollmentID, en.PersonalID, en.HouseholdID, en.RelationshipToHoH,
    qp.ProjectType, en.EntryDate, ex.ExitDate,
    pe.period, pe.period_start, pe.period_end, pe.lookback_stop,
    CASE WHEN en.MoveInDate IS NOT NULL
      AND en.MoveInDate >= en.EntryDate
      AND (ex.ExitDate IS NULL OR en.MoveInDate <= ex.ExitDate)
      AND en.MoveInDate <= pe.period_end
    THEN en.MoveInDate END AS own_move_in
  FROM wchmiscsv.Enrollment en
  JOIN nights_qualifying_projects qp ON en.ProjectID = qp.ProjectID
  LEFT JOIN wchmiscsv.Exit ex ON en.EnrollmentID = ex.EnrollmentID
  CROSS JOIN periods pe
  WHERE (en.EnrollmentCoC = 'NY-604' OR en.EnrollmentCoC IS NULL)
),
hoh_movein AS (
  -- Housing move-in date is only required on the Head of Household; inherit it to
  -- other household members per the HMIS Reporting Glossary's "Handling Housing
  -- Move-In Dates" rules -- same inheritance m1_length_of_time.sql uses.
  SELECT HouseholdID, period, own_move_in AS hoh_move_in_date
  FROM entry_criteria_raw
  WHERE RelationshipToHoH = 1
),
entry_criteria AS (
  SELECT
    ecr.EnrollmentID, ecr.PersonalID, ecr.HouseholdID, ecr.ProjectType, ecr.EntryDate, ecr.ExitDate,
    ecr.period, ecr.period_start, ecr.period_end, ecr.lookback_stop,
    CASE
      WHEN ecr.RelationshipToHoH = 1 THEN ecr.own_move_in
      WHEN hm.hoh_move_in_date IS NULL THEN NULL
      WHEN ecr.EntryDate <= hm.hoh_move_in_date
           AND (ecr.ExitDate IS NULL OR ecr.ExitDate >= hm.hoh_move_in_date) THEN hm.hoh_move_in_date
      WHEN ecr.EntryDate > hm.hoh_move_in_date THEN ecr.EntryDate
      ELSE NULL
    END AS MoveInDate
  FROM entry_criteria_raw ecr
  LEFT JOIN hoh_movein hm ON hm.HouseholdID = ecr.HouseholdID AND hm.period = ecr.period
),
es_th_nights AS (
  -- ES-EE (0) and TH (2) continuous date-range nights, same method
  -- m1_length_of_time.sql uses for its own ProjectType IN (0, 2, 8).
  SELECT ec.PersonalID, ec.ProjectType, ec.EnrollmentID, ec.HouseholdID, ec.period, stay_date
  FROM entry_criteria ec,
    UNNEST(GENERATE_DATE_ARRAY(
      GREATEST(ec.EntryDate, ec.lookback_stop),
      LEAST(DATE_SUB(COALESCE(ec.ExitDate, DATE_ADD(ec.period_end, INTERVAL 1 DAY)), INTERVAL 1 DAY), ec.period_end)
    )) AS stay_date
  WHERE ec.ProjectType IN (0, 2)
    AND GREATEST(ec.EntryDate, ec.lookback_stop)
      <= LEAST(DATE_SUB(COALESCE(ec.ExitDate, DATE_ADD(ec.period_end, INTERVAL 1 DAY)), INTERVAL 1 DAY), ec.period_end)
),
nbn_nights AS (
  -- ES-NbN (1) real bed-night records, same method m1_length_of_time.sql uses.
  SELECT ec.PersonalID, ec.ProjectType, ec.EnrollmentID, ec.HouseholdID, ec.period, s.DateProvided AS stay_date
  FROM entry_criteria ec
  JOIN wchmiscsv.Services s ON s.EnrollmentID = ec.EnrollmentID
  WHERE ec.ProjectType = 1
    AND s.RecordType = 200
    AND s.DateProvided >= GREATEST(ec.EntryDate, ec.lookback_stop)
    AND s.DateProvided <= LEAST(COALESCE(DATE_SUB(ec.ExitDate, INTERVAL 1 DAY), ec.period_end), ec.period_end)
),
shelter_nights_base AS (
  SELECT * FROM es_th_nights
  UNION ALL
  SELECT * FROM nbn_nights
),
ph_negation AS (
  -- Once a person has moved into Permanent Housing, their continuous
  -- homelessness clock stops even for a later-reported ES/TH night --
  -- same PH move-in negation m1_length_of_time.sql's own ph_negation CTE
  -- applies, just period-aware here (crossed with 2 periods instead of 1
  -- bounds row).
  SELECT PersonalID, period, MoveInDate AS neg_start, COALESCE(ExitDate, DATE_ADD(period_end, INTERVAL 1 DAY)) AS neg_end
  FROM entry_criteria
  WHERE ProjectType IN (3, 9, 10, 13) AND MoveInDate IS NOT NULL AND MoveInDate <= period_end
),
shelter_nights_flagged AS (
  SELECT
    sn.PersonalID, sn.ProjectType, sn.EnrollmentID, sn.HouseholdID, sn.period, sn.stay_date,
    EXISTS (
      SELECT 1 FROM ph_negation pn
      WHERE pn.PersonalID = sn.PersonalID AND pn.period = sn.period
        AND sn.stay_date >= pn.neg_start AND sn.stay_date < pn.neg_end
    ) AS negated_by_ph
  FROM shelter_nights_base sn
),
all_nights AS (
  -- ES and TH are two independent, non-nested figures (not m1's own
  -- cumulative ES+SH-then-+TH rows), so neither negates the other's
  -- same-day nights -- see this file's own header.
  SELECT 'Emergency Shelter' AS project_type, period, PersonalID, EnrollmentID, HouseholdID, stay_date
  FROM shelter_nights_flagged WHERE ProjectType IN (0, 1) AND NOT negated_by_ph
  UNION ALL
  SELECT 'Transitional Housing', period, PersonalID, EnrollmentID, HouseholdID, stay_date
  FROM shelter_nights_flagged WHERE ProjectType = 2 AND NOT negated_by_ph
),
bounded AS (
  SELECT an.project_type, an.period, an.PersonalID, an.EnrollmentID, an.HouseholdID, an.stay_date
  FROM all_nights an
  JOIN periods pe ON pe.period = an.period
  WHERE an.stay_date <= pe.period_end
),
client_end AS (
  -- Active Clients Method 5 + HUD step 3: [client end date] must be the client's latest
  -- night that falls WITHIN the report period, not merely before it.
  SELECT b.project_type, b.period, b.PersonalID, MAX(b.stay_date) AS client_end_date
  FROM bounded b
  JOIN periods pe ON pe.period = b.period
  WHERE b.stay_date >= pe.period_start
  GROUP BY b.project_type, b.period, b.PersonalID
),
islands AS (
  -- HUD step 6b: gaps-and-islands, same construction as
  -- m1_length_of_time.sql's own islands CTE, partitioned by project_type
  -- (in place of m1's row_label) and period as well as PersonalID.
  SELECT project_type, period, PersonalID, MIN(stay_date) AS island_min, MAX(stay_date) AS island_max
  FROM (
    SELECT project_type, period, PersonalID, stay_date,
      DATE_SUB(stay_date, INTERVAL CAST(ROW_NUMBER() OVER (PARTITION BY project_type, period, PersonalID ORDER BY stay_date) AS INT64) DAY) AS grp
    FROM (
      SELECT DISTINCT b.project_type, b.period, b.PersonalID, b.stay_date
      FROM bounded b
      JOIN client_end ce ON ce.project_type = b.project_type AND ce.period = b.period AND ce.PersonalID = b.PersonalID
      WHERE b.stay_date <= ce.client_end_date
    )
  )
  GROUP BY project_type, period, PersonalID, grp
),
client_window AS (
  SELECT ce.project_type, ce.period, ce.PersonalID, ce.client_end_date,
    DATE_SUB(ce.client_end_date, INTERVAL 365 DAY) AS client_start_raw,
    pe.lookback_stop
  FROM client_end ce
  JOIN periods pe ON pe.period = ce.period
),
client_window_extended AS (
  SELECT cw.project_type, cw.period, cw.PersonalID, cw.client_end_date,
    CASE WHEN isl.island_min IS NOT NULL THEN GREATEST(isl.island_min, cw.lookback_stop)
         ELSE GREATEST(cw.client_start_raw, cw.lookback_stop) END AS client_start_date
  FROM client_window cw
  LEFT JOIN islands isl ON isl.project_type = cw.project_type AND isl.period = cw.period AND isl.PersonalID = cw.PersonalID
    -- "adjacent" means the island covers the day before the anchor, same
    -- convention m1_length_of_time.sql's own client_window_extended uses.
    AND isl.island_min <= DATE_SUB(cw.client_start_raw, INTERVAL 1 DAY)
    AND isl.island_max >= DATE_SUB(cw.client_start_raw, INTERVAL 1 DAY)
),
client_lot AS (
  SELECT
    cw.project_type, cw.period, cw.PersonalID,
    COUNT(DISTINCT b.stay_date) AS length_of_stay_days
  FROM client_window_extended cw
  JOIN bounded b
    ON b.project_type = cw.project_type AND b.period = cw.period AND b.PersonalID = cw.PersonalID
   AND b.stay_date >= cw.client_start_date AND b.stay_date <= cw.client_end_date
  GROUP BY cw.project_type, cw.period, cw.PersonalID
),
client_household AS (
  -- Household composition as of each person's own [client end date] --
  -- the representative enrollment is whichever one of their own
  -- qualifying nights actually produced that final night; ties break on
  -- the larger EnrollmentID (same "pick one" convention so_rep uses).
  SELECT project_type, period, PersonalID, HouseholdID, client_end_date FROM (
    SELECT ce.project_type, ce.period, ce.PersonalID, b.HouseholdID, ce.client_end_date,
      ROW_NUMBER() OVER (PARTITION BY ce.project_type, ce.period, ce.PersonalID ORDER BY b.EnrollmentID DESC) AS rn
    FROM client_end ce
    JOIN bounded b ON b.project_type = ce.project_type AND b.period = ce.period AND b.PersonalID = ce.PersonalID
      AND b.stay_date = ce.client_end_date
  ) WHERE rn = 1
),
continuous_household_members AS (
  SELECT
    ch.PersonalID AS rep_person, ch.project_type, ch.period, ch.HouseholdID,
    cl.PersonalID AS member_person,
    CASE
      WHEN cl.DOB IS NULL THEN NULL
      ELSE DATE_DIFF(ch.client_end_date, cl.DOB, YEAR)
        - IF(
            EXTRACT(MONTH FROM cl.DOB) * 100 + EXTRACT(DAY FROM cl.DOB)
              > EXTRACT(MONTH FROM ch.client_end_date) * 100 + EXTRACT(DAY FROM ch.client_end_date),
            1, 0
          )
    END AS age
  FROM client_household ch
  JOIN wchmiscsv.Enrollment en2 ON en2.HouseholdID = ch.HouseholdID
  JOIN wchmiscsv.Project p2 ON en2.ProjectID = p2.ProjectID
  JOIN wchmiscsv.Client cl ON cl.PersonalID = en2.PersonalID
  LEFT JOIN wchmiscsv.Exit ex2 ON ex2.EnrollmentID = en2.EnrollmentID
  WHERE en2.EntryDate <= ch.client_end_date
    AND (
      ex2.ExitDate IS NULL
      OR (p2.ProjectType = 4 AND ex2.ExitDate >= ch.client_end_date)
      OR (p2.ProjectType != 4 AND ex2.ExitDate > ch.client_end_date)
    )
),
continuous_household_ages AS (
  SELECT rep_person, project_type, period, HouseholdID,
    COUNTIF(age IS NOT NULL AND age >= 18) AS adult_cnt,
    COUNTIF(age IS NOT NULL AND age < 18) AS child_cnt
  FROM continuous_household_members
  GROUP BY rep_person, project_type, period, HouseholdID
),
continuous_classified AS (
  SELECT
    cl.period,
    cl.project_type,
    CASE
      WHEN ha.adult_cnt > 0 AND ha.child_cnt = 0 THEN 'Adults Only'
      WHEN ha.adult_cnt > 0 AND ha.child_cnt > 0 THEN 'Families with Children'
      WHEN ha.adult_cnt = 0 AND ha.child_cnt > 0 THEN 'Unaccompanied Minors'
      ELSE 'Unknown Household Type'
    END AS household_type,
    cl.length_of_stay_days
  FROM client_lot cl
  LEFT JOIN continuous_household_ages ha
    ON ha.rep_person = cl.PersonalID AND ha.project_type = cl.project_type AND ha.period = cl.period
)
{% endif %}
SELECT period, project_type, length_of_stay_days
FROM (
  {% if filters.project_type in ('All Project Types', 'Street Outreach') %}
  SELECT period, project_type, household_type, length_of_stay_days FROM so_classified
  {% endif %}
  {% if filters.project_type == 'All Project Types' %}
  UNION ALL
  {% endif %}
  {% if filters.project_type in ('All Project Types', 'Emergency Shelter', 'Transitional Housing') %}
  SELECT period, project_type, household_type, length_of_stay_days
  FROM continuous_classified
  WHERE '{{ filters.project_type }}' = 'All Project Types' OR project_type = '{{ filters.project_type }}'
  {% endif %}
) combined
WHERE ('{{ filters.household_type }}' = 'All Household Types' OR household_type = '{{ filters.household_type }}')
