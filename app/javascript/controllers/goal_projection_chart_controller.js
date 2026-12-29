import { Controller } from "@hotwired/stimulus";
import * as d3 from "d3";
import {
  createChartTooltip,
  CHART_TOOLTIP_CONTEXT_CLASSES,
  CHART_TOOLTIP_VALUE_CLASSES,
} from "utils/chart_tooltip";
import { monthsBetween, monthsRemaining } from "utils/goal_projection_months";

// Projection chart for a goal. Renders:
//   - Saved area + line from goal creation → today (solid)
//   - Dashed projection line from today → target date (yellow if behind,
//     green if on track)
//   - Horizontal dashed target line with label
//   - Today marker (vertical line + dot)
//
// Data shape passed via `data-goal-projection-chart-data-value`
// matches Goal#projection_payload.

// Ceiling on how far the y-axis may stretch past the goal's own scale to fit a
// taller savings history, as a multiple of that scale.
//
// Every value the chart reasons about — the target, the projection, the
// required path, today's balance — sits at or below that scale, so any headroom
// above it is spent purely on historical peaks. Keep it small: at 2 the target
// line never falls below half the plot height, while a history that overshoots
// the target up to twofold (having saved past it, the ordinary case) still
// shows in full.
const SAVED_HEADROOM_FACTOR = 2;

const MS_PER_DAY = 1000 * 60 * 60 * 24;
// The most points a projection or required line is drawn with.
const MAX_CURVE_POINTS = 240;

// Axis floor and tick step for the y-axis. The floor sits 10% of the visible
// range below the recent minimum, rounded down to a multiple of the tick step,
// so the bottom edge is always a labeled tick and the labels stay evenly
// spaced. Returns floor 0 when there is no useful floor (a new goal, or a
// floor within one step of zero); the axis then stays anchored at zero as before.
function axisFloor(recentMin, yMax) {
  if (!(recentMin > 0) || !(yMax > recentMin)) return { floor: 0, step: 0 };
  const padded = recentMin - 0.1 * (yMax - recentMin);
  const step = d3.tickStep(padded, yMax, 3);
  const floor = Math.floor(padded / step) * step;
  return floor > 0 ? { floor, step } : { floor: 0, step: 0 };
}

export default class extends Controller {
  static values = {
    data: Object,
    ariaLabel: String,
    ariaDescription: String,
    todayLabel: { type: String, default: "Today" },
    projectedTemplate: { type: String, default: "Projected: {amount}" },
    savedTemplate: { type: String, default: "Saved: {amount}" },
    targetRelationTemplate: { type: String, default: "{percent}% of {target} target" },
    targetTemplate: { type: String, default: "Target · {amount}" },
    shortfallTemplate: { type: String, default: "{amount} short" },
  };

  connect() {
    this._connected = true;
    this._resize = this._draw.bind(this);
    window.addEventListener("resize", this._resize);
    // Container may have 0 width on initial connect (Turbo restoration,
    // hidden parent, etc). Re-draw whenever the box settles into a real
    // size. The first observer callback also performs the initial paint.
    if (typeof ResizeObserver !== "undefined") {
      this._observer = new ResizeObserver(() => this._draw());
      this._observer.observe(this.element);
    } else {
      this._draw();
    }
    // After a Turbo render (eg. after saving the goal from the edit modal
    // and redirecting back to show), the chart container can be left empty
    // its children may be wiped by the morph even though connect() was
    // already called, and ResizeObserver doesn't fire because the size
    // didn't change. Listen for the render event so we redraw when needed.
    this._onTurboRender = () => {
      if (!this.element.querySelector("svg")) this._draw();
    };
    document.addEventListener("turbo:render", this._onTurboRender);
    document.addEventListener("turbo:frame-load", this._onTurboRender);

    // Date labels are measured to thin the axis and place the labels; measure
    // again whenever a font finishes loading, including one the chart's own
    // text starts loading after the first draw.
    this._onFontsLoaded = () => {
      if (this._connected) this._draw();
    };
    document.fonts?.addEventListener("loadingdone", this._onFontsLoaded);
  }

  disconnect() {
    this._connected = false;
    window.removeEventListener("resize", this._resize);
    this._observer?.disconnect();
    document.fonts?.removeEventListener("loadingdone", this._onFontsLoaded);
    if (this._onTurboRender) {
      document.removeEventListener("turbo:render", this._onTurboRender);
      document.removeEventListener("turbo:frame-load", this._onTurboRender);
    }
  }

  _boxesOverlap(a, b) {
    return a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height;
  }

  _draw() {
    const root = this.element;
    root.innerHTML = "";

    const data = this.dataValue || {};
    const width = root.clientWidth || 720;
    const height = root.clientHeight || 240;
    if (width <= 0 || height <= 0) return;

    // Design-system tokens as live CSS variables, so a theme change repaints
    // the chart without a redraw.
    const textPrimary = "var(--utility-text-primary)";
    const textSecondary = "var(--utility-text-secondary)";
    const borderSecondary = "var(--utility-border-secondary)";
    // Halos, dot rings and hollow dots blend into the card the chart sits in
    // (DS::Card, bg-container), so they take that token in either theme.
    const containerBg = "var(--color-container)";

    // Reserve gutter for y-axis labels when there's room. Mobile (< 320)
    // keeps the tighter left margin and skips the y-axis entirely.
    const yAxisVisible = width - 16 - 24 >= 320;
    const margin = { top: 28, right: 24, bottom: 28, left: yAxisVisible ? 44 : 16 };
    const innerWidth = width - margin.left - margin.right;
    const innerHeight = height - margin.top - margin.bottom;

    // Date-only payload strings ("YYYY-MM-DD") are drawn in UTC, where every
    // day is 24 hours: between local midnights a daylight saving change would
    // shift the scale, the weekly hover and its value. The scale and every
    // formatter read UTC too, so users west of Greenwich see the same day.
    const parseDate = (s) => {
      if (!s) return null;
      const [ y, m, d ] = s.split("-").map(Number);
      return new Date(Date.UTC(y, m - 1, d));
    };
    const start = parseDate(data.start_date);
    const today = parseDate(data.today);
    const target = parseDate(data.target_date);
    const targetAmount = data.target_amount || 0;
    const currentAmount = data.current_amount || 0;
    const avgMonthly = data.avg_monthly || 0;
    // null when the goal's accounts give no measurable pace: draw no
    // projection rather than a flat line that claims the goal will fall short.
    const paceKnown = data.avg_monthly != null;

    // Past-due goals: pin endDate at today so the "today" marker stays inside
    // the x-domain instead of clipping right at the edge.
    const endDate = target
      ? new Date(Math.max(target.getTime(), today.getTime()))
      : new Date(today.getTime() + 30 * 24 * 60 * 60 * 1000);

    // Drop any same-day-or-later points from the balance series: we own the
    // endpoint with `currentAmount` (live `linked_accounts.sum(:balance)`)
    // so the saved line meets the projection's starting point with no gap.
    // Without this, the snapshot in `balances` for today could differ from
    // the live read (sync timing) and the chart showed a vertical jump.
    const rawSavedSeries = (data.saved_series || [])
      .map((p) => ({ date: parseDate(p.date), value: p.value }))
      .filter((p) => p.date < today);
    const firstContribDate = rawSavedSeries[0]?.date;
    const savedSeries = [];
    // Only seed a (start, 0) point when start_date predates the first
    // contribution. Otherwise the line draws a vertical jump up at the
    // chart's left edge. Kept in a variable so it can be dropped below when
    // the axis does not start at zero.
    let seedPoint = null;
    if (!firstContribDate || firstContribDate.getTime() > start.getTime()) {
      seedPoint = { date: start, value: 0 };
      savedSeries.push(seedPoint);
    }
    savedSeries.push(...rawSavedSeries);
    // Always close the saved line at (today, currentAmount) — the projection
    // line starts here too, guaranteeing visual continuity at the today
    // marker.
    savedSeries.push({ date: today, value: currentAmount });

    // Today's balance after `months` of saving `monthly`, compounding monthly
    // at the expected return: Goal#grown_balance, so the lines end where the
    // server's figures do. Without a return it is a straight line.
    const monthlyReturn = (data.annual_return || 0) / 12;
    // A straight line counts 30.44-day months, as before; a compounding one
    // the 30-day months of Goal::DAYS_PER_MONTH, so it ends on the server's
    // figures.
    const msPerMonth = MS_PER_DAY * (monthlyReturn === 0 ? 30.44 : 30);
    const grownBalance = (monthly, months) => {
      if (monthlyReturn === 0) return currentAmount + monthly * months;
      const factor = (1 + monthlyReturn) ** months;
      return currentAmount * factor + (monthly * (factor - 1)) / monthlyReturn;
    };
    const monthsUntil = (date) => (monthlyReturn === 0 ? monthsBetween(today, date) : monthsRemaining(today, date));
    const monthsToTarget = target ? Math.max(0, monthsUntil(target)) : 0;
    // A point a month from today to the target date, so a compounding line
    // is drawn as the curve it is; spaced wider on a long horizon, so a
    // distant date keeps the point count within MAX_CURVE_POINTS. The target
    // adds a point after the last step, so the steps get one fewer.
    const curveStep = Math.max(1, Math.ceil(monthsToTarget / (MAX_CURVE_POINTS - 1)));
    const curveSeries = (valueAt) => {
      const points = [{ date: today, value: valueAt(0) }];
      for (let month = curveStep; month < monthsToTarget; month += curveStep) {
        points.push({ date: new Date(today.getTime() + month * msPerMonth), value: valueAt(month) });
      }
      points.push({ date: target, value: valueAt(monthsToTarget) });
      return points;
    };

    const projectedAt = (months) => Math.max(currentAmount, grownBalance(avgMonthly, months));
    const projectionEnd = target ? projectedAt(monthsToTarget) : currentAmount;
    // Read from the server's figure: the float sum above can end a hair under
    // a target the pace exactly reaches.
    const willHit = data.projection_end_value >= targetAmount;
    const projectionSeries = target && paceKnown ? curveSeries(projectedAt) : [];

    const requiredMonthly = data.required_monthly || 0;
    const requiredAt = (months) => grownBalance(requiredMonthly, months);
    const requiredEnd = target && requiredMonthly > 0 ? requiredAt(monthsRemaining(today, target)) : currentAmount;
    // Straight without a return, and over 30-day months where the projection
    // counts 30.44, so it is drawn to its own end.
    const requiredLine = monthlyReturn === 0
      ? [{ date: today, value: currentAmount }, { date: target, value: requiredEnd }]
      : curveSeries(requiredAt);
    const requiredSeries = target && requiredMonthly > 0 && requiredEnd > currentAmount ? requiredLine : [];

    // The scale the goal's own content needs: target, projection, required path
    // and where the balance stands today.
    const goalBand = Math.max(targetAmount * 1.05, projectionEnd, requiredEnd, currentAmount, 1);

    // The saved history used to be left out of the domain entirely, so a
    // balance that ever rose above the target was drawn above the plot — the
    // line escaped the chart and painted over the legend before the SVG edge
    // cut it off. Include it, with headroom so the peak's stroke isn't shaved
    // in half at the top.
    //
    // But do not let it set the scale without limit. A goal funded from a
    // current account sees the whole balance as "saved", so a 700 target
    // against a salary that lands and clears can be an order of magnitude
    // apart; scaled to that peak, the target line and both projection lines
    // collapse into the floor and the chart stops answering "am I on track".
    // Past SAVED_HEADROOM_FACTOR the history is clipped instead — deliberately,
    // inside the plot (see the clip path below), rather than bleeding out of
    // it. Clipped peaks are still readable on hover.
    const savedMax = d3.max(savedSeries, (d) => d.value) || 0;
    const yMax = Math.min(Math.max(goalBand, savedMax * 1.05), goalBand * SAVED_HEADROOM_FACTOR);

    // Fit the floor to the last 90 days of the saved line (and today's balance),
    // so recent progress is visible instead of flattened against zero. The
    // zero seed point is dropped when the axis no longer starts at zero; the
    // area and line are clipped to the plot either way.
    const windowStart = new Date(today);
    windowStart.setUTCDate(windowStart.getUTCDate() - 90);
    // The target counts toward the lowest value, so a floor never pushes the
    // target line off the plot. Narrow layouts hide the y-axis, so they keep a
    // zero floor instead of showing a baseline with no label.
    const recentMin = Math.min(
      currentAmount,
      ...(targetAmount > 0 ? [targetAmount] : []),
      ...rawSavedSeries.filter((p) => p.date >= windowStart).map((p) => p.value)
    );
    const { floor: yMin, step: yStep } = yAxisVisible
      ? axisFloor(recentMin, yMax)
      : { floor: 0, step: 0 };
    if (yMin > 0 && seedPoint) savedSeries.splice(savedSeries.indexOf(seedPoint), 1);

    const x = d3.scaleUtc().domain([start, endDate]).range([margin.left, margin.left + innerWidth]);
    const y = d3.scaleLinear().domain([yMin, yMax]).range([margin.top + innerHeight, margin.top]);

    const svg = d3
      .select(root)
      .append("svg")
      .attr("width", width)
      .attr("height", height)
      .attr("viewBox", `0 0 ${width} ${height}`);

    // Drop the <title> child; browsers render it as a native hover tooltip
    // that fights with our own crosshair tooltip. aria-label gives the same
    // SR accessible name without the tooltip side-effect.
    const descId = `chart-desc-${this._id()}`;
    svg.attr("role", "img").attr("aria-label", this.ariaLabelValue || "Goal projection");
    svg.append("desc").attr("id", descId).text(this.ariaDescriptionValue || "");
    svg.attr("aria-describedby", descId);

    const defs = svg.append("defs");
    const gradient = defs
      .append("linearGradient")
      .attr("id", `saved-fill-${this._id()}`)
      .attr("x1", 0).attr("y1", 0).attr("x2", 0).attr("y2", 1);
    gradient.append("stop").attr("offset", "0%").attr("stop-color", textPrimary).attr("stop-opacity", 0.22);
    gradient.append("stop").attr("offset", "100%").attr("stop-color", textPrimary).attr("stop-opacity", 0);

    // Everything driven by the saved series is confined to the plot box. The
    // domain above already covers the common case, but this is the structural
    // guarantee: a value outside it — a balance past the headroom ceiling, or a
    // linked current account that went overdrawn and dipped below zero — stops
    // at the plot edge instead of painting over the legend above or the date
    // axis below. Bounds are exact vertically; a couple of pixels of horizontal
    // bleed keep the stroke's round cap from being shaved at the left edge.
    const clipId = `plot-clip-${this._id()}`;
    defs
      .append("clipPath")
      .attr("id", clipId)
      .append("rect")
      .attr("x", margin.left - 2)
      .attr("y", margin.top)
      .attr("width", innerWidth + 4)
      .attr("height", innerHeight);
    const plotClip = `url(#${clipId})`;

    // A gridline this close to the target line loses its tick label.
    const COLLISION_PX = 18;
    // A point label sits this far above its dot, or this far below it.
    const LABEL_ABOVE_PX = 8;
    const LABEL_BELOW_PX = 16;
    const targetY = targetAmount > 0 ? y(targetAmount) : null;
    // With a floor, label from the floor up in even steps so the bottom edge
    // carries a label; otherwise keep d3's default ticks.
    const yTicks = yAxisVisible
      ? (yMin > 0
          ? d3.range(yMin, yMax + yStep / 2, yStep).filter((v) => v <= yMax)
          : y.ticks(3))
      : [];

    if (yAxisVisible) {
      yTicks.forEach((tickValue) => {
        svg
          .append("line")
          .attr("x1", margin.left)
          .attr("x2", margin.left + innerWidth)
          .attr("y1", y(tickValue))
          .attr("y2", y(tickValue))
          .attr("stroke", borderSecondary)
          .attr("stroke-width", 1);
        // Skip the y-axis label when its row is close to the target line,
        // which carries its own amount, so the row is not labelled twice.
        if (targetY !== null && Math.abs(y(tickValue) - targetY) < COLLISION_PX) return;
        svg
          .append("text")
          .attr("x", margin.left - 6)
          .attr("y", y(tickValue) + 3)
          .attr("text-anchor", "end")
          .attr("font-size", 12)
          .attr("fill", textSecondary)
          .text(this._fmtMoneyShort(tickValue, data.currency, yStep));
      });
    }

    let targetLabel = null;
    let projectionDot = null;
    // The projection-end or shortfall label, and how to clear a label it
    // collides with: drop an on-track one, move a shortfall below its dot.
    let pointLabel = null;
    let clearPointLabel = null;
    if (targetAmount > 0) {
      svg
        .append("line")
        .attr("x1", margin.left)
        .attr("x2", margin.left + innerWidth)
        .attr("y1", y(targetAmount))
        .attr("y2", y(targetAmount))
        .attr("stroke", borderSecondary)
        .attr("stroke-width", 1)
        .attr("stroke-dasharray", "3 3");

      // Always on the right, in full, above the line. The y-axis gutter is
      // sized for short tick labels and cannot hold it. The halo keeps the
      // projection line from running through the text; it is raised above the
      // plot lines once they are drawn.
      targetLabel = svg
        .append("text")
        .attr("x", margin.left + innerWidth - 4)
        .attr("y", targetY - 6)
        .attr("text-anchor", "end")
        .attr("font-size", 12)
        .attr("fill", textPrimary)
        .attr("paint-order", "stroke")
        .attr("stroke", containerBg)
        .attr("stroke-width", 4)
        .attr("stroke-linejoin", "round")
        .text(this.targetTemplateValue.replace("{amount}", data.target_amount_label));
    }

    const area = d3
      .area()
      .x((d) => x(d.date))
      .y0(margin.top + innerHeight)
      .y1((d) => y(d.value))
      .curve(d3.curveMonotoneX);

    const line = d3
      .line()
      .x((d) => x(d.date))
      .y((d) => y(d.value))
      .curve(d3.curveMonotoneX);

    svg
      .append("path")
      .datum(savedSeries)
      .attr("fill", `url(#saved-fill-${this._id()})`)
      .attr("clip-path", plotClip)
      .attr("d", area);

    svg
      .append("path")
      .datum(savedSeries)
      .attr("fill", "none")
      .attr("stroke", textPrimary)
      .attr("stroke-width", 2)
      .attr("stroke-linejoin", "round")
      .attr("stroke-linecap", "round")
      .attr("clip-path", plotClip)
      .attr("d", line);

    if (requiredSeries.length) {
      // Light dashed reference line: the path needed to hit the target.
      // Neutral stroke (text-secondary) instead of green: both the
      // projection and the required line are otherwise green when the
      // goal is on track, and the two would visually merge.
      svg
        .append("path")
        .datum(requiredSeries)
        .attr("fill", "none")
        .attr("stroke", textSecondary)
        .attr("stroke-width", 1.2)
        .attr("stroke-linecap", "round")
        .attr("stroke-dasharray", "2 4")
        .attr("opacity", 0.5)
        .attr("d", line);
    }

    if (projectionSeries.length) {
      const projColor = willHit ? "var(--color-green-600)" : "var(--color-yellow-600)";
      svg
        .append("path")
        .datum(projectionSeries)
        .attr("fill", "none")
        .attr("stroke", projColor)
        .attr("stroke-width", 2)
        .attr("stroke-linecap", "round")
        .attr("stroke-dasharray", "4 4")
        .attr("d", line);

      projectionDot = svg
        .append("circle")
        .attr("cx", x(target))
        .attr("cy", y(projectionEnd))
        .attr("r", 4)
        .attr("fill", projColor)
        .attr("stroke", containerBg)
        .attr("stroke-width", 2);

      const projDotY = y(projectionEnd);

      if (innerWidth >= 320) {
        // Server-rendered labels: projection_end_label is the full-format
        // currency for the on-track endpoint, projection_shortfall_label
        // the amount shortfallTemplate words when we fall short.
        const labelText = willHit
          ? data.projection_end_label
          : (data.projection_shortfall_label ? this.shortfallTemplateValue.replace("{amount}", data.projection_shortfall_label) : "");
        if (labelText) {
          pointLabel = svg
            .append("text")
            .attr("x", x(target) - 8)
            .attr("y", projDotY - LABEL_ABOVE_PX)
            .attr("text-anchor", "end")
            .attr("font-size", 12)
            .attr("fill", textSecondary)
            .attr("paint-order", "stroke")
            .attr("stroke", containerBg)
            .attr("stroke-width", 4)
            .attr("stroke-linejoin", "round")
            .text(labelText);
          // Both labels end at the right edge, so a dot near the target line
          // puts this one on top of the target label: measured, not guessed
          // from the gap between the two lines. An on-track end label is
          // dropped (the dot already says the target is hit, and "$2.4K"
          // beside "Target · $2,400" is noise); a shortfall goes below its dot.
          clearPointLabel = () => {
            if (willHit) {
              pointLabel.remove();
              pointLabel = null;
            } else {
              pointLabel.attr("y", projDotY + LABEL_BELOW_PX);
            }
          };
          if (targetLabel && this._boxesOverlap(pointLabel.node().getBBox(), targetLabel.node().getBBox())) {
            clearPointLabel();
          }
        }
      }
    }

    svg
      .append("line")
      .attr("x1", x(today))
      .attr("x2", x(today))
      .attr("y1", margin.top)
      .attr("y2", margin.top + innerHeight)
      .attr("stroke", borderSecondary)
      .attr("stroke-width", 1)
      .attr("stroke-dasharray", "2 4");

    const todayDot = svg
      .append("circle")
      .attr("cx", x(today))
      .attr("cy", y(currentAmount))
      .attr("r", 4)
      .attr("fill", textPrimary)
      .attr("stroke", containerBg)
      .attr("stroke-width", 2);

    let todayLabel = null;
    if (innerWidth >= 320) {
      todayLabel = svg
        .append("text")
        .attr("x", x(today))
        .attr("y", margin.top - 4)
        .attr("text-anchor", "middle")
        .attr("font-size", 12)
        .attr("fill", textSecondary)
        .text(this.todayLabelValue);
    }

    // A target date close to today puts Today at the right edge too, above a
    // point label near the top of the scale.
    if (pointLabel && todayLabel && this._boxesOverlap(pointLabel.node().getBBox(), todayLabel.node().getBBox())) {
      clearPointLabel();
    }

    if (targetLabel) {
      // On an overdue goal Today sits on the right edge too; a target near the
      // top of the scale would put the two labels on top of each other, so the
      // target label ends just left of Today instead. It stays above its line:
      // below it is where a near-miss shortfall label goes.
      if (todayLabel) {
        const todayBox = todayLabel.node().getBBox();
        if (this._boxesOverlap(targetLabel.node().getBBox(), todayBox)) {
          targetLabel.attr("x", todayBox.x - 6);
        }
      }
      // Painted after the plot lines so its halo masks the ones crossing it,
      // and under the dots, which its halo would otherwise cut into.
      targetLabel.raise();
      projectionDot?.raise();
      todayDot.raise();
    }

    // Full 4-digit year so the terminal "Jan 2027" reads as the year, not
    // as "Jan 27" (which scans as January 27th). Slightly wider per tick;
    // the de-dupe logic below keeps the count sane.
    const tickFmt = d3.utcFormat("%b %Y");
    const tickCount = Math.min(5, Math.max(2, Math.round(innerWidth / 80)));
    const ticks = x.ticks(tickCount);
    const tickGroup = svg.append("g").attr("data-axis", "x");
    tickGroup
      .selectAll("text")
      .data(ticks)
      .enter()
      .append("text")
      .attr("x", (d) => x(d))
      .attr("y", height - 8)
      .attr("text-anchor", "middle")
      .attr("font-size", 12)
      .attr("fill", textSecondary)
      .text((d) => tickFmt(d));
    // De-dupe adjacent equal tick labels first (daily ticks on a short window
    // all read "Jan 2027"), so the thinning below can't drop the only tick of
    // a month in favour of repeats of another.
    const tickNodes = tickGroup.selectAll("text").nodes();
    for (let i = tickNodes.length - 1; i > 0; i--) {
      if (tickNodes[i].textContent === tickNodes[i - 1].textContent) {
        tickNodes[i].remove();
      }
    }
    // d3 treats the tick count as a hint and can return nearly twice as many
    // (nine quarterly ticks for a two-year goal when asked for five). When the
    // widest label plus a gap is wider than the closest pair of labels, keep
    // every k-th label, so they thin to a regular interval. Counted back from
    // the last label, which is always kept: it is the goal's end date, and it
    // also keeps the axis from going blank.
    const LABEL_GAP_PX = 12;
    const labelNodes = tickGroup.selectAll("text").nodes();
    const widest = d3.max(labelNodes, (n) => n.getComputedTextLength());
    if (labelNodes.length >= 2 && Number.isFinite(widest) && widest > 0) {
      const positions = labelNodes.map((n) => Number(n.getAttribute("x")));
      const minSpacing = d3.min(d3.pairs(positions), ([a, b]) => b - a);
      const stride = minSpacing > 0 ? Math.ceil((widest + LABEL_GAP_PX) / minSpacing) : labelNodes.length;
      if (stride > 1) {
        labelNodes.forEach((n, i) => {
          if ((labelNodes.length - 1 - i) % stride !== 0) n.remove();
        });
      }
    }

    // Hover interactivity: crosshair + dots + tooltip on pointermove.
    // Transparent rect catches pointer events across the plot area.
    const crosshair = svg
      .append("line")
      .attr("y1", margin.top)
      .attr("y2", margin.top + innerHeight)
      .attr("stroke", textSecondary)
      .attr("stroke-width", 1)
      .attr("stroke-dasharray", "2 2")
      .attr("pointer-events", "none")
      .style("display", "none");

    // Clipped like the line it rides on: hovering a point above the headroom
    // ceiling would otherwise park the dot outside the plot. The tooltip still
    // reports that point's real amount, which is how a clipped peak stays
    // readable.
    const hoverSavedDot = svg
      .append("circle")
      .attr("r", 4)
      .attr("fill", textPrimary)
      .attr("stroke", containerBg)
      .attr("stroke-width", 2)
      .attr("pointer-events", "none")
      .attr("clip-path", plotClip)
      .style("display", "none");

    const hoverProjDot = svg
      .append("circle")
      .attr("r", 4)
      .attr("fill", projectionSeries.length && willHit ? "var(--color-green-600)" : "var(--color-yellow-600)")
      .attr("stroke", containerBg)
      .attr("stroke-width", 2)
      .attr("pointer-events", "none")
      .style("display", "none");

    // Only promote root to a positioned ancestor when it currently has no
    // positioning context. Inline checks against `root.style.position`
    // miss positions set via CSS (the inline style is empty), so we'd
    // clobber a stylesheet `position: fixed/sticky/absolute` with our
    // own `relative`. Read the computed style instead.
    if (getComputedStyle(root).position === "static") root.style.position = "relative";
    // Shared visual contract (utils/chart_tooltip) — this used to be a
    // hand-copied class string that drifted from the other charts the moment
    // the contract changed.
    const tooltip = createChartTooltip(root);
    // This tooltip snaps between discrete dates (not raw cursor positions),
    // so the glide reads as easing, not lag. Cursor-following tooltips must
    // not do this — see the .chart-tooltip comment in components.css.
    tooltip.style.transition = "left 80ms ease-out, top 80ms ease-out";
    const tooltipDate = document.createElement("div");
    tooltipDate.className = CHART_TOOLTIP_CONTEXT_CLASSES;
    const tooltipValue = document.createElement("div");
    tooltipValue.className = CHART_TOOLTIP_VALUE_CLASSES;
    // Relation line: where this value sits against the goal target. Tertiary
    // so the hierarchy stays date < value > relation; hidden when the goal
    // has no positive target to compare against.
    const tooltipRelation = document.createElement("div");
    tooltipRelation.className = "text-xs text-subdued mt-0.5";
    tooltip.replaceChildren(tooltipDate, tooltipValue, tooltipRelation);

    const setRelation = (amount) => {
      // `targetAmount` is _draw()'s outer const (data.target_amount) — no
      // local copy, which previously shadowed the `target` date const.
      if (targetAmount <= 0 || !data.target_amount_short_label) {
        tooltipRelation.style.display = "none";
        return;
      }
      const percent = Math.round((amount / targetAmount) * 100);
      tooltipRelation.textContent = this.targetRelationTemplateValue
        .replace("{percent}", percent)
        .replace("{target}", data.target_amount_short_label);
      tooltipRelation.style.display = "";
    };

    const overlay = svg
      .append("rect")
      .attr("x", margin.left)
      .attr("y", margin.top)
      .attr("width", innerWidth)
      .attr("height", innerHeight)
      .attr("fill", "transparent")
      .style("cursor", "crosshair");

    const bisectDate = d3.bisector((d) => d.date).left;
    const dateFmt = d3.utcFormat("%b %d, %Y");
    const todayTs = today.getTime();
    const targetTs = target ? target.getTime() : null;
    const MS_PER_WEEK = 7 * 24 * 60 * 60 * 1000;

    const showAt = (xPos, yPos) => {
      const xVal = x.invert(xPos);
      if (!savedSeries.length) return;

      const future = xVal.getTime() > todayTs && projectionSeries.length && targetTs;

      // Date the crosshair + the active dot snaps to. Past = nearest saved
      // contribution (sparse, monthly-ish). Future = weekly steps along the
      // projection segment so the cursor doesn't jitter pixel-by-pixel.
      let hoverDate;
      if (future) {
        const weeks = Math.round((xVal.getTime() - todayTs) / MS_PER_WEEK);
        let snapped = todayTs + weeks * MS_PER_WEEK;
        if (snapped > targetTs) snapped = targetTs;
        if (snapped < todayTs) snapped = todayTs;
        hoverDate = new Date(snapped);
      } else {
        const i = bisectDate(savedSeries, xVal);
        const a = savedSeries[Math.max(0, i - 1)];
        const b = savedSeries[Math.min(savedSeries.length - 1, i)];
        hoverDate = !a ? b.date : !b ? a.date : (xVal - a.date < b.date - xVal ? a.date : b.date);
      }

      const hoverX = x(hoverDate);
      crosshair.attr("x1", hoverX).attr("x2", hoverX).style("display", null);

      tooltipDate.textContent = dateFmt(hoverDate);

      if (future) {
        // Projection segment: read the projection at the hovered date; saved
        // dot stays hidden (no saved value in the future).
        const projValue = projectedAt(monthsUntil(hoverDate));
        hoverProjDot.attr("cx", hoverX).attr("cy", y(projValue)).style("display", null);
        hoverSavedDot.style("display", "none");
        tooltipValue.textContent = this.projectedTemplateValue.replace("{amount}", this._fmtMoney(projValue, data.currency));
        setRelation(projValue);
      } else {
        // Saved segment: hoverDate is already snapped to nearest savedSeries
        // entry above, so reuse that entry directly instead of running
        // bisectDate a second time.
        const savedPoint = savedSeries.find((p) => p.date.getTime() === hoverDate.getTime()) || savedSeries[savedSeries.length - 1];
        hoverSavedDot.attr("cx", x(savedPoint.date)).attr("cy", y(savedPoint.value)).style("display", null);
        hoverProjDot.style("display", "none");
        tooltipValue.textContent = this.savedTemplateValue.replace("{amount}", this._fmtMoney(savedPoint.value, data.currency));
        setRelation(savedPoint.value);
      }

      tooltip.style.display = "block";
      const tipRect = tooltip.getBoundingClientRect();
      const left = Math.min(width - tipRect.width - 4, Math.max(4, xPos + 12));
      const top = Math.max(4, yPos - tipRect.height - 8);
      tooltip.style.left = `${left}px`;
      tooltip.style.top = `${top}px`;
    };

    const hide = () => {
      crosshair.style("display", "none");
      hoverSavedDot.style("display", "none");
      hoverProjDot.style("display", "none");
      tooltip.style.display = "none";
    };

    overlay.on("pointermove", (event) => {
      const [mx, my] = d3.pointer(event);
      showAt(mx, my);
    });
    overlay.on("pointerleave", hide);
  }

  _fmtMoney(amount, currency) {
    try {
      return new Intl.NumberFormat(undefined, {
        style: "currency",
        currency: currency || "USD",
        maximumFractionDigits: 0,
      }).format(amount);
    } catch {
      // Same server-shipped symbol path as `_fmtMoneyShort`.
      const symbol = this.dataValue?.currency_symbol || "$";
      return `${symbol}${Math.round(amount).toLocaleString()}`;
    }
  }

  // `step` is the tick spacing when known. Millions need two decimals when the
  // ticks are closer than 100K, or neighbouring labels round to the same value
  // (1.02M and 1.04M would both read "1M").
  _fmtMoneyShort(amount, _currency, step = null) {
    // The server ships `currency_symbol` via projection_payload (resolved
    // through Money.new(0, code).currency.symbol so EUR/GBP/JPY/etc. render
    // with the family-locale-correct glyph). Fall back to "$" if a stale
    // payload reaches us mid-deploy.
    const symbol = this.dataValue?.currency_symbol || "$";
    const abs = Math.abs(amount);
    if (abs >= 1_000_000) {
      const decimals = step && step < 100_000 ? 2 : 1;
      return `${symbol}${Number((amount / 1_000_000).toFixed(decimals))}M`;
    }
    if (abs >= 1_000) {
      const decimals = step && step < 1_000 ? 2 : 1;
      return `${symbol}${Number((amount / 1_000).toFixed(decimals))}K`;
    }
    return `${symbol}${Math.round(amount).toLocaleString()}`;
  }

  _id() {
    if (!this._cachedId) {
      this._cachedId = Math.random().toString(36).slice(2, 8);
    }
    return this._cachedId;
  }
}
