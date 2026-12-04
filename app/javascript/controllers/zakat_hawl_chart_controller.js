import { Controller } from "@hotwired/stimulus";
import * as d3 from "d3";

// Zakatable wealth against the nisab over time, with the hawl shaded from its
// start to its Hijri anniversary. Styled like Sure's other D3 charts: strokes
// use currentColor on the app's text-* token classes, so light and dark themes
// switch without a redraw. Every figure comes from the server; this only draws.
export default class extends Controller {
  static values = {
    series: Array,
    hawlStart: String,
    hawlDue: String,
    startLabel: String,
    dueLabel: String,
    height: { type: Number, default: 220 },
  };

  connect() {
    this.observer = new ResizeObserver(() => this.render());
    this.observer.observe(this.element);
  }

  disconnect() {
    this.observer?.disconnect();
    this.element.querySelector("svg")?.remove();
  }

  render() {
    const width = this.element.clientWidth;
    const height = this.heightValue;
    if (!width || this.seriesValue.length < 2) return;

    const margin = { top: 18, right: 8, bottom: 26, left: 8 };
    const data = this.seriesValue.map((d) => ({
      date: new Date(`${d.date}T00:00:00Z`),
      wealth: +d.wealth,
      nisab: d.nisab == null ? null : +d.nisab,
    }));

    const x = d3.scaleUtc(
      d3.extent(data, (d) => d.date),
      [margin.left, width - margin.right],
    );
    const top = d3.max(data, (d) => Math.max(d.wealth, d.nisab || 0)) || 1;
    const bottom = Math.min(0, d3.min(data, (d) => d.wealth));
    const y = d3.scaleLinear([bottom, top * 1.08], [height - margin.bottom, margin.top]).nice(4);

    const svg = d3
      .select(this.element)
      .selectAll("svg")
      .data([null])
      .join("svg")
      .attr("width", width)
      .attr("height", height)
      .attr("viewBox", `0 0 ${width} ${height}`)
      .attr("aria-hidden", "true");
    svg.selectAll("*").remove();

    this.drawHawl(svg, x, height, margin);

    svg
      .append("path")
      .datum(data)
      .attr("class", "text-success")
      .attr("fill", "none")
      .attr("stroke", "currentColor")
      .attr("stroke-width", 2)
      .attr("stroke-linejoin", "round")
      .attr(
        "d",
        d3
          .line()
          .x((d) => x(d.date))
          .y((d) => y(d.wealth))
          .curve(d3.curveMonotoneX),
      );

    svg
      .append("path")
      .datum(data)
      .attr("class", "text-secondary")
      .attr("fill", "none")
      .attr("stroke", "currentColor")
      .attr("stroke-width", 1.5)
      .attr("stroke-dasharray", "4 4")
      .attr(
        "d",
        d3
          .line()
          .defined((d) => d.nisab != null)
          .x((d) => x(d.date))
          .y((d) => y(d.nisab))
          .curve(d3.curveStepAfter),
      );

    const month = new Intl.DateTimeFormat("en", { month: "short", year: "2-digit", timeZone: "UTC" });
    svg
      .append("g")
      .attr("class", "text-secondary")
      .attr("transform", `translate(0,${height - margin.bottom + 8})`)
      .call(
        d3
          .axisBottom(x)
          .ticks(Math.max(2, Math.floor(width / 110)))
          .tickSize(0)
          .tickFormat((d) => month.format(d)),
      )
      .call((g) => g.select(".domain").remove())
      .call((g) => g.selectAll("text").attr("fill", "currentColor").attr("font-size", 11));
  }

  drawHawl(svg, x, height, margin) {
    if (!this.hawlStartValue || !this.hawlDueValue) return;

    const [domainStart, domainEnd] = x.domain();
    const start = new Date(`${this.hawlStartValue}T00:00:00Z`);
    const due = new Date(`${this.hawlDueValue}T00:00:00Z`);
    const clamp = (date) => new Date(Math.min(Math.max(date, domainStart), domainEnd));
    const x1 = x(clamp(start));
    const x2 = x(clamp(due));

    svg
      .append("rect")
      .attr("class", "text-secondary")
      .attr("fill", "currentColor")
      .attr("fill-opacity", 0.08)
      .attr("x", Math.min(x1, x2))
      .attr("width", Math.abs(x2 - x1))
      .attr("y", margin.top)
      .attr("height", height - margin.top - margin.bottom)
      .attr("rx", 6);

    const markers = [
      { date: start, label: this.startLabelValue },
      { date: due, label: this.dueLabelValue },
    ].filter((m) => m.date >= domainStart && m.date <= domainEnd);

    const group = svg
      .append("g")
      .attr("class", "text-secondary")
      .selectAll("g")
      .data(markers)
      .join("g")
      .attr("transform", (d) => `translate(${x(d.date)},0)`);
    group
      .append("line")
      .attr("stroke", "currentColor")
      .attr("stroke-opacity", 0.5)
      .attr("y1", margin.top)
      .attr("y2", height - margin.bottom);
    group
      .append("text")
      .attr("fill", "currentColor")
      .attr("font-size", 11)
      .attr("y", margin.top - 5)
      .attr("text-anchor", "middle")
      .text((d) => d.label);
  }
}
