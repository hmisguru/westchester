// Homelessness Dashboard (/homelessness/) -- a deep dive into Local Measure
// 3.3 "People in Street Outreach, Emergency Shelter, or Transitional
// Housing" from the KPI dashboard. Unlike /bridge/, there is no DAC YAML
// behind this page -- see src/data/homelessness.json.py and CLAUDE.md's
// Homelessness Dashboard section for why (Bridge's own Overview/
// Demographics widgets read a pre-aggregated Sheet scoped to "interim
// housing" that has no Street Outreach value at all). Modeled on Bridge's
// Overview tab *widget shapes* only: reach tiles, a trend line chart, a
// stacked bar -- all hand-driven from sql/homeless_*.sql's own result
// shape rather than YAML display config, the same no-YAML convention
// coordinated-entry.js already uses.
//
// Class prefix "hl-" throughout (kept from this page's original /homeless/
// route name -- an internal CSS namespace, not user-facing, so it wasn't
// renamed along with the route).

import * as Plot from "npm:@observablehq/plot";
import {format as d3format} from "npm:d3-format";
import {html, svg} from "npm:htl";
import * as Inputs from "npm:@observablehq/inputs";
import {pie as d3pie, arc as d3arc} from "npm:d3-shape";
import {sankey as d3sankey, sankeyLinkHorizontal as d3sankeyLinkHorizontal} from "npm:d3-sankey";
import {resize} from "observablehq:stdlib";

// Validated categorical palette (dataviz skill reference instance), same
// var(--series-N) convention as dashboard.js/coordinated-entry.js --
// homelessness.css defines the light steps on :root and redefines them under
// html[data-theme="dark"], so toggling the theme recolors every chart with
// no re-render.
const SERIES = [1, 2, 3, 4, 5, 6, 7, 8].map((n) => `var(--series-${n})`);
const integer = d3format(",~f");

const PROJECT_TYPE_ORDER = ["Street Outreach", "Emergency Shelter", "Transitional Housing"];
const LIVING_SITUATION_ORDER = ["Street", "Emergency & Temporary", "Friends & Family", "Institutional Setting", "Permanent Setting", "Unknown"];

function empty() {
  return html`<p class="hl-empty">No data for this selection.</p>`;
}

/** Rows for one of the precomputed queries (reach/trend/flow/sankey/...), for the current filter selection. */
export function widgetRows(doc, qkey, filterValues) {
  const qid = doc.results[filterValues.join("|")]?.[qkey];
  if (!qid) return [];
  const {columns, rows} = doc.data[qid];
  return rows.map((r) => Object.fromEntries(columns.map((c, i) => [c, r[i]])));
}

// `fullOrder` (defaulting to `domain` itself, for a caller whose domain is
// never filtered down) decouples each entity's own color from its
// position within whatever subset is currently visible -- color follows
// the entity, never its rank among the survivors. Found live while
// building the Length of Stay chart below: without this, filtering the
// page's own Project Type selector down to a single type (e.g.
// "Transitional Housing") repainted that one survivor as SERIES[0]
// (blue, Street Outreach's own color) instead of keeping its usual
// SERIES[2] (green) -- a real, pre-existing bug in the two Trend charts
// above (confirmed live via the same filtered screenshot), not something
// newly introduced here; fixed at this shared root rather than worked
// around per call site.
function colorScale(domain, fullOrder = domain) {
  return {domain, range: domain.map((d) => SERIES[fullOrder.indexOf(d) % SERIES.length]), legend: true};
}

/** Linear-interpolation quantile over an already-ascending-sorted array --
 * the same algorithm (and so the same results) as d3.quantile. Used by
 * renderLengthOfStayTiles() for its own median tile, so a median
 * computed here matches what the pinned @observablehq/plot version's
 * `boxY` mark (used by this widget's own earlier box-and-whisker shape,
 * before it was replaced by plain tiles -- see CLAUDE.md) would have
 * drawn, rather than drifting from a differently-interpolated method. */
function quantileSorted(sorted, p) {
  const n = sorted.length;
  if (!n) return NaN;
  if (p <= 0) return sorted[0];
  if (p >= 1) return sorted[n - 1];
  const i = (n - 1) * p;
  const lo = Math.floor(i);
  const hi = Math.min(lo + 1, n - 1);
  return sorted[lo] + (sorted[hi] - sorted[lo]) * (i - lo);
}

/** A current-vs-previous-FY reach tile (Persons, Households, Single
 * Adults, or Families). Neither direction is inherently better here --
 * more or fewer people active in Street Outreach/ES/TH can reflect more
 * need, more outreach capacity, or real progress, the same ambiguous-
 * direction reasoning coordinated-entry.js's own renderStatTile() already
 * documents for its "People reaching CE" tile -- so this shows a neutral
 * arrow and a plain more/fewer sentence, never an Improved/Worsened label
 * or a color judgment.
 *
 * `REACH_NOUNS` was added alongside the Single Adults/Families tiles,
 * generalizing the previous households-vs-people-only ternary to a
 * lookup so "families" gets its own noun ("3 more families...") rather
 * than falling through to "people" -- "single_adults" still falls
 * through to the default "people", which already reads correctly.
 *
 * The optional `extra(cur)` callback, added for the Families tile's own
 * "Average size: n people" line (per explicit request), lets one tile
 * append a supplementary stat without making every other call site that
 * doesn't pass it do anything differently -- it runs after the YoY
 * change line (the primary count and its own immediate YoY context read
 * together first; a non-YoY supplementary detail like average family
 * size reads as a separate, later line, not mixed into that sentence). */
const REACH_NOUNS = {households: "households", families: "families"};
function renderReachTile(field, rows, extra) {
  if (!rows.length) return empty();
  const cur = rows.find((r) => r.period === "Current FY");
  const prev = rows.find((r) => r.period === "Previous FY");
  if (!cur) return empty();
  const body = [html`<div class="hl-metric">${integer(cur[field])}</div>`];
  if (prev) {
    const diff = cur[field] - prev[field];
    const arrow = diff > 0 ? "▲" : diff < 0 ? "▼" : "●";
    const noun = REACH_NOUNS[field] ?? "people";
    body.push(html`<p class="hl-metric-note">${arrow} <strong>${integer(Math.abs(diff))}</strong> ${diff >= 0 ? "more" : "fewer"} ${noun} than the previous fiscal year (${integer(prev[field])}).</p>`);
  }
  const extraLine = extra?.(cur);
  if (extraLine) body.push(extraLine);
  return body;
}

/** "Persons/Households active by project type over time" -- 12 trailing
 * complete calendar months, one line per project type (Street Outreach/
 * Emergency Shelter/Transitional Housing), colored from the shared SERIES
 * palette in a fixed order so a line's color stays the same across both
 * charts and across filter changes. Per explicit request, this matches
 * "System Flow and Trend Over Time"'s own 12-month window exactly (was
 * previously 8 trailing calendar quarters).
 *
 * sql/homeless_trend.sql's own `period_types` CTE now guarantees a row for
 * every (month, project type) combination the current Project Type filter
 * allows, even when genuinely zero people are active that month -- so,
 * unlike before this change, no JS-side zero-fill is needed here; `rows`
 * comes back already complete and in chronological order. */
function renderTrendChart(rows, field, yLabel) {
  if (!rows.length) return empty();
  const periods = [...new Set(rows.map((r) => r.period))];
  const types = PROJECT_TYPE_ORDER.filter((t) => rows.some((r) => r.project_type === t));
  const fmt = d3format(",~f");
  return resize((width) => Plot.plot({
    width,
    height: 320,
    marginLeft: 56,
    // marginBottom raised from the default to fit -35deg-rotated month
    // labels ("Nov 2026") without clipping against the bottom of the
    // chart's own SVG -- same fix Bridge's own trend charts use.
    marginBottom: 48,
    x: {type: "point", domain: periods, label: null, padding: 0.3, tickRotate: -35},
    y: {grid: true, zero: true, label: yLabel, tickFormat: fmt},
    color: colorScale(types, PROJECT_TYPE_ORDER),
    marks: [
      Plot.ruleY([0]),
      Plot.lineY(rows, {x: "period", y: field, stroke: "project_type", strokeWidth: 2}),
      Plot.dot(rows, {x: "period", y: field, fill: "project_type", r: 4, stroke: "var(--theme-background)", strokeWidth: 2}),
      Plot.tip(rows, Plot.pointer({x: "period", y: field, stroke: "project_type", channels: {"Project type": "project_type", [yLabel]: field}, format: {y: false, stroke: false, x: true, "Project type": true, [yLabel]: fmt}}))
    ]
  }));
}

/** "System Flow and Trend Over Time" -- monthly net flow (entries minus
 * exits, i.e. a literal gain/loss of active clients) across 12 trailing
 * complete calendar months, modeled on the private
 * hmisguru/westchester-dac repo's own widget of the same name
 * (wcshelterutilization.yml, Emergency-Shelter-only there), extended per
 * explicit request to this dashboard's own Street Outreach and
 * Transitional Housing too (Westchester has no Safe Haven, so there's
 * nothing to drop there) and to respect this page's own Project Type and
 * Household Type filters, same as every other Overview chart. Bars are a
 * single neutral color rather than colored by sign -- net flow (more
 * people entering than leaving, or the reverse) isn't inherently good or
 * bad, the same ambiguous-direction posture this dashboard's own reach
 * tiles already take (see renderReachTile()'s own header comment), so no
 * green/red value judgment is applied here either. */
function renderFlowChart(rows) {
  if (!rows.length) return empty();
  const fmt = integer;
  const periods = rows.map((r) => r.period);
  const chart = resize((width) => Plot.plot({
    width,
    height: 320,
    marginLeft: 56,
    // tickRotate + marginBottom: same -35deg/48px fix as this file's other
    // long-label "over time" charts (renderTrendChart).
    marginBottom: 48,
    x: {domain: periods, label: null, padding: 0.3, tickRotate: -35},
    y: {grid: true, zero: true, label: "Net flow (entries − exits)", tickFormat: fmt},
    marks: [
      Plot.ruleY([0]),
      Plot.barY(rows, {
        x: "period", y: "net_flow", fill: "var(--series-1)", inset: 1, rx: 2,
        channels: {Entries: "inflow_count", Exits: "outflow_count"},
        tip: {format: {x: true, y: fmt, Entries: fmt, Exits: fmt}}
      }),
      Plot.lineY(rows, {x: "period", y: "trend_value", stroke: "var(--hl-muted)", strokeWidth: 2, strokeDasharray: "5,4"})
    ]
  }));
  return html`<div class="hl-chart-wrap">
    <p class="hl-chart-note">Bars show each month's net flow (entries minus exits); the dashed line is the 12-month trend.</p>
    ${chart}
  </div>`;
}

/** "Length of Stay by Project Type" -- replaced the earlier box-and-
 * whisker chart entirely with one plain tile per project type showing
 * its own average and median `length_of_stay_days`, per explicit
 * request. That request followed a direct question about swapping the
 * box plot for a "momental skewness chart" -- skewness (the third
 * standardized moment) is a single number per project type, not a chart
 * shape, so there's nothing a "skewness chart" could draw that the box
 * plot's own quartile asymmetry didn't already show; offered either
 * adding skewness as a tooltip stat (keeping the box plot) or dropping
 * the chart, and its whole distribution-level detail (IQR, whiskers,
 * outliers), for plain tiles -- the latter was chosen. Filtering to a
 * single Project Type collapses this to one tile, same as every other
 * widget on this tab.
 * `quantileSorted()` (kept from the removed chart's own tooltip, same
 * linear-interpolation algorithm `boxY` used internally) computes the
 * median; the average is a plain mean. Each tile's own top border uses
 * that project type's own fixed `SERIES` color -- the same "color
 * follows the entity" lookup `colorScale()` uses elsewhere on this tab,
 * just applied directly to a CSS custom property instead of a Plot
 * color scale, since there's no chart here any more to hand a scale
 * to.
 *
 * Per a later explicit request ("add year over year change in days for
 * the median and averages days in SO, ES, and TH"), `rows` is now long
 * format (period, project_type, length_of_stay_days) instead of Current-
 * FY-only -- see sql/homeless_length_of_stay.sql's own header for that
 * rescoping. Each tile now also shows the Current-vs-Previous-FY change,
 * in days, for both its own average and its own median. Neither
 * direction is inherently better here -- a shorter length of stay can
 * reflect faster housing placement or, just as easily, less thorough
 * engagement before an exit, the same ambiguous-direction reasoning
 * renderReachTile() above already documents for its own YoY figure -- so
 * this shows a neutral arrow and a plain more/fewer-days sentence, never
 * an Improved/Worsened label or a color judgment. A project type with no
 * Previous FY data at all (not currently possible for SO/ES/TH, which all
 * have real activity in both periods, but handled rather than assumed)
 * shows its own Current FY figures with no change line, rather than a
 * misleading comparison against nothing.
 *
 * `changeNote()`'s own wording was refined on explicit follow-up: no +/-
 * sign (the arrow already carries direction) and no "d" unit suffix, and
 * "vs. previous FY" reworded to "since previous year" -- e.g. "▲ 23
 * since previous year" rather than the original "▲ +23d vs. previous FY".
 *
 * HYBRID REDESIGN, per explicit request ("Let's blend these two
 * approaches. Apply a continuous homelessness definition to people in ES
 * and TH, but measure them separately for distinct ES and TH figures.
 * For SO, you can use the simple reverted methodology combining stayers
 * and leavers for the FY"): this function itself is unchanged -- it
 * already just takes whatever raw per-person `length_of_stay_days` rows
 * it's handed and computes mean/median client-side, so it doesn't care
 * whether a given row came from SO's own simple entry-to-exit span or
 * ES/TH's own continuous-homelessness nights count. Only
 * sql/homeless_length_of_stay.sql's own population/methodology per
 * project type changed -- see that file's own header for the full
 * redesign (SO: leavers + stayers again, simple span; ES/TH: adapted
 * from HUD Measure 1a's own continuous-homelessness methodology in
 * sql/m1_length_of_time.sql, each computed as its own independent,
 * non-nested figure). This also reverses the tile's own previous name,
 * "Length of Stay for Leavers" (PR #117) -- that rename clarified an
 * exited-only scope that no longer describes what this tile measures,
 * now that SO includes stayers again and ES/TH are per-person continuous
 * figures rather than per-enrollment spans at all. */
function renderLengthOfStayTiles(rows) {
  if (!rows.length) return empty();
  const types = PROJECT_TYPE_ORDER.filter((t) => rows.some((r) => r.project_type === t));
  const round = (n) => integer(Math.round(n));
  const stats = (values) => {
    const sorted = [...values].sort((a, b) => a - b);
    return {median: quantileSorted(sorted, 0.5), mean: sorted.reduce((a, b) => a + b, 0) / sorted.length};
  };
  const changeNote = (cur, prev) => {
    const diff = cur - prev;
    const arrow = diff > 0 ? "▲" : diff < 0 ? "▼" : "●";
    return html`<span class="hl-los-tile-change">${arrow} ${round(Math.abs(diff))} since previous year</span>`;
  };
  return html`<div class="hl-los-tiles">${types.map((t) => {
    const curValues = rows.filter((r) => r.period === "Current FY" && r.project_type === t).map((r) => r.length_of_stay_days);
    const prevValues = rows.filter((r) => r.period === "Previous FY" && r.project_type === t).map((r) => r.length_of_stay_days);
    const cur = stats(curValues);
    const prev = prevValues.length ? stats(prevValues) : null;
    const color = SERIES[PROJECT_TYPE_ORDER.indexOf(t) % SERIES.length];
    return html`<div class="hl-los-tile" style=${`border-top-color:${color}`}>
      <p class="hl-los-tile-label">${t}</p>
      <p class="hl-los-tile-stat"><span class="hl-los-tile-value">${round(cur.mean)}</span> average days</p>
      ${prev ? html`<p class="hl-los-tile-change-line">${changeNote(cur.mean, prev.mean)}</p>` : null}
      <p class="hl-los-tile-stat"><span class="hl-los-tile-value">${round(cur.median)}</span> median days</p>
      ${prev ? html`<p class="hl-los-tile-change-line">${changeNote(cur.median, prev.median)}</p>` : null}
    </div>`;
  })}</div>`;
}

// "Client Flow: Prior Living Situation -> Project Type -> Exit Outcome" --
// a 3-stage Sankey over the same Active Clients population as every other
// Overview chart, per explicit request. The pinned @observablehq/plot
// version has no Sankey mark (the same "Plot can't draw this layout"
// situation this file's own renderDonut() is already in for pie/arc), so
// node/link geometry comes from the npm:d3-sankey layout generator and is
// emitted as raw SVG via htl's svg tag, same hand-built-SVG technique as
// renderDonut().
//
// sql/homeless_sankey.sql's own header explains the load-bearing design
// choice of leaving the page's own Project Type filter in effect here
// (selecting a single project type collapses the middle stage to one node,
// same as every other Overview chart on this page).
//
// Still-enrolled clients (no Exit record yet) do NOT flow into the Exit
// Outcome stage, per explicit request -- an earlier version gave them a
// 7th "Still Enrolled" node there, but they dominated it (over half of
// total flow in the real data), squeezing the real destination categories
// into thin, hard-to-compare ribbons. renderSankeyChart() instead renders
// each Project Type node's own still-enrolled share as a muted,
// non-flowing cap on that same node -- see that function's own comment.
const SANKEY_LIVING_SITUATION_ORDER = LIVING_SITUATION_ORDER;
const SANKEY_EXIT_ORDER = ["Street", "Emergency & Temporary", "Institutional", "Permanent", "Other", "Unknown"];
// Display-only short forms for node labels, never touching
// sql/homeless_sankey.sql -- same abbreviate-for-the-axis-only convention
// AGE_SHORT_LABELS uses below. "Emergency & Temporary" (both sides) and
// "Friends & Family" (left) are short enough to show in full already, so
// only the two names that still read better abbreviated keep an entry
// here.
const SANKEY_SHORT_LABELS = {
  "Institutional Setting": "Institutional",
  "Permanent Setting": "Permanent"
};
// Explicit cross-column color lookup for the left (Prior Living Situation)
// and right (Exit Outcome) stages, per explicit request that matching
// bucket names on the two sides share a color -- replaces the fully
// positional SERIES[ORDER.indexOf(name)] assignment sankeyGraph() used to
// give each column independently, which gave e.g. "Family or Friends" and
// "Temporary Housing" unrelated colors from their own column's position
// even once their definitions were realigned. Only names that are now
// identical, or identical after SANKEY_SHORT_LABELS' own display
// abbreviation, get a shared color: "Street" (exact match -- both sides
// are HUD code 116; the right side's own bucket was originally labeled
// "Homeless" and read a different color here until a follow-up explicit
// request relabeled it to "Street" specifically so it would match this
// left-side bucket, both by name and by color), "Emergency & Temporary"
// (exact match both sides), "Institutional Setting"/"Institutional" and
// "Permanent Setting"/"Permanent" (short-label pairs), and "Unknown"
// (exact match -- the left side's own catch-all bucket was originally
// labeled "Other" and shared a color with the right side's own, unrelated
// "Other" bucket (17/24, a real recorded answer) until a follow-up
// explicit request relabeled it "Unknown" and repointed its color to
// match the right side's own "Unknown" instead, since that's what it
// actually is: don't know/refused/data not collected/NULL, not a real
// "other" answer). "Friends & Family" (left-only) and "Other" (right-only
// now) get their own slots -- nothing on this page still needs two bucket
// names to deliberately NOT share a color. Project Type (column 1) is
// unaffected -- still purely positional via PROJECT_TYPE_ORDER, as before.
const SANKEY_SIDE_COLORS = {
  "Street": SERIES[0],
  "Emergency & Temporary": SERIES[1],
  "Friends & Family": SERIES[2],
  "Institutional Setting": SERIES[3],
  "Institutional": SERIES[3],
  "Permanent Setting": SERIES[4],
  "Permanent": SERIES[4],
  "Other": SERIES[5],
  "Unknown": SERIES[6]
};

/** Builds the {nodes, links} graph d3-sankey expects from one widget's
 * long-format link rows (stage, source, target, persons), prefixing every
 * node id by its own column -- 'situation'/'project'/'exit' both have an
 * "Other" category, and without the prefix d3-sankey's own nodeId lookup
 * would silently merge those two distinct categories into a single node
 * sitting between all three stages. */
function sankeyGraph(rows) {
  const situationRows = rows.filter((r) => r.stage === "situation");
  const exitRows = rows.filter((r) => r.stage === "exit");
  const nodeId = (column, name) => `${column}:${name}`;
  const livingNames = SANKEY_LIVING_SITUATION_ORDER.filter((n) => situationRows.some((r) => r.source === n));
  const projectNames = PROJECT_TYPE_ORDER.filter((n) => situationRows.some((r) => r.target === n));
  const exitNames = SANKEY_EXIT_ORDER.filter((n) => exitRows.some((r) => r.target === n));
  const nodes = [
    ...livingNames.map((name) => ({id: nodeId("situation", name), name, column: 0, color: SANKEY_SIDE_COLORS[name]})),
    ...projectNames.map((name) => ({id: nodeId("project", name), name, column: 1, color: SERIES[PROJECT_TYPE_ORDER.indexOf(name) % SERIES.length]})),
    ...exitNames.map((name) => ({id: nodeId("exit", name), name, column: 2, color: SANKEY_SIDE_COLORS[name]}))
  ];
  const links = [
    ...situationRows.map((r) => ({source: nodeId("situation", r.source), target: nodeId("project", r.target), value: r.persons})),
    ...exitRows.map((r) => ({source: nodeId("project", r.source), target: nodeId("exit", r.target), value: r.persons}))
  ];
  return {nodes, links};
}

// Below this width, the fixed left/right label margins (110px + 130px)
// leave too little room for the plot itself -- confirmed live at a 380px
// viewport, where node labels from the left and right columns overlapped
// into unreadable mush. Rather than shrinking the margins (which would
// just clip the labels instead), the chart keeps this minimum width and
// sits in a horizontally-scrollable wrapper below it -- same "keep the
// natural size, let the container scroll" fallback the sibling baltimore
// repo's own winter-shelter.js calendar heatmap uses for an identical
// can't-compress-further chart shape.
const SANKEY_MIN_WIDTH = 560;
// Project Type's own column is widened well past d3-sankey's own uniform
// 14px nodeWidth, per explicit request, so each project type's name can
// sit inside its own block instead of floating above it -- the column has
// at most 3 nodes (vs. up to 7 in the other two columns), so it's the one
// column with room to spare. Sized for the longest name ("Transitional
// Housing") at the inside-label font-size below; confirmed live via
// getBoundingClientRect() that the rendered text stays within the box at
// this width, not just eyeballed.
const PROJECT_NODE_WIDTH = 160;

function renderSankeyChart(rows) {
  if (!rows.length) return empty();
  const fmt = integer;
  const marginTop = 28, marginBottom = 10, marginLeft = 110, marginRight = 130, height = 440;
  const chart = resize((containerWidth) => {
    const width = Math.max(containerWidth, SANKEY_MIN_WIDTH);
    const {nodes, links} = sankeyGraph(rows);
    const layout = d3sankey()
      .nodeId((d) => d.id)
      .nodeSort(null)
      .linkSort(null)
      .nodeWidth(14)
      .nodePadding(10)
      .extent([[marginLeft, marginTop], [width - marginRight, height - marginBottom]])
      ({nodes: nodes.map((d) => ({...d})), links: links.map((d) => ({...d}))});
    // Re-center each Project Type node on its own column's existing
    // midpoint, but PROJECT_NODE_WIDTH wide instead of the layout's own
    // 14px -- mutating x0/x1 directly after layout (rather than passing a
    // per-column nodeWidth, which d3-sankey's generator doesn't support)
    // still keeps every link's own path correct, since sankeyLinkHorizontal
    // reads each link's source.x1/target.x0 live off these same node
    // objects when the paths are generated just below.
    for (const n of layout.nodes) {
      if (n.column !== 1) continue;
      const midX = (n.x0 + n.x1) / 2;
      n.x0 = midX - PROJECT_NODE_WIDTH / 2;
      n.x1 = midX + PROJECT_NODE_WIDTH / 2;
    }
    const linkPath = d3sankeyLinkHorizontal();
    const linkEls = layout.links.map((l) => svg`<path d=${linkPath(l)} fill="none" stroke=${l.source.color} stroke-opacity="0.35" stroke-width=${Math.max(1, l.width)}><title>${l.source.name} → ${l.target.name}: ${fmt(l.value)} people</title></path>`);
    const nodeEls = layout.nodes.map((n) => svg`<rect x=${n.x0} y=${n.y0} width=${n.x1 - n.x0} height=${Math.max(1, n.y1 - n.y0)} fill=${n.color} rx="2"><title>${n.name}: ${fmt(n.value)} people</title></rect>`);
    // Still-enrolled clients don't flow anywhere in the third stage (see
    // sql/homeless_sankey.sql's own header) -- rather than appear as a
    // destination node, their share of each Project Type node is capped
    // right there as a muted, non-flowing overlay, and both this split's
    // own numbers (not the node's combined total) are what the node's own
    // label shows (see labelEls below) -- computed once here, shared by
    // both. node.value (the node's own full height) already counts them,
    // by the same inflow-equals-real-exits-plus-still-enrolled
    // conservation sql/homeless_sankey.sql's own exit_links comment
    // documents, so the still-enrolled count is just node.value minus the
    // sum of that node's own outgoing link values -- no separate query or
    // row needed. The cap's own vertical position (not just its height)
    // matters too: d3-sankey stacks a node's outgoing links contiguously
    // from its own y0, so the real exits always occupy the TOP of the
    // node and the uncovered remainder -- found as the lowest edge among
    // those links, or the node's own y0 if it has no real exits at all --
    // is always at the BOTTOM, which is where this cap is drawn.
    const splitByNode = new Map(layout.nodes.filter((n) => n.column === 1).map((n) => {
      const outgoing = layout.links.filter((l) => l.source === n);
      const exited = outgoing.reduce((sum, l) => sum + l.value, 0);
      const flowedBottom = outgoing.length ? Math.max(...outgoing.map((l) => l.y0 + l.width / 2)) : n.y0;
      return [n, {stillEnrolled: n.value - exited, exited, flowedBottom}];
    }));
    const capEls = layout.nodes.filter((n) => n.column === 1).map((n) => {
      const {stillEnrolled, flowedBottom} = splitByNode.get(n);
      if (stillEnrolled <= 0 || flowedBottom >= n.y1) return null;
      return svg`<rect x=${n.x0} y=${flowedBottom} width=${n.x1 - n.x0} height=${Math.max(1, n.y1 - flowedBottom)} fill="black" fill-opacity="0.42" rx="2"><title>${n.name}: ${fmt(stillEnrolled)} still enrolled (hasn't exited yet)</title></rect>`;
    }).filter((el) => el != null);
    // Column 0 labels sit to the right of their node, column 2 to the
    // left, same inside/outside convention most Sankey examples use.
    // Column 1 (Project Type) instead gets its label centered INSIDE its
    // own now-wide block, in white for contrast against the node's own
    // fill color (all 3 Project Type colors are mid-to-dark tones in both
    // themes, confirmed live) -- except when a filter narrows a node's own
    // flow enough that its block is too short to hold a line of text
    // (under 18px tall), where the label falls back to the same
    // centered-above placement every node used before this change, rather
    // than letting the text overflow a tiny box.
    const labelEls = layout.nodes.map((n) => {
      const display = SANKEY_SHORT_LABELS[n.name] ?? n.name;
      // Project Type's own label shows the still-enrolled/exited split
      // (splitByNode, computed above) instead of node.value's own combined
      // total, per explicit request, so the two numbers printed are the
      // same two the node's own visual split (the muted cap vs. the
      // colored portion above it) already shows -- not a third, separate
      // figure a viewer would have to reconcile against what they're
      // looking at.
      if (n.column === 1 && n.y1 - n.y0 >= 40) {
        const {stillEnrolled, exited} = splitByNode.get(n);
        const midX = (n.x0 + n.x1) / 2, midY = (n.y0 + n.y1) / 2;
        return svg`<g>
          <text x=${midX} y=${midY - 10} text-anchor="middle" font-size="11" font-weight="600" fill="#fff">${display}</text>
          <text x=${midX} y=${midY + 4} text-anchor="middle" font-size="10" fill="#fff" fill-opacity="0.9">${fmt(stillEnrolled)} still enrolled</text>
          <text x=${midX} y=${midY + 16} text-anchor="middle" font-size="10" fill="#fff" fill-opacity="0.9">${fmt(exited)} exited</text>
        </g>`;
      }
      if (n.column === 1 && n.y1 - n.y0 >= 18) return svg`<text x=${(n.x0 + n.x1) / 2} y=${(n.y0 + n.y1) / 2} dy="0.32em" text-anchor="middle" font-size="12" font-weight="600" fill="#fff">${display}</text>`;
      if (n.column === 0) return svg`<text x=${n.x1 + 6} y=${(n.y0 + n.y1) / 2} dy="0.32em" font-size="12" fill="currentColor">${display}</text>`;
      if (n.column === 2) return svg`<text x=${n.x0 - 6} y=${(n.y0 + n.y1) / 2} dy="0.32em" text-anchor="end" font-size="12" fill="currentColor">${display}</text>`;
      // Reached only by a column 1 node too short (< 18px) even for its
      // single-line label above -- no room for either number, so just the
      // name (hover the node or its cap for the exact split).
      return svg`<text x=${(n.x0 + n.x1) / 2} y=${n.y0 - 6} text-anchor="middle" font-size="12" fill="currentColor">${display}</text>`;
    });
    return svg`<svg viewBox=${`0 0 ${width} ${height}`} width=${width} height=${height} role="img" aria-label="Prior living situation flowing into project type, flowing into exit outcome">
      ${linkEls}
      ${nodeEls}
      ${capEls}
      ${labelEls}
    </svg>`;
  });
  return html`<div class="hl-chart-wrap"><div class="hl-sankey-scroll">${chart}</div></div>`;
}

// Demographics tab -- Priority Populations table, Race/Ethnicity/Age pies
// (sorted horizontal bars, dashboard.js's own renderPie convention: lengths
// compare more accurately than angles) and their own quarter-... er,
// fiscal-year-over-fiscal-year QoQ-shaped tables, all from sql/homeless_race.sql/
// homeless_ethnicity.sql/homeless_age.sql/homeless_priority_households.sql's
// own long-format (period, label, value) rows -- one query per dimension
// serves both its pie (Current FY rows only) and its table (both periods),
// unlike bridge/dashboard.yml's own two-separate-queries-per-dimension shape.
// Per explicit request, this is a raw count of PEOPLE matching each
// characteristic, not households where any member matches (the file's own
// "priority_households" query key/sql filename stayed as-is -- an internal
// identifier, not shown to a visitor -- only the display name and labels
// changed); see sql/homeless_priority_households.sql's own header for why.
const PRIORITY_POPULATIONS_ORDER = ["Age 55+", "Disabled", "Persons with Serious Mental Illness", "Persons with Co-occurring Disorders", "Chronically Homeless", "Veterans", "DV Survivors", "Youth (18 - 24)", "Parenting Youth"];
const RACE_ORDER = ["AI/AN or Indigenous", "Asian", "Black/African-American", "MENA", "NH/Pacific Islander", "White", "Multiple Races"];
// Fixed per-category color map for the Race donut, per explicit request to
// use the same blue/orange/green this page's own Project Type filter uses
// (colorScale()'s SERIES[0]/[1]/[2] for Street Outreach/Emergency Shelter/
// Transitional Housing) -- a deliberate reversal of the whole sequence of
// changes this map went through earlier (moving Black/African-American/
// White off blue/orange to avoid exactly this overlap, then reshuffling
// within a separate sub-palette over a reported clash, then reverting to
// the plain default entirely; see CLAUDE.md for that full back-and-forth).
// Ethnicity is untouched -- it's back on its own default positional
// SERIES[i] assignment since the last revert, which already puts Hispanic/
// Non-Hispanic on this same blue/orange, so no separate change was needed
// there to match this request.
//
// Restores this map to its very first shape (confirmed against CLAUDE.md's
// own record of it): Black/African-American and White get blue/orange,
// and the remaining 5 categories keep SERIES' own order from index 2
// onward (AI/AN or Indigenous lands on SERIES[2], the palette's own green
// -- fulfilling "blue/orange/green" together with the two big ones --
// with MENA/NH-Pacific Islander/Multiple Races/Asian filling SERIES[3..6]).
// Still a fixed, per-category mapping, not reassigned by each view's own
// current ranking -- color keeps following the entity, not its size.
const RACE_COLORS = {
  "Black/African-American": SERIES[0],
  "White": SERIES[1],
  "AI/AN or Indigenous": SERIES[2],
  "MENA": SERIES[3],
  "NH/Pacific Islander": SERIES[4],
  "Multiple Races": SERIES[5],
  "Asian": SERIES[6]
};
// Race's own donut folds any category under this share of the chart's own
// total into a single "Other" slice, per explicit request -- the QoQ table
// beside it (DEMOGRAPHICS_CARDS' own "race-qoq" card) keeps the full
// per-category breakdown untouched, since nothing is actually dropped,
// just regrouped for the chart. Not applied to the Ethnicity donut (only
// 2 categories, never small enough to need it) -- renderDonut()'s own
// otherThreshold parameter is generic should a future donut need the same
// treatment, but DONUT_OTHER_COLOR below is the one shared "Other" swatch.
const RACE_DONUT_OTHER_THRESHOLD = 0.03;
// Fixed neutral swatch for any renderDonut() caller's folded "Other" slice
// -- deliberately NOT one of the 8 categorical SERIES hues (per the
// dataviz skill's own "a 9th series is never a generated hue" rule), since
// this slice isn't a single real entity the way every other wedge is;
// var(--hl-muted) is already theme-aware (this page's own muted-text
// token) and reads as "miscellaneous" rather than competing with the real
// categories' own vivid colors.
const DONUT_OTHER_COLOR = "var(--hl-muted)";
const ETHNICITY_ORDER = ["Hispanic", "Non-Hispanic"];
// Unlike Race/Ethnicity, every person lands in one of these 3 buckets --
// "Other" is a deliberate catch-all for every SexAtBirth response besides
// Male/Female (don't know, refused, data not collected, and a missing
// response alike), per explicit request, rather than excluding those
// responses the way Race/Ethnicity exclude their own non-responses. See
// sql/homeless_gender.sql's own header for the full rationale.
const GENDER_ORDER = ["Male", "Female", "Other"];
const AGE_ORDER = ["<1", "1 to 2", "3 to 5", "6 to 17", "17 year-olds who turned 18", "18 to 21", "22 to 24", "25 to 34", "35 to 44", "45 to 54", "55 to 64", "65 and Older"];

/** Race and Ethnicity render as donuts, per explicit request -- same
 * hand-built-with-d3-shape technique the sibling hmisguru/baltimore repo's
 * own bridge.js uses for these same two widgets (the pinned
 * @observablehq/plot version has no arc/pie mark): wedges via d3-shape's
 * pie()/arc() generators, emitted as raw SVG through htl's svg tag. No
 * in-wedge labels (a contrast check against each series color isn't worth
 * it at up to 7 Race slices) -- a center-hole total, a <title>-per-wedge
 * native tooltip, and a legend list (swatch + label + value + percent)
 * carry the same information instead. Filters to Current FY rows first --
 * this dashboard's pies/donuts are always a current-year snapshot, with the
 * QoQ table beside them carrying the previous-year comparison.
 *
 * otherThreshold (optional, a share of the chart's own total, e.g. 0.03):
 * when given, any category below it is folded into a single "Other" slice
 * -- computed fresh from whichever rows the page's own filters leave, so a
 * category that crosses the threshold under one filter selection but not
 * another is folded or kept accordingly, not a fixed list. Order-based
 * color assignment (colorMap or the default positional SERIES[i]) is
 * still computed from the real per-category rows alone, before folding,
 * so a kept category's own color never shifts depending on what else
 * happened to fall under the threshold that same render. */
function renderDonut(rows, labelField, valueField, order, colorMap, otherThreshold) {
  const current = rows.filter((r) => r.period === "Current FY");
  if (!current.length) return empty();
  const fmt = integer;
  const pct = d3format(".0%");
  const base = order
    ? order.filter((o) => current.some((r) => r[labelField] === o)).map((o) => current.find((r) => r[labelField] === o))
    : [...current].sort((a, b) => b[valueField] - a[valueField]);
  const total = base.reduce((s, d) => s + (d[valueField] ?? 0), 0);
  // A category's color comes from colorMap when given (a fixed per-entity
  // assignment, e.g. RACE_COLORS), falling back to the default positional
  // SERIES[i] assignment every other chart on this page uses -- Ethnicity's
  // own call passes no colorMap, so it uses this default; see CLAUDE.md and
  // the comment above RACE_ORDER for the back-and-forth that landed Race on
  // its own current fixed map instead.
  const baseColors = base.map((d, i) => colorMap?.[d[labelField]] ?? SERIES[i % SERIES.length]);
  let sorted = base, colors = baseColors;
  if (otherThreshold) {
    const keptIdx = base.map((d, i) => i).filter((i) => (base[i][valueField] ?? 0) / total >= otherThreshold);
    const foldedTotal = base.reduce((s, d, i) => keptIdx.includes(i) ? s : s + (d[valueField] ?? 0), 0);
    if (foldedTotal > 0) {
      sorted = [...keptIdx.map((i) => base[i]), {[labelField]: "Other", [valueField]: foldedTotal}];
      colors = [...keptIdx.map((i) => baseColors[i]), DONUT_OTHER_COLOR];
    }
  }

  return resize((width) => {
    const size = Math.min(width, 280);
    const radius = size / 2 - 2;
    const inner = radius * 0.62;
    const arcs = d3pie().value((d) => d[valueField]).sort(null)(sorted);
    const arcGen = d3arc().innerRadius(inner).outerRadius(radius);
    const wedges = arcs.map((a, i) => svg`<path d=${arcGen(a)} fill=${colors[i]} stroke="var(--hl-surface)" stroke-width="2"><title>${sorted[i][labelField]}: ${fmt(sorted[i][valueField])} (${pct(sorted[i][valueField] / total)})</title></path>`);
    const chart = svg`<svg viewBox=${`0 0 ${size} ${size}`} width=${size} height=${size} role="img" aria-label=${`${sorted.map((d) => `${d[labelField]} ${pct(d[valueField] / total)}`).join(", ")}`}>
      <g transform=${`translate(${size / 2},${size / 2})`}>${wedges}</g>
      <text x=${size / 2} y=${size / 2 - 6} text-anchor="middle" font-size="22" font-weight="700" fill="currentColor">${fmt(total)}</text>
      <text x=${size / 2} y=${size / 2 + 14} text-anchor="middle" font-size="12" fill="var(--hl-muted)">total</text>
    </svg>`;
    const legend = html`<ul class="hl-donut-legend">${sorted.map((d, i) => html`<li><span class="hl-donut-swatch" style=${`background:${colors[i]}`}></span>${d[labelField]} — ${fmt(d[valueField])} (${pct(d[valueField] / total)})</li>`)}</ul>`;
    return html`<div class="hl-donut">${chart}${legend}</div>`;
  });
}

// Age (Demographics tab) renders as a stacked histogram, per explicit
// request, same shape as the sibling hmisguru/baltimore repo's own
// bridge.js AGE_HISTOGRAM_WIDGET_NAME/renderAgeHistogram(): x = age
// bracket, y = people served, color stacked within each bar.
//
// Per a later explicit request, the color/stacking dimension switched
// from the standard household_type convention (Adults Only/Families with
// Children/Unaccompanied Minors) to the Single Adults/Families
// convention sql/homeless_single_family.sql established elsewhere on
// this dashboard -- see sql/homeless_age_single_family.sql's own header
// for the full rationale, including why a person who fits neither
// (an unaccompanied minor, roughly) is simply dropped rather than kept
// as a third group, per explicit instruction ("We can continue to drop
// unaccompanied minors who don't fit the new convention given it's such
// a small population"). That new query already emits both groups in one
// result (unlike the old household_type convention, which needed three
// separate per-household-type slices of sql/homeless_age.sql's own
// output pulled directly out of doc.results), and ignores the
// (now UI-hidden) Household Type filter entirely, so a plain
// widgetRows() call is enough -- no special-casing ahead of the normal
// render() dispatch needed any more.
const AGE_FAMILY_GROUPS = ["Single Adults", "Families"];
// Display-only short forms for the x axis alone, never touching
// sql/homeless_age_single_family.sql -- same population-pyramid-style
// abbreviations the baltimore repo's own AGE_SHORT_LABELS uses for this
// identical bucket set.
// The hover tip still shows each segment's full original age-bracket name
// via an explicit Age channel.
const AGE_SHORT_LABELS = {
  "<1": "<1", "1 to 2": "1–2", "3 to 5": "3–5", "6 to 17": "6–17",
  "17 year-olds who turned 18": "17→18", "18 to 21": "18–21", "22 to 24": "22–24",
  "25 to 34": "25–34", "35 to 44": "35–44", "45 to 54": "45–54",
  "55 to 64": "55–64", "65 and Older": "65+"
};

function renderAgeHistogram(doc, filterValues) {
  const data = widgetRows(doc, "age_single_family", filterValues).filter((r) => r.period === "Current FY");
  if (!data.length) return empty();
  const ageOrder = AGE_ORDER.filter((a) => data.some((d) => d.age_bucket === a));
  const fmt = integer;
  const chart = resize((width) => Plot.plot({
    width,
    height: 360,
    marginLeft: 56,
    // tickRotate + marginBottom: same -35deg/48px fix as this file's other
    // long-label charts (renderTrendChart) --
    // AGE_SHORT_LABELS' already-compact forms still don't fit horizontally
    // across 12 categories at a narrow width.
    marginBottom: 48,
    x: {domain: ageOrder, label: "Age", tickFormat: (d) => AGE_SHORT_LABELS[d] ?? d, tickRotate: -35, padding: 0.3},
    y: {grid: true, label: "People served", tickFormat: fmt},
    color: colorScale(AGE_FAMILY_GROUPS),
    marks: [
      Plot.barY(data, Plot.stackY({
        x: "age_bucket",
        y: "persons",
        fill: "family_group",
        order: AGE_FAMILY_GROUPS,
        channels: {Age: "age_bucket", Group: "family_group"},
        tip: {format: {x: false, fill: false, Age: true, Group: true, y: fmt}}
      })),
      Plot.ruleY([0])
    ]
  }));
  return html`<div>
    <p class="hl-chart-note">Grouped by Single Adults/Families (same definitions as the tiles of those names on the Overview tab), not the Household Type filter -- a person who fits neither, such as an unaccompanied minor, isn't shown here.</p>
    ${chart}
  </div>`;
}

/** A current-vs-previous-FY table over every category of one demographic
 * dimension -- same shape as bridge/dashboard.yml's own QoQ tables
 * (Indicator / Current / Previous / Change), just fiscal-year-over-fiscal-
 * year instead of quarter-over-quarter, computed here from the long-format
 * (period, label, value) rows rather than pivoted in SQL. */
function renderQoqTable(rows, labelField, valueField, order, indicatorHeader = "Indicator") {
  const byLabel = new Map();
  for (const r of rows) {
    const entry = byLabel.get(r[labelField]) ?? {};
    entry[r.period] = r[valueField];
    byLabel.set(r[labelField], entry);
  }
  const labels = order ? order.filter((o) => byLabel.has(o)) : [...byLabel.keys()].sort((a, b) => (byLabel.get(b)["Current FY"] ?? 0) - (byLabel.get(a)["Current FY"] ?? 0));
  if (!labels.length) return empty();
  const fmt = integer;
  const pct = d3format("+.1%");
  return html`<div class="hl-table-wrap"><table class="hl-table">
    <thead><tr><th scope="col">${indicatorHeader}</th><th scope="col" style="text-align:right">Recent FY</th><th scope="col" style="text-align:right">Previous FY</th><th scope="col" style="text-align:right">Change</th></tr></thead>
    <tbody>${labels.map((label) => {
      const cur = byLabel.get(label)["Current FY"];
      const prev = byLabel.get(label)["Previous FY"];
      const change = cur != null && prev ? (cur - prev) / prev : null;
      return html`<tr>
        <td>${label}</td>
        <td style="text-align:right">${cur != null ? fmt(cur) : "—"}</td>
        <td style="text-align:right">${prev != null ? fmt(prev) : "—"}</td>
        <td style="text-align:right">${change != null ? pct(change) : "—"}</td>
      </tr>`;
    })}</tbody>
  </table></div>`;
}

const DEMOGRAPHICS_CARDS = [
  {
    id: "priority-households",
    name: "Priority Populations",
    type: "table",
    render: (doc, fv) => renderQoqTable(widgetRows(doc, "priority_households", fv), "indicator", "persons", PRIORITY_POPULATIONS_ORDER, ""),
    description: "9 person-level flags, recent fiscal year vs. the previous one: a person counts under Age 55+ if they are 55 or older as of the fiscal year's own end date (the only row here aged that way -- every other row below uses the person's own enrollment date instead, except Youth (18 - 24) below, which has its own different reference date too), Disabled if their own most recent DisablingCondition on file is Yes, Persons with Serious Mental Illness if their own most recent response on file for a Mental Health Disorder is Yes (not necessarily also counted as Disabled, since Disabled reads a different field on file), Persons with Co-occurring Disorders if their own most recent responses say Yes for both a Mental Health Disorder and a Substance Use Disorder (likewise not necessarily also counted as Disabled), Chronically Homeless if they are an adult whose own most recent DisablingCondition on file is Yes -- the same field Disabled uses, so everyone counted here is also counted as Disabled -- and who is either continuously homeless 12 or more months in their current episode or has had 4 or more separate homeless episodes in the past 3 years cumulatively totaling 12 or more months, Veterans if they are a veteran, DV Survivors if their own most recent domestic violence screening on file says they are a survivor (whether or not they're currently fleeing), Youth (18 - 24) if they are their own household's head of household and are 18 to 24 as of their own most recent exit date, or, if still active, the fiscal year's own end date (a different reference date from every other row here, which age as of the person's own enrollment date), and Parenting Youth if they are their own household's head of household, under 25 as of their own enrollment date, and either pregnant or have a child enrolled with them. Per explicit request, this counts people, not households -- two veterans (or two DV survivors) sharing a household each count individually here, where an earlier household-level version would have counted that household once. A person can count under more than one row, so the 9 figures don't sum to People Served."
  },
  {
    id: "race-pie",
    name: "Race of People Served — Recent Fiscal Year",
    type: "chart",
    span: 6,
    render: (doc, fv) => renderDonut(widgetRows(doc, "race", fv), "race", "persons", RACE_ORDER, RACE_COLORS, RACE_DONUT_OTHER_THRESHOLD),
    description: "Each person's race, from HUD's current (2024+) data standards, which collect race as several yes/no checkboxes rather than one pick. Someone who checked more than one of the 6 race boxes shown here (not counting Hispanic/Latino(a), which this dashboard keeps as its own Ethnicity chart below) is counted once under Multiple Races instead of under each box separately, so this chart's own total can be a little lower than People Served — it excludes anyone who left every race box blank or answered don't know/refused/data not collected. Any category under 3% of this total is folded into a single \"Other\" slice here so the donut stays readable; the table below keeps every category broken out individually."
  },
  {
    id: "race-qoq",
    name: "Race of People Served",
    type: "table",
    span: 6,
    render: (doc, fv) => renderQoqTable(widgetRows(doc, "race", fv), "race", "persons", RACE_ORDER, ""),
    description: "The same Race breakdown as the pie above, recent fiscal year vs. the previous one."
  },
  {
    id: "ethnicity-pie",
    name: "Ethnicity of People Served — Recent Fiscal Year",
    type: "chart",
    span: 6,
    render: (doc, fv) => renderDonut(widgetRows(doc, "ethnicity", fv), "ethnicity", "persons", ETHNICITY_ORDER),
    description: "Hispanic/Latino(a) vs. not, from the same HUD checkbox Race above excludes so the two charts stay independent of each other. Excludes anyone who left this response blank or answered don't know/refused/data not collected."
  },
  {
    id: "ethnicity-qoq",
    name: "Ethnicity of People Served",
    type: "table",
    span: 6,
    render: (doc, fv) => renderQoqTable(widgetRows(doc, "ethnicity", fv), "ethnicity", "persons", ETHNICITY_ORDER, ""),
    description: "The same Ethnicity breakdown as the pie above, recent fiscal year vs. the previous one."
  },
  {
    id: "gender-pie",
    name: "Gender of People Served — Recent Fiscal Year",
    type: "chart",
    span: 6,
    render: (doc, fv) => renderDonut(widgetRows(doc, "gender", fv), "gender", "persons", GENDER_ORDER),
    description: "Each person's sex at birth, from HUD's current (2024+) data standards: Male, Female, or Other -- a catch-all for every other response (client doesn't know, refused, data not collected, or a missing response), per explicit request. Unlike the Race and Ethnicity charts above, no one is excluded here, so this chart's own total matches this period's full Persons Active count exactly."
  },
  {
    id: "gender-qoq",
    name: "Gender of People Served",
    type: "table",
    span: 6,
    render: (doc, fv) => renderQoqTable(widgetRows(doc, "gender", fv), "gender", "persons", GENDER_ORDER, ""),
    description: "The same Gender breakdown as the donut above, recent fiscal year vs. the previous one."
  },
  {
    id: "age-pie",
    name: "Age of People Served — Recent Fiscal Year",
    type: "chart",
    render: (doc, fv) => renderAgeHistogram(doc, fv),
    description: "Age as of the fiscal year's own start and end dates (not a single point-in-time snapshot), bucketed the same way bridge/dashboard.yml's own Age widget is, including the \"17 year-olds who turned 18\" transition bucket for anyone who had a birthday into adulthood during the year. Shown as a stacked histogram, color = Single Adults vs. Families -- the same split as the Overview tab's own Single Adults/Families tiles, per explicit request, rather than the Adults Only/Families with Children/Unaccompanied Minors convention this dashboard otherwise uses. A family's own children and other non-head-of-household members are grouped under Families along with its head of household, same as the old convention's own \"Families with Children\" bucket included them. A person who fits neither group -- an unaccompanied minor living alone, or a household whose own head of household is a minor -- isn't shown in this chart at all, since that population is small; every other Demographics widget on this tab still uses the standard Household Type convention and isn't affected."
  },
  {
    id: "age-qoq",
    name: "Age of People Served",
    type: "table",
    render: (doc, fv) => renderQoqTable(widgetRows(doc, "age", fv), "age_bucket", "persons", AGE_ORDER, ""),
    description: "The same Age breakdown as the pie above, recent fiscal year vs. the previous one."
  }
];

/** "Projects" tab -- one bubble per Emergency Shelter or Transitional
 * Housing project (sql/homeless_project_bubbles.sql), per explicit
 * request: x = average length of stay (days), y = % of exits to
 * permanent housing, size (area, via Plot's own default sqrt radius
 * scale) = current bed count, color = project type -- the same
 * `colorScale()`/`PROJECT_TYPE_ORDER` fixed-color lookup every other
 * chart on this tab uses, so Emergency Shelter/Transitional Housing
 * read in the identical orange/green here as everywhere else. Ignores
 * both of this page's own filters entirely (see the SQL file's own
 * header) -- `renderProjects()` below always reads the "All Project
 * Types|All Household Types" combo's own precomputed rows, regardless
 * of the page's current filter selections, same reasoning the Age
 * histogram already documents for ignoring Household Type.
 *
 * No `r` scale range is set explicitly, so a project with zero current
 * beds (a real state confirmed live, not an error -- see the SQL
 * file's own header) gets no artificially inflated minimum size.
 * Correction, found live while building the utilization ring below via
 * a Playwright probe against this exact pinned Plot version: a zero-`r`
 * row isn't rendered as a true zero-radius (and so invisible-but-
 * present) `<circle>` as this comment previously claimed -- Plot's dot
 * mark silently drops the row from the DOM entirely. The two zero-bed
 * projects are therefore altogether absent from this chart, not merely
 * invisible at that position; `utilization_rate` is NULL for exactly
 * these same two rows, so the ring code below already has nothing to
 * draw for them either way. `title` is a
 * top-level channel (not nested in `tip`), the same "a title channel
 * becomes the ENTIRE tooltip content on a plain, non-composite mark"
 * pattern this file's own earlier box-and-whisker chart used (see
 * CLAUDE.md), so no `channels`/`format` juggling is needed here either.
 * The tooltip includes each project's own `exited_clients` count
 * alongside its stats, since several projects have very few completed
 * exits this FY (confirmed live, as low as 1) -- their own % of exits
 * to permanent housing is then just 0% or 100%, a real small-sample
 * artifact worth surfacing on hover, not a data error.
 *
 * Also on the tooltip, per explicit follow-up request: `unit_count`
 * (the project's own plain unit inventory, distinct from `bed_count`
 * and from the hybrid `capacity_count` sql/homeless_project_bubbles.sql
 * actually divides by for `utilization_rate` -- shown here purely as
 * context, not as the utilization math itself), and
 * `avg_households_per_night`/`avg_people_per_night` (real averages,
 * not estimates -- the SQL file's own `utilization` CTE computes both
 * from the same underlying nightly rows via an `is_hoh` flag, so a
 * family project's household count and person count can differ
 * meaningfully on the same tooltip). */
// Utilization progress-arc ring, per explicit follow-up request --
// counterclockwise, drawn as a second, independent SVG layer on top of
// Plot's own dot mark rather than through Plot itself (the pinned
// @observablehq/plot version has no ring/arc mark -- the same "Plot
// can't draw this layout" situation renderDonut()/renderTreemap()
// above are already in). x/y use the exact same explicit domain
// handed to Plot below (so the dots themselves never move), replicated
// here as a plain linear scale -- confirmed live via a throwaway
// Playwright probe against this exact pinned Plot version (0.6.19)
// that its dot mark (a) silently drops any row whose r channel is
// <= 0 entirely, so a zero-bed project's own per_project row never
// gets a rendered <circle> at all (nothing to ring around anyway --
// the same rows whose own utilization_rate is NULL), and (b) renders
// its surviving circles sorted by DESCENDING r for z-order, not in
// `rows`' own array order -- so neither "same index as rows" nor
// "same order Plot drew them in" can be assumed. The dot's own radius
// is still read back from its real rendered <circle> (matched by
// nearest x/y, within a sub-pixel epsilon) rather than re-deriving
// Plot's own default sqrt-radius-range formula by hand, since that
// formula is undocumented and specific to this pinned version.
//
// Counterclockwise from the top: a bare `rotate(-90)` on the arc
// circle would sweep clockwise (SVG's own circle parametrization
// direction, unchanged by rotation), so `scale(-1,1)` mirrors it to
// counterclockwise while leaving the top start point (local x=0)
// exactly where it was -- worked out by hand before writing this
// (see CLAUDE.md for the derivation), not guessed and eyeballed.
//
// Track/arc/overflow-dot are all at reduced opacity, per explicit
// follow-up request, so overlapping rings blend rather than stack into
// a solid mass where bubbles cluster closely -- the gap ring (surface
// color, separating the dot's own stroke from the track) stays fully
// opaque, since it's a structural spacer, not a data-carrying mark.
function drawUtilizationRings(plot, rows, {marginLeft, marginTop, marginRight, width, plotHeight, xDomain}) {
  const svgEl = plot.tagName?.toLowerCase() === "svg" ? plot : plot.querySelector(":scope > svg");
  const dotGroup = svgEl?.querySelector('g[aria-label="dot"]');
  const dotCircles = dotGroup ? Array.from(dotGroup.querySelectorAll("circle")) : [];
  if (!svgEl || !dotCircles.length) return;

  const plotWidth = width - marginLeft - marginRight;
  const [xMin, xMax] = xDomain;
  const xSpan = xMax - xMin || 1;
  const scaleX = (v) => marginLeft + ((v - xMin) / xSpan) * plotWidth;
  const scaleY = (v) => marginTop + (1 - v) * plotHeight;

  const NS = "http://www.w3.org/2000/svg";
  const el = (tag, attrs) => {
    const n = document.createElementNS(NS, tag);
    for (const k in attrs) n.setAttribute(k, attrs[k]);
    return n;
  };
  const ringLayer = el("g", {"aria-hidden": "true", "pointer-events": "none"});

  for (const d of rows) {
    if (d.utilization_rate == null) continue;
    const cx = scaleX(d.avg_length_of_stay_days);
    const cy = scaleY(d.pct_exits_to_ph);
    let nearest = null, bestDist = 0.5;
    for (const c of dotCircles) {
      const dist = Math.hypot(+c.getAttribute("cx") - cx, +c.getAttribute("cy") - cy);
      if (dist < bestDist) { bestDist = dist; nearest = c; }
    }
    if (!nearest) continue;
    const r = +nearest.getAttribute("r");
    const gapR = r + 2, ringR = r + 5;

    ringLayer.appendChild(el("circle", {cx, cy, r: gapR, fill: "none", stroke: "var(--hl-surface)", "stroke-width": 2}));
    ringLayer.appendChild(el("circle", {cx, cy, r: ringR, fill: "none", stroke: "var(--hl-border)", "stroke-width": 2.5, "stroke-opacity": 0.55}));

    const frac = Math.min(d.utilization_rate, 1);
    const circumference = 2 * Math.PI * ringR;
    const arcLen = circumference * frac;
    const arc = el("circle", {
      cx: 0, cy: 0, r: ringR, fill: "none", stroke: "var(--hl-accent)", "stroke-width": 2.5, "stroke-opacity": 0.75,
      "stroke-dasharray": `${arcLen.toFixed(2)} ${(circumference - arcLen).toFixed(2)}`,
      "stroke-linecap": "butt"
    });
    const g = el("g", {transform: `translate(${cx},${cy}) scale(-1,1) rotate(-90)`});
    g.appendChild(arc);
    ringLayer.appendChild(g);

    if (d.utilization_rate > 1) {
      // the arc can't exceed a full circle, so an over-100% project
      // gets a small dot at the top (its own start point) instead
      ringLayer.appendChild(el("circle", {cx, cy: cy - ringR, r: 2.2, fill: "var(--hl-accent)", "fill-opacity": 0.75}));
    }
  }
  // Inserted before Plot's own tip group, not appended at the end --
  // SVG paints later siblings over earlier ones regardless of visual
  // layering intent, so appending here (found live, per explicit bug
  // report) drew the ring on top of the hover tooltip Plot's `tip:
  // true` option already creates. Plot's `g[aria-label="tip"]` exists
  // in the DOM from the initial render (empty until a hover populates
  // it), so this insertion point is stable before any hover ever
  // happens, not dependent on hover timing.
  const tipGroup = svgEl.querySelector('g[aria-label="tip"]');
  if (tipGroup) svgEl.insertBefore(ringLayer, tipGroup);
  else svgEl.appendChild(ringLayer);
}

function renderProjectBubbles(rows) {
  if (!rows.length) return empty();
  const fmtDays = integer;
  const pct = d3format(".0%");
  const oneDecimal = d3format(".1f");
  const types = PROJECT_TYPE_ORDER.filter((t) => rows.some((r) => r.project_type === t));
  // Explicit x domain, equal to the data's own exact extent -- the same
  // value Plot would auto-infer anyway for an unset domain, just made
  // explicit so drawUtilizationRings() above can replicate Plot's own
  // linear scale exactly, with zero change to where the dots themselves
  // land (confirmed live against the pre-ring chart's own screenshots).
  const xValues = rows.map((r) => r.avg_length_of_stay_days);
  const xDomain = [Math.min(...xValues), Math.max(...xValues)];
  const marginLeft = 56, marginTop = 20, marginRight = 20, marginBottom = 48, height = 420;
  const plotHeight = height - marginTop - marginBottom;
  const chart = resize((width) => {
    const plot = Plot.plot({
      width,
      height,
      marginLeft,
      marginTop,
      marginRight,
      marginBottom,
      grid: true,
      x: {label: "Average length of stay (days)", domain: xDomain, tickFormat: fmtDays},
      y: {label: "% of exits to permanent housing", domain: [0, 1], tickFormat: pct},
      color: colorScale(types, PROJECT_TYPE_ORDER),
      marks: [
        Plot.ruleY([0]),
        Plot.dot(rows, {
          x: "avg_length_of_stay_days",
          y: "pct_exits_to_ph",
          r: "bed_count",
          fill: "project_type",
          stroke: "project_type",
          fillOpacity: 0.55,
          strokeWidth: 1.5,
          title: (d) => `Project ID: ${d.project_id}\n${d.project_type}\nAverage length of stay: ${fmtDays(Math.round(d.avg_length_of_stay_days))} days\n% of exits to permanent housing: ${pct(d.pct_exits_to_ph)}\nBeds: ${fmtDays(d.bed_count)}\nUnits: ${fmtDays(d.unit_count)}\nExited clients this FY: ${fmtDays(d.exited_clients)}\nAvg. households in residence per night: ${oneDecimal(d.avg_households_per_night)}\nAvg. people in residence per night: ${oneDecimal(d.avg_people_per_night)}\nUtilization: ${d.utilization_rate == null ? "n/a (no current beds)" : pct(d.utilization_rate)}`,
          tip: true
        })
      ]
    });
    drawUtilizationRings(plot, rows, {marginLeft, marginTop, marginRight, width, plotHeight, xDomain});
    return plot;
  });
  return html`<div class="hl-chart-wrap">
    <p class="hl-chart-note">Each circle is one project; circle area is its own current bed count, and the ring around it fills counterclockwise from the top with this fiscal year's bed-night utilization (bed nights provided &divide; bed nights available). A project at or past full capacity rings all the way around, with a small dot marking it's over 100%. Hover a circle for its exact figures, including how many people it exited this fiscal year -- a project with only a handful of completed exits can show a % of exits to permanent housing at or near 0% or 100% from a small sample alone, not a data error. Two projects (one Emergency Shelter, one Transitional Housing) have no current beds and so no ring -- they still show their own position from earlier activity this fiscal year.</p>
    ${chart}
  </div>`;
}

// Second bubble chart, per explicit request: same three encodings as
// renderProjectBubbles() above (x = average length of stay, y = % of
// exits to permanent housing, size = bed count, color = project type),
// but one bubble per (Project Type, Household Type) combination instead
// of one per individual project -- no utilization ring or unit/occupancy
// tooltip fields, since those were later embellishments specific to the
// per-project chart, not requested here. sql/homeless_project_type_bubbles.sql's
// own header documents the full design, including the key new decision
// this chart needed: bed/unit counts come from each Inventory record's
// own `HouseholdType` field (what population that bed inventory is
// designated to serve) rather than an apportioned share of a project's
// total beds, since Inventory has no record of which clients occupied
// which specific beds. Confirmed live this produces exactly 3 bubbles
// for Emergency Shelter and 2 for Transitional Housing, per the request's
// own expectation -- no Transitional Housing project in this CoC has any
// bed inventory designated for Unaccompanied Minors.
//
// `r: {range: [6, maxR]}` is set explicitly (unlike renderProjectBubbles()
// above, which lets Plot auto-infer its own r range) so this chart's own
// household-type text labels can be positioned a fixed distance above
// every bubble with no overlap, at any bubble size -- with only 5 data
// points here (vs. ~30 on the per-project chart), direct labels are
// worth the fixed space they take, rather than requiring a hover to see
// which household type a bubble is.
function renderProjectTypeBubbles(rows) {
  if (!rows.length) return empty();
  const fmtDays = integer;
  const pct = d3format(".0%");
  const types = PROJECT_TYPE_ORDER.filter((t) => rows.some((r) => r.project_type === t));
  const xValues = rows.map((r) => r.avg_length_of_stay_days).filter((v) => v != null);
  const xDomain = [Math.min(...xValues), Math.max(...xValues)];
  const maxR = 34;
  // `textAnchor` isn't a channelizable Plot.text option in the pinned
  // Plot version here -- confirmed live, neither a function nor a
  // precomputed field name varied it per point; every label rendered
  // "middle"-anchored regardless, which let the chart's own longest-stay
  // label (Transitional Housing's "Families with Children," right at the
  // x domain's own max) clip off the right edge of the SVG. The fix is
  // three separate Plot.text() calls below, one per anchor value, each
  // passing that anchor as a genuine mark-level constant -- the only form
  // of this option Plot actually respects.
  const anchorFor = (r) => {
    const frac = (r.avg_length_of_stay_days - xDomain[0]) / (xDomain[1] - xDomain[0]);
    return frac > 0.85 ? "end" : frac < 0.15 ? "start" : "middle";
  };
  const labelGroups = ["start", "middle", "end"].map((anchor) => ({
    anchor,
    rows: rows.filter((r) => anchorFor(r) === anchor)
  })).filter((g) => g.rows.length);
  const chart = resize((width) => Plot.plot({
    width,
    height: 380,
    marginLeft: 56,
    marginTop: 30,
    marginRight: 20,
    marginBottom: 48,
    grid: true,
    x: {label: "Average length of stay (days)", domain: xDomain, tickFormat: fmtDays},
    y: {label: "% of exits to permanent housing", domain: [0, 1], tickFormat: pct},
    r: {range: [6, maxR]},
    color: colorScale(types, PROJECT_TYPE_ORDER),
    marks: [
      Plot.ruleY([0]),
      Plot.dot(rows, {
        x: "avg_length_of_stay_days",
        y: "pct_exits_to_ph",
        r: "bed_count",
        fill: "project_type",
        stroke: "project_type",
        fillOpacity: 0.55,
        strokeWidth: 1.5,
        title: (d) => `${d.project_type}\n${d.household_type}\nAverage length of stay: ${fmtDays(Math.round(d.avg_length_of_stay_days))} days\n% of exits to permanent housing: ${pct(d.pct_exits_to_ph)}\nBeds: ${fmtDays(d.bed_count)}\nUnits: ${fmtDays(d.unit_count)}\nExited clients this FY: ${fmtDays(d.exited_clients)}`,
        tip: true
      }),
      ...labelGroups.map((g) => Plot.text(g.rows, {
        x: "avg_length_of_stay_days",
        y: "pct_exits_to_ph",
        text: "household_type",
        dy: -(maxR + 10),
        textAnchor: g.anchor,
        fontWeight: 600,
        fill: "currentColor"
      }))
    ]
  }));
  return html`<div class="hl-chart-wrap">
    <p class="hl-chart-note">Each circle is one combination of project type and household type; circle area is the total current bed count designated for that combination, summed across every project of that type (Inventory's own per-record Household Type field, not an estimate from client composition). Hover a circle for its exact figures, including how many people it exited this fiscal year. Emergency Shelter has 3 circles (Adults Only, Families with Children, Unaccompanied Minors); Transitional Housing has only 2 -- no Transitional Housing project in this CoC has any bed inventory designated for Unaccompanied Minors.</p>
    ${chart}
  </div>`;
}

// "Disability Equity Gap" -- a dumbbell chart (two connected dots per
// metric) comparing Emergency Shelter use and outcomes between clients
// with a disabling condition and clients without one, per explicit
// request.
//
// REMOVED from the Projects tab's own PROJECTS_CARDS array, per explicit
// follow-up request ("remove the Disability Equity Chart for now, but keep
// the code in case we use it in future") -- renderEquityGapChart() and the
// DISABILITY_COLORS/niceCeil() helpers below are unused dead code for now,
// left fully intact rather than deleted. The loader's own `equity_gap`
// registration in homelessness.json.py's QUERY_FILES is commented out too
// (so this query stops running against BigQuery at every build), but
// sql/homeless_equity_gap.sql itself is untouched. To bring this chart
// back: uncomment the QUERY_FILES line, and re-add a PROJECTS_CARDS entry
// with `render: (doc) => renderEquityGapChart(widgetRows(doc, "equity_gap",
// ["All Project Types", "All Household Types"]))` (full object, including
// its own description text, is in git history -- see PR #110/#111's own
// diffs, or this file's history just before this removal).
//
// Hand-built SVG, not Plot -- the same "Plot can't draw this
// layout" situation renderDonut()/renderTreemap()/drawUtilizationRings()
// above are already in, and a dumbbell has no Plot mark to begin with.
// sql/homeless_equity_gap.sql's own header documents the full population:
// Emergency Shelter only (not TH or Street Outreach), each person's own
// `DisablingCondition` on their representative ES enrollment this FY
// (excluding the small number of clients whose own answer is unknown/
// refused/not collected from BOTH groups, rather than silently folding
// them into "non-disabled"). Two of the three rows (average length of
// stay, % of exits to permanent housing) share this FY's own exited-
// clients population; the third (% returned to homelessness within 2
// years) is a different, trailing-window cohort (exits from roughly two
// years ago, the same HUD SPM Measure 2 shape sql/m2_returns.sql already
// uses elsewhere on this dashboard) -- see that SQL file's own header for
// why the three rows don't share one population.
//
// RESCOPED to single-person adult households only, per explicit request
// and a hunch that families were distorting the comparison -- confirmed
// live, and strikingly so: restricting to singles flips the direction of
// the "% exits to permanent housing" gap (disabled now higher, 11.6% vs.
// 8.3%, vs. non-disabled higher, 20.4% vs. 17.8%, across all ES clients).
// The length-of-stay and returns-within-2-years gaps keep their direction
// but narrow. sql/homeless_equity_gap.sql's own header has the full
// write-up, including the household-composition CTEs reused from
// sql/homeless_length_of_stay.sql. This chart no longer shows a mixed
// population of singles and families -- every number on it is
// single-adult-household clients only.
//
// DISABILITY_COLORS reuses SERIES[3]/SERIES[4] (the dashboard's own
// validated categorical palette, positions 4 and 5) rather than inventing
// new hex colors -- a fresh categorical domain (disability status, not
// project type), so starting past PROJECT_TYPE_ORDER's own SERIES[0..2]
// avoids any visual collision if this chart and a project-type chart are
// ever shown side by side.
const DISABILITY_COLORS = { "Non-disabled": SERIES[3], "Disabled": SERIES[4] };

// A "nice" round ceiling above `value` (1/2/5 x a power of ten) for a
// row's own axis max -- plain re-implementation of the classic d3-scale
// "nice" rounding, since this chart has no d3 scale import to reuse.
function niceCeil(value) {
  if (value <= 0) return 10;
  const magnitude = Math.pow(10, Math.floor(Math.log10(value)));
  const normalized = value / magnitude;
  const niceNormalized = normalized <= 1 ? 1 : normalized <= 2 ? 2 : normalized <= 5 ? 5 : 10;
  return niceNormalized * magnitude;
}

function renderEquityGapChart(rows) {
  if (rows.length < 2) return empty();
  const pct = d3format(".0%");
  const fmtDays = integer;
  const disabledRow = rows.find((r) => r.is_disabled);
  const nonDisabledRow = rows.find((r) => !r.is_disabled);
  if (!disabledRow || !nonDisabledRow) return empty();

  const metrics = [
    {
      label: "Average length of stay (days)", unit: "days",
      disabled: disabledRow.avg_length_of_stay_days, nonDisabled: nonDisabledRow.avg_length_of_stay_days,
      max: niceCeil(Math.max(disabledRow.avg_length_of_stay_days, nonDisabledRow.avg_length_of_stay_days))
    },
    {
      label: "Exits to permanent housing", unit: "%",
      disabled: disabledRow.pct_exits_to_ph * 100, nonDisabled: nonDisabledRow.pct_exits_to_ph * 100,
      max: niceCeil(Math.max(disabledRow.pct_exits_to_ph, nonDisabledRow.pct_exits_to_ph) * 100)
    },
    {
      label: "Returned to homelessness within 2 years", unit: "%",
      disabled: disabledRow.pct_returns_within_2yr * 100, nonDisabled: nonDisabledRow.pct_returns_within_2yr * 100,
      max: niceCeil(Math.max(disabledRow.pct_returns_within_2yr, nonDisabledRow.pct_returns_within_2yr) * 100)
    }
  ];

  const fmt = (v, unit) => unit === "days" ? `${fmtDays(Math.round(v))}d` : `${Math.round(v)}%`;

  const NS = "http://www.w3.org/2000/svg";
  const el = (tag, attrs, text) => {
    const n = document.createElementNS(NS, tag);
    for (const k in attrs) n.setAttribute(k, attrs[k]);
    if (text != null) n.textContent = text;
    return n;
  };

  const chart = resize((width) => {
    const W = width, H = 260;
    const M = { top: 10, right: 16, bottom: 10, left: 16 };
    const rowH = (H - M.top - M.bottom) / metrics.length;
    const plotW = W - M.left - M.right;
    const axisX0 = M.left, axisX1 = W - M.right;

    const svg = el("svg", { viewBox: `0 0 ${W} ${H}`, width: W, height: H, class: "hl-equity-gap-svg" });

    metrics.forEach((m, i) => {
      const rowTop = M.top + i * rowH;
      const axisY = rowTop + rowH - 18;
      const scaleX = (v) => axisX0 + (v / m.max) * plotW;

      svg.appendChild(el("text", { class: "hl-eg-row-label", x: axisX0, y: rowTop + 14 }, m.label));
      svg.appendChild(el("line", { class: "hl-eg-axis-line", x1: axisX0, x2: axisX1, y1: axisY, y2: axisY }));
      [0, m.max / 2, m.max].forEach((t) => {
        const x = scaleX(t);
        svg.appendChild(el("line", { class: "hl-eg-axis-line", x1: x, x2: x, y1: axisY - 3, y2: axisY + 3 }));
        svg.appendChild(el("text", {
          class: "hl-eg-axis-tick", x, y: axisY + 15,
          "text-anchor": t === 0 ? "start" : t === m.max ? "end" : "middle"
        }, (t === 0 ? "0" : Math.round(t)) + (t === m.max ? (m.unit === "days" ? "d" : "%") : "")));
      });

      const xNonDisabled = scaleX(m.nonDisabled), xDisabled = scaleX(m.disabled);
      const dotY = axisY - 16;
      svg.appendChild(el("line", {
        class: "hl-eg-connector", x1: Math.min(xNonDisabled, xDisabled), x2: Math.max(xNonDisabled, xDisabled), y1: dotY, y2: dotY
      }));
      svg.appendChild(el("circle", { cx: xNonDisabled, cy: dotY, r: 6, fill: DISABILITY_COLORS["Non-disabled"] }))
        .appendChild(el("title", {}, `Non-disabled -- ${m.label}: ${fmt(m.nonDisabled, m.unit)}`));
      svg.appendChild(el("circle", { cx: xDisabled, cy: dotY, r: 6, fill: DISABILITY_COLORS["Disabled"] }))
        .appendChild(el("title", {}, `Disabled -- ${m.label}: ${fmt(m.disabled, m.unit)}`));

      svg.appendChild(el("text", {
        class: "hl-eg-value-label", x: xDisabled, y: dotY - 11, "text-anchor": "middle", fill: DISABILITY_COLORS["Disabled"]
      }, fmt(m.disabled, m.unit)));
      svg.appendChild(el("text", {
        class: "hl-eg-value-label", x: xNonDisabled, y: dotY - 11, "text-anchor": "middle", fill: DISABILITY_COLORS["Non-disabled"]
      }, fmt(m.nonDisabled, m.unit)));
    });

    return svg;
  });

  return html`<div class="hl-chart-wrap">
    <div class="hl-eg-legend">
      <span class="hl-eg-legend-item"><span class="hl-eg-swatch" style=${`background:${DISABILITY_COLORS["Non-disabled"]}`}></span>Non-disabled (${fmtDays(nonDisabledRow.exited_clients)} clients)</span>
      <span class="hl-eg-legend-item"><span class="hl-eg-swatch" style=${`background:${DISABILITY_COLORS["Disabled"]}`}></span>Disabled (${fmtDays(disabledRow.exited_clients)} clients)</span>
    </div>
    <p class="hl-chart-note">Emergency Shelter clients living in single-person adult households only (no other household members, whether other adults or children). Each row compares clients with a disabling condition against clients without one, over this fiscal year's own exited-clients population for the top two rows; the bottom row (returned to homelessness) looks at exits from roughly two years ago instead, the only window with a full 2-year look-ahead available -- see "About this data" for why. Clients whose own disability status is unknown, refused, or not collected are excluded from both groups rather than counted as non-disabled.</p>
    ${chart}
  </div>`;
}

// PROJECTS_CARDS is now empty -- the Projects tab itself was deleted, per
// explicit request ("delete the Projects tab entirely"), after its own two
// remaining widgets were each dealt with: "project-bubbles" moved to the
// bottom of OVERVIEW_CARDS (see its own entry there, full text unchanged),
// and "project-type-household-bubbles" archived outright (same "keep the
// code, unplug the display" posture as "disability-equity-gap" below it
// already had) -- its own full card object:
//   {
//     id: "project-type-household-bubbles",
//     name: "Length of Stay for Leavers, Exits to Permanent Housing, and Bed Count by Project Type and Household Type",
//     type: "chart",
//     span: 12,
//     render: (doc) => renderProjectTypeBubbles(widgetRows(doc, "project_type_bubbles", ["All Project Types", "All Household Types"])),
//     description: "Emergency Shelter and Transitional Housing only, same scope as the per-project chart above, now grouped by Project Type and Household Type instead of by individual project -- one circle per combination that actually exists. Average length of stay and % of exits to permanent housing (HUD Destination codes 400-499) use the same completed-stay population and the same Adults Only/Families with Children/Unaccompanied Minors classification as this dashboard's own Household Type filter elsewhere, now aggregated across every project of a given type rather than filtered to one selection at a time. Circle area is the total current bed count designated for that combination -- read directly from each bed inventory record's own Household Type field (which population it's designated to serve), not estimated from which clients actually stayed there, since HMIS doesn't track beds at that level of detail. Emergency Shelter has 3 circles; Transitional Housing has only 2 -- no Transitional Housing project in this CoC has any bed inventory designated for Unaccompanied Minors. This chart doesn't respond to the page's own Project Type or Household Type filters -- it always shows every combination at once, since comparing them against each other is the point."
//   }
// `renderProjectTypeBubbles()` above and the loader's own `project_type_bubbles`
// query (now commented out in homelessness.json.py's QUERY_FILES, so its own
// BigQuery pipeline stops running at every build) are both untouched. To
// bring this chart back on its own: re-add the object above to this array,
// uncomment the loader entry, and give it somewhere to render (the deleted
// Projects tab itself would need restoring too -- see TAB_NAMES/index.md's
// own history -- or it could go on an existing tab like "project-bubbles" did).
//
// "disability-equity-gap" was removed here earlier, per explicit request
// ("remove the Disability Equity Chart for now, but keep the code in case
// we use it in future") -- renderEquityGapChart()/DISABILITY_COLORS/
// niceCeil() above are untouched and still fully defined, just no longer
// wired into this array. Re-add the card object (removed from here, full
// text still in git history / PR #110's own diff) to bring it back; see
// this file's own CLAUDE.md section for the loader-side `equity_gap` entry
// that also needs uncommenting.
const PROJECTS_CARDS = [];

const OVERVIEW_CARDS = [
  {
    id: "reach-persons",
    name: "People Served",
    type: "metric",
    span: 4,
    render: (doc, fv) => renderReachTile("persons", widgetRows(doc, "reach", fv)),
    description: "Counts every person with an active enrollment in Street Outreach, Emergency Shelter, or Transitional Housing at any point during the fiscal year -- the same \"Active Clients\" definition (entered on or before the period's end, and not exited before the period's start) Local Measure 3.3's own KPI tile uses, just split out by project type and household type here. A person active in more than one of the three project types this year is still counted once in this total."
  },
  {
    id: "single-adults",
    name: "Single Adults",
    type: "metric",
    span: 4,
    render: (doc, fv) => renderReachTile("single_adults", widgetRows(doc, "single_family", fv)),
    description: "A different split than the Household Type filter above (which classifies by adult/child composition) -- this counts people 18 or older, as of their own most recent exit date if they've exited this fiscal year or the fiscal year's own end date if they're still active, who have no one else enrolled in their household as of that same date. Per explicit request, this tile and Families (same row) ignore the Household Type filter entirely and respond only to Project Type, since they're a genuinely different classification, not a narrower view of the same one. A person who's neither an adult living alone nor an adult head of a multi-person household -- an unaccompanied minor living alone, for instance -- isn't counted in either this tile or Families."
  },
  {
    id: "families",
    name: "Families",
    type: "metric",
    span: 4,
    render: (doc, fv) => renderReachTile("families", widgetRows(doc, "single_family", fv), (cur) =>
      cur.avg_family_size != null
        ? html`<p class="hl-metric-note">Average size: ${d3format(".1f")(cur.avg_family_size)} people</p>`
        : null),
    description: "Counts the head of household -- themselves 18 or older as of the same reference date Single Adults uses -- for every household with more than one person enrolled as of that date, regardless of the other members' own ages. One head of household per family, so this is effectively a household count, not a count of every family member. Same Household-Type-filter-independent, Project-Type-only scope as Single Adults. \"Average size\" is the mean number of people (of any age) in each counted family's own household this fiscal year, per explicit request -- not itself compared against the previous fiscal year, unlike the count above it."
  },
  // "reach-households" ("Households Served") hidden here, per explicit
  // request ("hide Households Served"), alongside "trend-persons"/
  // "trend-households" further below -- removed from this array but
  // nothing about sql/homeless_reach.sql itself changed: "persons" above
  // still reads that exact same query, so hiding this card doesn't stop
  // its own "households" column from being computed (unlike the
  // single_family/single_family_trend queries, hiding a card that reads
  // a column a SURVIVING card also needs can't be done by commenting out
  // the query in homelessness.json.py the way the equity-gap chart or
  // the old trend charts below were). The full card object (name,
  // render, description) is preserved in git history -- re-add it here,
  // right after Families, to bring it back.
  {
    id: "single-adults-trend",
    name: "Single Adults by Project Type, Over Time",
    type: "chart",
    span: 6,
    render: (doc, fv) => renderTrendChart(widgetRows(doc, "single_family_trend", fv), "single_adults", "Single Adults"),
    description: "The same Single Adults population as the tile above, by calendar month for the 12 most recently completed months, broken out by project type -- the same 12-month window the People Served trend chart used to show (see this dashboard's own history for that chart, hidden below). A month with genuinely zero single adults for a filter selection still shows as a point on the zero line rather than a gap. Ignores the Household Type filter, same as the Single Adults tile above."
  },
  {
    id: "families-trend",
    name: "Families by Project Type, Over Time",
    type: "chart",
    span: 6,
    render: (doc, fv) => renderTrendChart(widgetRows(doc, "single_family_trend", fv), "families", "Families"),
    description: "The same Families population as the tile above, by calendar month for the 12 most recently completed months, broken out by project type. Ignores the Household Type filter, same as the Families tile above."
  },
  // "trend-persons" ("People Served by Project Type, Over Time") and
  // "trend-households" ("Households Served by Project Type, Over Time")
  // hidden here, per explicit request ("hide the old people and
  // households charts. We can hide and save them for the future if
  // needed"), replaced above by the Single Adults/Families trend charts.
  // sql/homeless_trend.sql and renderTrendChart() (still used by the two
  // new charts above) are both untouched; only the now-unused "trend"
  // query key was commented out in homelessness.json.py's own
  // QUERY_FILES, so its own BigQuery pipeline stops running at every
  // build for two charts nothing renders -- same "hide, don't delete"
  // posture the Disability Equity Gap chart's own removal established.
  // Both full card objects are preserved in git history -- re-add them
  // here, and uncomment the "trend" QUERY_FILES line, to bring them back.
  {
    id: "length-of-stay",
    name: "Length of Stay by Project Type",
    type: "tiles",
    span: 12,
    render: (doc, fv) => renderLengthOfStayTiles(widgetRows(doc, "length_of_stay", fv)),
    description: "Two different methodologies, per project type, per explicit request to blend a simple approach for Street Outreach with something consistent with the KPI dashboard's own \"Average length of time homeless\" (HUD Measure 1a) for Emergency Shelter and Transitional Housing. Street Outreach: each person's own entry date to their own exit date this fiscal year, or to the fiscal year's own end if they're still enrolled -- one simple span, no self-reported history. Emergency Shelter and Transitional Housing: a continuous-homelessness figure, computed separately for each -- nights accumulate across however many separate stays a person has, a move into Permanent Housing stops the clock, and the count extends back (up to 7 years) through any unbroken run of nights right up to the person's most recent qualifying night this fiscal year. Average is the plain mean; median is the middle value sorted shortest to longest -- shown alongside the average since a handful of unusually long cases can pull the average well above a typical person's own experience. Each tile also shows how much its own average and median changed versus the previous fiscal year, in days -- neither direction is inherently better here (a shorter figure can mean faster housing placement or less thorough engagement, just as easily as real progress), so this is a plain more/fewer-days figure with a neutral arrow, not an Improved/Worsened judgment."
  },
  {
    id: "system-flow",
    name: "System Flow and Trend Over Time",
    type: "chart",
    render: (doc, fv) => renderFlowChart(widgetRows(doc, "flow", fv)),
    description: "Each bar shows whether more people entered Street Outreach, Emergency Shelter, or Transitional Housing than left it that month (or the reverse), over the 12 most recently completed calendar months. A person counts as one \"entry\" the month they start a qualifying enrollment and one \"exit\" the month that enrollment ends, so someone active in more than one project type this period is counted once per project type they're active in, the same \"All Project Types\" convention the trend charts above use -- and someone who both enters and exits within the same month nets to zero for that month, which is the correct outcome, not a gap. This is a different count than the reach tiles and trend charts above, which track who's active at a point in time rather than who's coming or going. The dashed line is the overall direction (a best-fit trend), fit over the first 11 of these 12 months and extended through the 12th -- the most recent month's own exits are routinely undercounted by HMIS exit-reporting lag (case managers often log an exit days to weeks after it happens), so leaving it out of the trend's own calculation keeps one likely-incomplete month from swinging the trend's direction; it still shows as its own bar, not hidden, so you can see when the most recent month's own figure runs against the established trend. Modeled on a similar \"System Flow and Trend Over Time\" chart built for this CoC's own Shelter Dashboard, extended here to cover Street Outreach and Transitional Housing in addition to Emergency Shelter."
  },
  {
    id: "flow-sankey",
    name: "Client Flow: Prior Living Situation → Project Type → Exit Outcome",
    type: "chart",
    render: (doc, fv) => renderSankeyChart(widgetRows(doc, "sankey", fv)),
    description: "The same Active Clients population as the rest of this tab, traced through a single path per person: where they were staying right before this enrollment (grouped into 6 categories, Street/Emergency & Temporary/Friends & Family/Institutional Setting/Permanent Setting/Unknown, from HUD's own Prior Living Situation response options), which project type they were active in, and -- for their own representative enrollment -- where they went when they exited (grouped to match: Street/Emergency & Temporary/Institutional/Permanent/Other/Unknown). On the left, Unknown is don't know/refused/data not collected/missing -- there's no comparable \"recorded but non-housing\" answer for a prior living situation the way there is for an exit. On the right, Other is a recorded but non-housing outcome, such as the person having passed away, and Unknown is don't know/refused/no exit interview/missing. Matching bucket names on both sides share a color, so a ribbon's color on the left tells you what it'll likely still read as on the right. Active clients who haven't exited yet don't flow into the Exit Outcome stage at all -- each Project Type block instead shows them as a darker, non-flowing cap at its own bottom edge (hover it for the exact count), so the real exit destinations' own relative sizes aren't squeezed by a single dominant \"still enrolled\" category. Filtering to a single Project Type collapses the middle stage to one node, same as every other chart on this tab."
  },
  {
    // Moved here from the now-deleted Projects tab's own PROJECTS_CARDS,
    // per explicit request ("move ... to the bottom of the Overview
    // tab") -- unchanged otherwise: still ignores the page's own filters
    // entirely (hardcoded "All Project Types"/"All Household Types"),
    // same as it always did, so `render` still only needs `doc`, not
    // `fv` -- renderCard() always calls every card's own render with
    // both arguments regardless, so the unused second argument is simply
    // never read here, same as before the move.
    id: "project-bubbles",
    name: "Length of Stay for Leavers, Exits to Permanent Housing, and Bed Count by Project",
    type: "chart",
    span: 12,
    render: (doc) => renderProjectBubbles(widgetRows(doc, "project_bubbles", ["All Project Types", "All Household Types"])),
    description: "Emergency Shelter and Transitional Housing projects only -- Street Outreach has no bed inventory, so it isn't part of this chart. Each project's own circle plots its average length of stay this fiscal year (entry date to exit date, completed stays only -- the same population this tab's own Length of Stay tiles use) against the share of those same exits that went to a permanent destination (HUD Destination codes 400-499). Circle area is the project's own current bed count, from the most recent HMIS inventory record, so a small, slow-moving project and a large, fast-moving one are visible at a glance alongside each other. The ring around each circle fills counterclockwise from the top with this fiscal year's own bed-night utilization (bed nights provided &divide; bed nights available, assuming the project's current bed count held steady across the year) -- a project with no current beds has no ring to show. This chart doesn't respond to the page's own Project Type or Household Type filters -- it always shows every ES/TH project at once, since comparing projects against each other is the point."
  }
];

function renderCard(doc, card, filterValues) {
  const body = card.render(doc, filterValues);
  const isMetric = card.type === "metric";
  // Every card's description collapses behind "About this data" below its
  // own content -- metric tiles included, per explicit request, since
  // People Served/Households Served carry the same real-paragraph
  // methodology text (not a one-line caption) every chart/table card here
  // already collapses. Matches the dashboard-collapsible-description
  // skill's own predicate ("collapse a real paragraph, not a one-liner"),
  // not a type-based exception.
  const description = card.description
    ? html`<details class="hl-card-details"><summary>About this data</summary><p class="hl-card-description">${card.description}</p></details>`
    : null;
  return html`<section class="hl-card${isMetric ? " hl-card-metric" : ""}" style="--span:${card.span ?? (isMetric ? 6 : 12)}" data-widget=${card.id}>
    <h3 class="hl-card-title">${card.name}</h3>
    ${body}
    ${description}
  </section>`;
}

function renderCards(doc, cards, filterValues) {
  return html`<div class="hl-row">${cards.map((card) => renderCard(doc, card, filterValues))}</div>`;
}

/** "Recent Fiscal Year: FY2026" full-width tile at the top of both tabs,
 * the same role bridge/dashboard.yml's own "Current Quarter" tile plays
 * there -- the metric text itself is the date range (not a separate
 * label/value pair), the card title names which fiscal year it is. Doesn't
 * depend on the page's filters, so it's rendered once per tab ahead of
 * that tab's own filtered cards rather than living in OVERVIEW_CARDS/
 * DEMOGRAPHICS_CARDS (whose render(doc, fv) signature implies a filtered
 * result). No description -- a date range needs no "About this data".
 * "Recent" rather than "Current", per explicit request, everywhere this
 * period is named on the page -- the FY in question is the most recently
 * COMPLETE fiscal year as of the HMIS export (see homeless_reach.sql's own
 * header comment), not the fiscal year underway right now, so "Recent"
 * reads more accurately than "Current". The underlying data/period key
 * stays "Current FY" throughout the SQL/loader/JS (an internal identifier,
 * not shown to a visitor) -- only user-facing text changed. */
function renderFiscalYearCard(doc) {
  const fy = doc.fiscal_year;
  const range = `${calendarDate(fy.start)} – ${calendarDate(fy.end)}`;
  return html`<div class="hl-row">
    <section class="hl-card hl-card-metric" style="--span:12" data-widget="fiscal-year">
      <h3 class="hl-card-title">Recent Fiscal Year: ${fy.label}</h3>
      <div class="hl-metric">${range}</div>
    </section>
  </div>`;
}

/** All Overview cards, laid out on the 12-column grid. */
export function renderOverview(doc, filterValues) {
  return html`${renderFiscalYearCard(doc)}${renderCards(doc, OVERVIEW_CARDS, filterValues)}`;
}

/** All Demographics cards, laid out on the 12-column grid. */
export function renderDemographics(doc, filterValues) {
  return html`${renderFiscalYearCard(doc)}${renderCards(doc, DEMOGRAPHICS_CARDS, filterValues)}`;
}

/** All Projects cards, laid out on the 12-column grid. Takes no
 * filterValues (unlike renderOverview/renderDemographics) -- every
 * PROJECTS_CARDS entry ignores the page's own filters, so there's
 * nothing to thread through.
 *
 * The Projects tab itself was deleted, per explicit request ("delete the
 * Projects tab entirely"), after its own two widgets were each dealt
 * with -- see PROJECTS_CARDS's own comment above for where each one
 * went. This function is no longer imported or called from
 * src/homelessness/index.md (no "Projects" entry in TAB_NAMES for a
 * visitor to even select), but is left defined, unchanged, rather than
 * deleted, in case the tab itself is ever restored -- it would render an
 * empty tab as-is today, since PROJECTS_CARDS is now empty. */
export function renderProjects(doc) {
  return html`${renderFiscalYearCard(doc)}${renderCards(doc, PROJECTS_CARDS, [])}`;
}

// Loose matching for option names given in a URL: case, spaces and
// punctuation are ignored. Not used yet (no embed page), kept for parity
// with dashboard.js's own match() in case one is added later.
const slug = (s) => String(s).toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");
const match = (options, value) => (value == null ? undefined : options.find((o) => slug(o) === slug(value)));

// "Projects" removed, per explicit request ("delete the Projects tab
// entirely") -- see PROJECTS_CARDS's and renderProjects()'s own comments
// above for where its two former widgets went and how to restore the tab.
const TAB_NAMES = ["Overview", "Demographics"];

/** The two filter selects (Project type, Household type) plus the Overview/
 * Demographics tab strip, starting from the document's own defaults unless
 * `initial` names valid option values. */
/** The Household type select is built exactly as before but deliberately
 * left out of `controls`, per explicit request ("hide the Household Type
 * filter on this dashboard") -- a UI-only hide, not a removal of the
 * filter mechanism itself: `household` is still a real Observable input
 * (still defaulting to "All Household Types", its own `householdFilter.default`),
 * so `Generators.input(inputs.household)` in src/homelessness/index.md
 * keeps yielding that same default value forever (nothing ever fires a
 * change event on an input nobody can see), and every `fv` lookup
 * throughout this page keeps resolving against the "All Household Types"
 * slice of `doc.results` exactly as it did before, with no changes
 * needed anywhere else in this file. `household` is still returned
 * (unused by index.md today, but left in the return value rather than
 * deleted) so re-adding `${household}` to `controls` below is enough to
 * bring the visible filter back. */
export function homelessInputs(doc, initial = {}) {
  const [projectFilter, householdFilter] = doc.filters;
  const project = Inputs.select(projectFilter.options, {label: "Project type", value: match(projectFilter.options, initial.project_type) ?? projectFilter.default});
  const household = Inputs.select(householdFilter.options, {label: "Household type", value: match(householdFilter.options, initial.household_type) ?? householdFilter.default});
  const tabs = Inputs.radio(TAB_NAMES, {value: match(TAB_NAMES, initial.tab) ?? TAB_NAMES[0]});
  tabs.classList.add("hl-tabs");
  return {project, household, tabs, controls: html`<div class="hl-controls">${project}</div>`};
}

const eastern = (iso, options) => new Date(iso).toLocaleString("en-US", {timeZone: "America/New_York", ...options});
// fy.start/fy.end are bare calendar dates ("2025-10-01"), not real instants
// -- formatting them through America/New_York like a timestamp would shift
// them a day earlier (midnight Eastern is already the previous day in UTC),
// the same class of bug this repo's own winter-shelter.js header comment
// documents for DAC's date x-axis. Parsed and formatted as UTC instead, so
// the calendar date shown always matches the date string exactly.
const calendarDate = (isoDate) => new Date(isoDate + "T00:00:00Z").toLocaleString("en-US", {timeZone: "UTC", dateStyle: "medium"});

/** "Recent FY: FY2026 (Oct 1, 2025 - Sep 30, 2026) · Dashboard refreshed ...", in Eastern time. */
export function renderFootnote(doc) {
  const fy = doc.fiscal_year;
  const range = `${calendarDate(fy.start)} – ${calendarDate(fy.end)}`;
  return html`<p class="hl-footnote">Recent fiscal year: ${fy.label} (${range}) · Dashboard refreshed ${eastern(doc.generated, {dateStyle: "medium", timeStyle: "short"})}.</p>`;
}

/** A short intro panel above the filters, matching the plain-box shape
 * every other dashboard's own "About this dashboard" note uses (bridge-
 * about, hl-about share the same CSS shape, just under this page's own
 * prefix). Hand-written here rather than pulled from any YAML -- there is
 * none behind this page. */
export function renderAbout() {
  return html`<section class="hl-about" aria-label="About this dashboard">
    <p>A deep dive into Local Measure 3.3, "People in Street Outreach, Emergency Shelter, or Transitional Housing," from the KPI dashboard. Use the filter below to break the measure down by project type.</p>
  </section>`;
}

const THEME_KEY = "homeless-theme";

function storedTheme() {
  try {
    return localStorage.getItem(THEME_KEY);
  } catch {
    return null;
  }
}

function applyTheme(theme) {
  document.documentElement.dataset.theme = theme;
  try {
    localStorage.setItem(THEME_KEY, theme);
  } catch {
    // Private browsing / blocked storage: theme still applies for this page view.
  }
}

/** A light/dark theme toggle button, default light -- see homelessness.css for
 * the [data-theme] styling this drives on <html>. Remembers the visitor's
 * choice via localStorage (own key, not shared with any other dashboard on
 * this site), but every first-ever visit starts light. */
export function renderThemeToggle() {
  const theme = storedTheme() === "dark" ? "dark" : "light";
  applyTheme(theme);

  const label = (t) => (t === "dark" ? "☀️ Light mode" : "🌙 Dark mode");
  const button = html`<button type="button" class="hl-theme-toggle">${label(theme)}</button>`;
  button.setAttribute("aria-pressed", String(theme === "dark"));
  button.addEventListener("click", () => {
    const next = document.documentElement.dataset.theme === "dark" ? "light" : "dark";
    applyTheme(next);
    button.setAttribute("aria-pressed", String(next === "dark"));
    button.textContent = label(next);
  });
  return button;
}
