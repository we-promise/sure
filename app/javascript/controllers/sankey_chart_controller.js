import { Controller } from "@hotwired/stimulus";
import * as d3 from "d3";
import { sankey, sankeyCenter } from "d3-sankey";
import { CHART_TOOLTIP_CLASSES } from "utils/chart_tooltip";
import { sankeyLabelOnRight } from "utils/sankey_align";
import { sankeyHitBands } from "utils/sankey_hit_areas";
import {
  layoutSankeyLabels,
  sankeyHeightForLabels,
  sankeyLabelRoom,
  spreadSankeyColumns,
} from "utils/sankey_labels";
import { withoutSankeySubcategories } from "utils/sankey_subcategories";
import { sankeyNodeHasChildren, zoomSankeyData } from "utils/sankey_zoom";
import {
  buildCategoryTransactionsUrl,
  isNavigableCategoryNode,
} from "utils/transactions_filter_url";
import SettledResize from "utils/settled_resize";

// Connects to data-controller="sankey-chart"
export default class extends Controller {
  static targets = ["chart", "zoomOutButton"];

  static values = {
    data: Object,
    nodeWidth: { type: Number, default: 15 },
    nodePadding: { type: Number, default: 20 },
    currencySymbol: { type: String, default: "$" },
    startDate: String,
    endDate: String,
    accountIds: { type: Array, default: [] },
  };

  // Visual constants
  static HOVER_OPACITY = 0.4;
  static HOVER_FILTER = "saturate(1.3) brightness(1.1)";
  static EXTENT_MARGIN = 16;
  // Below this chart width the subcategory column is dropped: five columns
  // on a phone leave about 60px between bars, too little for most labels.
  static SUBCATEGORY_MIN_WIDTH = 640;
  static MIN_NODE_PADDING = 4;
  static MAX_PADDING_RATIO = 0.4;
  static CORNER_RADIUS = 8;
  static ZOOM_TRANSITION_MS = 220;
  static LABEL_MODE_TRANSITION_MS = 450;
  static DEFAULT_COLOR = "var(--color-gray-400)";
  static CSS_VAR_MAP = {
    "var(--color-success)": "#10A861",
    "var(--color-destructive)": "#EC2222",
    "var(--color-gray-400)": "#9E9E9E",
    "var(--color-gray-500)": "#737373",
  };
  static MIN_LABEL_SPACING = 28; // Minimum vertical space needed for labels (2 lines)

  connect() {
    this.connected = true;
    this.zoomRootId = null;
    this.showAllLabels = false;
    // Crossing the subcategory threshold changes the columns, which a
    // stretched drawing can't show: redraw then, not only at the end.
    const minWidth = this.constructor.SUBCATEGORY_MIN_WIDTH;
    this.settledResize = new SettledResize(
      this.#chartElement(),
      // Switching the label mode animates the height; that isn't a resize to
      // redraw for.
      () => {
        if (!this.morphing) this.#draw();
      },
      {
        layoutChanges: (from, to) =>
          from.width < minWidth !== to.width < minWidth,
        // The extent's margin keeps its width, so the outer bars and their
        // labels stay put at the edges.
        margins: {
          left: this.constructor.EXTENT_MARGIN,
          right: this.constructor.EXTENT_MARGIN,
        },
      },
    );
    this.tooltip = null;
    this.#createTooltip();
    this.#syncZoomControls();
    this.#draw();
    this.settledResize.start();

    // A Turbo morph refresh (the sync toast's auto-refresh) keeps this
    // element and its controller but puts the server markup back around
    // them. Nothing else notices: the size has not changed and the data is
    // unchanged unless the sync brought something new.
    this.onMorph = () => this.#restoreAfterMorph();
    document.addEventListener("turbo:morph", this.onMorph);

    // Labels are measured to keep them off neighbouring bars; measure again
    // once the page font has replaced the fallback.
    if (document.fonts?.status === "loading") {
      document.fonts.ready.then(() => {
        if (this.connected) this.#draw();
      });
    }
  }

  dataValueChanged() {
    if (!this.connected) return;

    this.zoomRootId = null;
    this.#syncZoomControls();
    this.#draw();
  }

  disconnect() {
    this.connected = false;
    document.removeEventListener("turbo:morph", this.onMorph);
    this.settledResize?.stop();
    clearTimeout(this.drawTimeout);
    this.tooltip?.remove();
    this.tooltip = null;
  }

  toggleLabelMode() {
    this.showAllLabels = !this.showAllLabels;
    this.#draw({ morph: true });
  }

  // The morph dropped the drawing and the tooltip appended outside this
  // element, and put the server's hidden zoom-out button back while the
  // zoom is kept here.
  #restoreAfterMorph() {
    if (!this.connected) return;

    this.tooltip?.remove();
    this.#createTooltip();
    this.#syncZoomControls();
    if (!this.#chartElement().querySelector("svg")) this.#draw();
  }

  zoomOut() {
    if (!this.zoomRootId) return;

    this.zoomRootId = null;
    this.#syncZoomControls();
    this.#draw({ animate: true });
  }

  #draw({ animate = false, morph = false } = {}) {
    const width = this.#chartWidth();
    const { nodes = [], links = [] } = this.#visibleData(width);
    if (!nodes.length || !links.length) return;

    // Hide tooltip and reset any hover states before redrawing
    this.#hideTooltip();

    const chartElement = this.#chartElement();
    const chart = d3.select(chartElement);

    clearTimeout(this.drawTimeout);
    chart.interrupt();
    this.morphing = false;
    chart.selectAll("svg").interrupt();

    if (animate) {
      chart
        .selectAll("svg")
        .transition()
        .duration(this.constructor.ZOOM_TRANSITION_MS / 2)
        .style("opacity", 0)
        .remove();

      this.drawTimeout = setTimeout(() => {
        this.#render(nodes, links, width, { animate: true });
        // With every label shown, the new view can change the chart's height.
        this.settledResize?.drew();
      }, this.constructor.ZOOM_TRANSITION_MS / 2);
    } else {
      chart.selectAll("svg").remove();
      this.#render(nodes, links, width, { morph });
    }
    this.settledResize?.drew();
  }

  #render(nodes, links, width, { animate = false, morph = false } = {}) {
    const chartElement = this.#chartElement();
    const chart = d3.select(chartElement);

    // A chart still fading out after a zoom would inflate the measured height.
    chart.selectAll("svg").interrupt().remove();

    const { height, padding } = this.#fitHeight(nodes, links, width);

    const svg = chart
      .append("svg")
      .attr("width", width)
      .attr("height", height)
      .style("opacity", animate ? 0 : 1);

    const sankeyData = this.#generateSankeyData(
      nodes,
      links,
      width,
      height,
      padding,
    );

    this.#createGradients(svg, sankeyData.links);

    // Behind the flows, so a flow crossing a bar's column keeps its own hover.
    const hitAreas = this.#drawHitAreas(
      svg,
      sankeyData.nodes,
      padding,
    );
    const linkPaths = this.#drawLinks(svg, sankeyData.links);
    const { nodeGroups, hiddenLabels, labelY } = this.#drawNodes(
      svg,
      sankeyData.nodes,
      width,
    );

    this.#attachHoverEvents(
      linkPaths,
      nodeGroups,
      hitAreas,
      sankeyData,
      hiddenLabels,
    );

    const layout = {
      width,
      height,
      nodes: new Map(
        sankeyData.nodes.map((d) => [d.index, { y0: d.y0, y1: d.y1 }]),
      ),
      links: sankeyData.links.map((d) => ({
        y0: d.y0,
        y1: d.y1,
        width: d.width,
      })),
      labelY,
      hiddenLabels,
    };
    const previous = this.layout;
    if (
      morph &&
      previous?.links.length === layout.links.length &&
      previous.nodes.size === layout.nodes.size
    ) {
      this.#morph(previous, layout, { svg, linkPaths, nodeGroups });
    }
    this.layout = layout;

    if (animate) {
      svg
        .transition()
        .duration(this.constructor.ZOOM_TRANSITION_MS / 2)
        .style("opacity", 1);
    }
  }

  #chartElement() {
    return this.hasChartTarget ? this.chartTarget : this.element;
  }

  // The data at the current zoom, before the narrow-chart filter. Drill-down
  // is decided here, so a category whose children are all subcategories
  // still opens on a phone; the zoomed-in view has no Cash Flow node for
  // the filter to work from, so it keeps them.
  #drillableData() {
    return this.zoomRootId
      ? zoomSankeyData(this.dataValue, this.zoomRootId)
      : this.dataValue || {};
  }

  // Decided on every draw from the width the chart is laid out at, so
  // rotating a phone redraws with or without the subcategory column as the
  // width allows.
  #visibleData(width) {
    const data = this.#drillableData();

    return width < this.constructor.SUBCATEGORY_MIN_WIDTH
      ? withoutSankeySubcategories(data)
      : data;
  }

  // A container with no size yet (the expand dialog before it opens) gets
  // the same fallback for the filter and the layout; the ResizeObserver
  // redraws once it has one.
  #chartWidth() {
    return this.#chartElement().clientWidth || 600;
  }

  #syncZoomControls() {
    this.zoomOutButtonTargets.forEach((button) => {
      button.hidden = !this.zoomRootId;
    });
  }

  #zoomIn(node) {
    if (!node.id || !sankeyNodeHasChildren(this.#drillableData(), node.id))
      return;

    this.zoomRootId = node.id;
    this.#syncZoomControls();
    this.#draw({ animate: true });
  }

  // A bar zooms into its subcategories; a bar without any opens its
  // transactions, as its label does.
  #activateBar(d) {
    if (sankeyNodeHasChildren(this.#drillableData(), d.id)) {
      this.#zoomIn(d);
    } else if (isNavigableCategoryNode(d.id)) {
      this.#navigateToTransactions(d);
    }
  }

  #navigateToTransactions(d) {
    if (!isNavigableCategoryNode(d.id)) {
      // Structural node (Cash Flow / Surplus): keep current zoom behavior.
      this.#zoomIn(d);
      return;
    }

    Turbo.visit(
      buildCategoryTransactionsUrl({
        filterValue: d.filter_value,
        startDate: this.startDateValue,
        endDate: this.endDateValue,
        accountIds: this.accountIdsValue,
      }),
    );
  }

  // By default the chart keeps its card's height, so a crowded column only
  // labels some of its small categories. With every label shown, the bars
  // keep their size and the chart grows (its card with it) until each node of
  // the crowded column has a label-sized gap.
  #fitHeight(nodes, links, width) {
    const chartElement = this.#chartElement();
    chartElement.style.minHeight = "";
    const height = chartElement.clientHeight || 400;
    const padding = this.#calculateNodePadding(nodes.length, height);
    const compact = this.#generateSankeyData(
      nodes,
      links,
      width,
      height,
      padding,
    );
    const { hidden } = layoutSankeyLabels(compact.nodes, {
      height,
      minSpacing: this.constructor.MIN_LABEL_SPACING,
    });
    // Lets a toggle outside the chart offer the mode only when it matters.
    this.dispatch("label-mode", {
      detail: {
        available: hidden.size > 0 || this.showAllLabels,
        showAll: this.showAllLabels,
      },
    });
    if (!this.showAllLabels) return { height, padding };

    const fitted = sankeyHeightForLabels(compact.nodes, {
      height,
      padding,
      minSpacing: this.constructor.MIN_LABEL_SPACING,
    });
    chartElement.style.minHeight = `${fitted.height}px`;
    return fitted;
  }

  // Starts the freshly drawn chart where the previous one had every bar,
  // link and label, then glides them (and the chart's height) into place.
  #morph(previous, layout, { svg, linkPaths, nodeGroups }) {
    const chartElement = this.#chartElement();
    const transition = d3
      .transition()
      .duration(this.constructor.LABEL_MODE_TRANSITION_MS)
      .ease(d3.easeCubicInOut);
    const tween = (from, to, draw) => {
      const y0 = d3.interpolateNumber(from.y0, to.y0);
      const y1 = d3.interpolateNumber(from.y1, to.y1);
      return (t) => draw(y0(t), y1(t));
    };

    this.morphing = true;
    d3.select(chartElement)
      .style("min-height", `${previous.height}px`)
      .transition(transition)
      .style("min-height", `${layout.height}px`)
      .on("end", () => {
        this.morphing = false;
        if (!this.showAllLabels) chartElement.style.minHeight = "";
        if (!this.connected) return;
        // The drawing's own last step comes after this one, and until then it
        // holds the chart taller than it will be.
        svg.attr("height", layout.height);
        // Resizes were ignored on the way; catch up if the width changed.
        if (this.#chartWidth() === layout.width) this.settledResize.drew();
        else this.#draw();
      });

    svg
      .attr("height", previous.height)
      .transition(transition)
      .attr("height", layout.height);

    linkPaths
      .attr("stroke-width", (d, i) => Math.max(1, previous.links[i].width))
      .transition(transition)
      .attr("stroke-width", (d) => Math.max(1, d.width))
      .attrTween("d", (d, i) =>
        tween(previous.links[i], d, (y0, y1) => this.#linkPath(d, y0, y1)),
      );

    nodeGroups
      .select("path")
      .transition(transition)
      .attrTween("d", (d) =>
        tween(previous.nodes.get(d.index), d, (y0, y1) =>
          this.#nodePath({ ...d, y0, y1 }),
        ),
      );

    nodeGroups
      .select("text")
      .attr("y", (d) => previous.labelY.get(d.index))
      .style("opacity", (d) => (previous.hiddenLabels.has(d.index) ? 0 : 1))
      .transition(transition)
      .attr("y", (d) => layout.labelY.get(d.index))
      .style("opacity", (d) => (layout.hiddenLabels.has(d.index) ? 0 : 1));
  }

  // Dynamic padding prevents padding from dominating when there are many nodes
  #calculateNodePadding(nodeCount, height) {
    const margin = this.constructor.EXTENT_MARGIN;
    const availableHeight = height - margin * 2;
    const maxPaddingTotal =
      availableHeight * this.constructor.MAX_PADDING_RATIO;
    const gaps = Math.max(nodeCount - 1, 1);
    const dynamicPadding = Math.min(
      this.nodePaddingValue,
      Math.floor(maxPaddingTotal / gaps),
    );
    return Math.max(this.constructor.MIN_NODE_PADDING, dynamicPadding);
  }

  #generateSankeyData(nodes, links, width, height, nodePadding) {
    const margin = this.constructor.EXTENT_MARGIN;
    const sankeyGenerator = sankey()
      // Centre alignment: a sink sits at its depth, a source one column
      // before the nearest node it feeds. The default pushes every sink to
      // the last column, which is the subcategories' once a family has any.
      .nodeAlign(sankeyCenter)
      .nodeWidth(this.nodeWidthValue)
      .nodePadding(nodePadding)
      .extent([
        [margin, margin],
        [width - margin, height - margin],
      ]);

    const graph = sankeyGenerator({
      nodes: nodes.map((d) => ({ ...d })),
      links: links.map((d) => ({ ...d })),
    });

    // Columns with height to spare give each label room beside its bar.
    spreadSankeyColumns(graph, {
      top: margin,
      bottom: height - margin,
      padding: nodePadding,
      minSpacing: this.constructor.MIN_LABEL_SPACING,
      // Stack each node's links in the order of their other ends again, as
      // d3-sankey does, so moved nodes don't make links cross at their ends.
      relink: () => {
        graph.nodes.forEach((node) => {
          node.sourceLinks.sort(
            (a, b) => a.target.y0 - b.target.y0 || a.index - b.index,
          );
          node.targetLinks.sort(
            (a, b) => a.source.y0 - b.source.y0 || a.index - b.index,
          );
        });
        sankeyGenerator.update(graph);
      },
    });
    return graph;
  }

  #createGradients(svg, links) {
    const defs = svg.append("defs");

    links.forEach((link, i) => {
      const gradientId = this.#gradientId(link, i);
      const gradient = defs
        .append("linearGradient")
        .attr("id", gradientId)
        .attr("gradientUnits", "userSpaceOnUse")
        .attr("x1", link.source.x1)
        .attr("x2", link.target.x0);

      gradient
        .append("stop")
        .attr("offset", "0%")
        .attr("stop-color", this.#colorWithOpacity(link.source.color));

      gradient
        .append("stop")
        .attr("offset", "100%")
        .attr("stop-color", this.#colorWithOpacity(link.target.color));
    });
  }

  #gradientId(link, index) {
    return `link-gradient-${link.source.index}-${link.target.index}-${index}`;
  }

  #colorWithOpacity(nodeColor, opacity = 0.1) {
    const defaultColor = this.constructor.DEFAULT_COLOR;
    let colorStr = nodeColor || defaultColor;

    // Map CSS variables to hex values for d3 color manipulation
    colorStr = this.constructor.CSS_VAR_MAP[colorStr] || colorStr;

    // Unmapped CSS vars cannot be manipulated, return as-is
    if (colorStr.startsWith("var(--")) return colorStr;

    const d3Color = d3.color(colorStr);
    return d3Color ? d3Color.copy({ opacity }) : defaultColor;
  }

  #drawLinks(svg, links) {
    return svg
      .append("g")
      .attr("fill", "none")
      .selectAll("path")
      .data(links)
      .join("path")
      .attr("class", "sankey-link")
      // Stays joined to its bars while a resize stretches the drawing.
      .attr("data-settled-resize-joins", "")
      .attr("d", (d) => this.#linkPath(d, d.y0, d.y1))
      .attr("stroke", (d, i) => `url(#${this.#gradientId(d, i)})`)
      .attr("stroke-width", (d) => Math.max(1, d.width))
      .style("transition", "opacity 0.3s ease");
  }

  #linkPath(link, y0, y1) {
    return d3.linkHorizontal()({
      source: [link.source.x1, y0],
      target: [link.target.x0, y1],
    });
  }

  // Invisible bands around each bar, reaching halfway to its neighbours, so a
  // bar thinner than a pixel can still be hovered and clicked.
  #drawHitAreas(svg, nodes, nodePadding) {
    const hitBands = sankeyHitBands(nodes, { edge: nodePadding / 2 });
    return (
      svg
        .append("g")
        .selectAll("rect")
        .data(nodes)
        .join("rect")
        .attr("class", "sankey-hit-area")
        .attr("x", (d) => d.x0)
        .attr("width", (d) => d.x1 - d.x0)
        .attr("y", (d) => hitBands.get(d).y0)
        .attr("height", (d) => hitBands.get(d).y1 - hitBands.get(d).y0)
        // Stays under its bar while a resize stretches the drawing.
        .attr("data-settled-resize-keep-width", "")
        .attr("fill", "transparent")
    );
  }

  #drawNodes(svg, nodes, width) {
    const nodeGroups = svg
      .append("g")
      .selectAll("g")
      .data(nodes)
      .join("g")
      .style("transition", "opacity 0.3s ease");

    nodeGroups
      .append("path")
      .attr("d", (d) => this.#nodePath(d))
      // Keeps its width while a resize stretches the drawing (SettledResize).
      .attr("data-settled-resize-keep-width", "")
      .attr("fill", (d) => d.color || this.constructor.DEFAULT_COLOR)
      .attr("stroke", (d) => (d.color ? "none" : "var(--color-gray-500)"));

    const { hiddenLabels, labelY } = this.#addNodeLabels(
      svg,
      nodeGroups,
      sankeyLabelOnRight(nodes, width),
      nodes,
    );

    return { nodeGroups, hiddenLabels, labelY };
  }

  #nodePath(node) {
    const { x0, y0, x1, y1 } = node;
    const height = y1 - y0;
    const radius = Math.max(
      0,
      Math.min(this.constructor.CORNER_RADIUS, height / 2),
    );

    const isSourceNode =
      node.sourceLinks?.length > 0 && !node.targetLinks?.length;
    const isTargetNode =
      node.targetLinks?.length > 0 && !node.sourceLinks?.length;

    // Too small for rounded corners
    if (height < radius * 2) {
      return this.#rectPath(x0, y0, x1, y1);
    }

    if (isSourceNode) {
      return this.#roundedLeftPath(x0, y0, x1, y1, radius);
    }

    if (isTargetNode) {
      return this.#roundedRightPath(x0, y0, x1, y1, radius);
    }

    return this.#rectPath(x0, y0, x1, y1);
  }

  #rectPath(x0, y0, x1, y1) {
    return `M ${x0},${y0} L ${x1},${y0} L ${x1},${y1} L ${x0},${y1} Z`;
  }

  #roundedLeftPath(x0, y0, x1, y1, r) {
    return `M ${x0 + r},${y0}
            L ${x1},${y0}
            L ${x1},${y1}
            L ${x0 + r},${y1}
            Q ${x0},${y1} ${x0},${y1 - r}
            L ${x0},${y0 + r}
            Q ${x0},${y0} ${x0 + r},${y0} Z`;
  }

  #roundedRightPath(x0, y0, x1, y1, r) {
    return `M ${x0},${y0}
            L ${x1 - r},${y0}
            Q ${x1},${y0} ${x1},${y0 + r}
            L ${x1},${y1 - r}
            Q ${x1},${y1} ${x1 - r},${y1}
            L ${x0},${y1} Z`;
  }

  #addNodeLabels(svg, nodeGroups, labelOnRight, nodes) {
    const controller = this;
    const probe = svg
      .append("text")
      .attr("class", "text-xs font-medium select-none")
      .style("visibility", "hidden");
    const labelBoxAt = this.#labelMeasurer(probe, nodes, labelOnRight);
    const { hidden: hiddenLabels, labelY } = this.#layoutLabels(
      nodes,
      labelBoxAt,
    );
    // Each label keeps the name that fits where it ended up; a hidden one
    // where hover reveals it, at its bar's centre.
    nodes.forEach((d) => {
      const y = labelY.get(d.index) ?? (d.y0 + d.y1) / 2;
      d.labelName = labelBoxAt(d, y).labelName;
    });
    probe.remove();

    nodeGroups
      .append("text")
      .attr(
        "class",
        "text-xs font-medium text-primary fill-current select-none",
      )
      .style("cursor", "default")
      .style("opacity", (d) => (hiddenLabels.has(d.index) ? 0 : 1))
      // A hidden label can sit over another node's bar; it must not take
      // that bar's hovers and clicks, even while hover reveals it.
      .style("pointer-events", (d) =>
        hiddenLabels.has(d.index) ? "none" : null,
      )
      .style("transition", "opacity 0.2s ease")
      .each(function (d) {
        controller.#writeLabel(
          d3.select(this),
          d,
          labelOnRight,
          labelY.get(d.index),
        );
      });

    // Hidden labels sit at their bars' centres, where hover reveals them.
    const positions = new Map(
      nodes.map((d) => [d.index, labelY.get(d.index) ?? (d.y0 + d.y1) / 2]),
    );
    return { hiddenLabels, labelY: positions };
  }

  // Name above amount, beside the bar on the side the label rule picks,
  // centred on `y` (the bar's centre unless the layout moved it).
  #writeLabel(textEl, d, labelOnRight, y = (d.y1 + d.y0) / 2) {
    const right = labelOnRight(d);
    const x = right ? d.x1 + 6 : d.x0 - 6;

    textEl
      .attr("x", x)
      .attr("y", y)
      .attr("dy", "-0.2em")
      .attr("text-anchor", right ? "start" : "end");

    textEl.selectAll("tspan").remove();
    textEl.append("tspan").text(d.labelName ?? d.name);
    textEl
      .append("tspan")
      .attr("x", x)
      .attr("dy", "1.2em")
      .attr("class", "font-mono text-secondary")
      .style("font-size", "0.65rem")
      .text(this.#formatCurrency(d.value));
  }

  // The box of `d`'s label centred at `y`, measured with the invisible
  // `probe` before the real labels are drawn, so the overlap rule can see a
  // label that reaches into the next column. A name too long to stop short
  // of the next column's bar at that height is shortened to fit (returned
  // as `labelName`); the tooltip keeps the full name.
  #labelMeasurer(probe, nodes, labelOnRight) {
    const boxes = new Map();
    const measure = (d, name) => {
      const key = `${d.index}:${name ?? ""}`;
      if (!boxes.has(key)) {
        d.labelName = name;
        this.#writeLabel(probe, d, labelOnRight);
        const { x, y, width: boxWidth, height } = probe.node().getBBox();
        boxes.set(key, { x, y, width: boxWidth, height });
      }
      return boxes.get(key);
    };
    const shortened = new Map();

    return (d, y) => {
      const shift = y - (d.y0 + d.y1) / 2;
      const at = (box, labelName) => ({ ...box, y: box.y + shift, labelName });
      const full = at(measure(d));
      const room = sankeyLabelRoom(d, full, nodes);
      if (room === null || full.width <= room) return full;

      const key = `${d.index}:${room}`;
      if (!shortened.has(key)) {
        shortened.set(
          key,
          this.#shortenedName(d, room, (name) => measure(d, name).width),
        );
      }
      const labelName = shortened.get(key);
      return at(measure(d, labelName), labelName);
    };
  }

  // The longest "Name…" whose label fits in `room`, or undefined (the full
  // name) when even one letter doesn't.
  #shortenedName(d, room, widthOf) {
    let fitting;
    let lo = 1;
    let hi = d.name.length - 1;
    while (lo <= hi) {
      const length = Math.floor((lo + hi) / 2);
      const name = `${d.name.slice(0, length).trimEnd()}…`;
      if (widthOf(name) <= room) {
        fitting = name;
        lo = length + 1;
      } else {
        hi = length - 1;
      }
    }
    return fitting;
  }

  // Where each label goes, and which ones are hidden to prevent overlap
  #layoutLabels(nodes, labelBoxAt) {
    const height = this.#chartElement().clientHeight || 400;
    return layoutSankeyLabels(nodes, {
      height,
      minSpacing: this.constructor.MIN_LABEL_SPACING,
      labelBoxAt,
    });
  }

  #attachHoverEvents(
    linkPaths,
    nodeGroups,
    hitAreas,
    sankeyData,
    hiddenLabels,
  ) {
    const applyHover = (targetLinks) => {
      const targetSet = new Set(targetLinks);
      const connectedNodes = new Set(
        targetLinks.flatMap((l) => [l.source, l.target]),
      );

      linkPaths
        .style("opacity", (d) =>
          targetSet.has(d) ? 1 : this.constructor.HOVER_OPACITY,
        )
        .style("filter", (d) =>
          targetSet.has(d) ? this.constructor.HOVER_FILTER : "none",
        );

      nodeGroups.style("opacity", (d) =>
        connectedNodes.has(d) ? 1 : this.constructor.HOVER_OPACITY,
      );

      // Show labels for connected nodes (even if normally hidden)
      nodeGroups
        .selectAll("text")
        .style("opacity", (d) =>
          connectedNodes.has(d)
            ? 1
            : hiddenLabels.has(d.index)
              ? 0
              : this.constructor.HOVER_OPACITY,
        );
    };

    const resetHover = () => {
      linkPaths.style("opacity", 1).style("filter", "none");
      nodeGroups.style("opacity", 1);
      // Restore hidden labels to hidden state
      nodeGroups
        .selectAll("text")
        .style("opacity", (d) => (hiddenLabels.has(d.index) ? 0 : 1));
    };

    linkPaths
      .on("mouseenter", (event, d) => {
        applyHover([d]);
        // A link is a flow between two named nodes — without the names the
        // value floats context-free (the old tooltip showed only "$X (Y%)").
        this.#showTooltip(
          event,
          d.value,
          d.percentage,
          this.#tooltipContext(
            `${this.#esc(d.source.name)} → ${this.#esc(d.target.name)}`,
          ),
        );
      })
      .on("mousemove", (event) => this.#updateTooltipPosition(event))
      .on("mouseleave", () => {
        resetHover();
        this.#hideTooltip();
      });

    // Hover on node bars (not just text), and on the invisible band that
    // makes a thin bar reachable.
    for (const bars of [nodeGroups.selectAll("path"), hitAreas]) {
      bars
        .style("cursor", (d) =>
          sankeyNodeHasChildren(this.#drillableData(), d.id) ||
          isNavigableCategoryNode(d.id)
            ? "pointer"
            : "default",
        )
        .on("mouseenter", (event, d) => {
          const connectedLinks = sankeyData.links.filter(
            (l) => l.source === d || l.target === d,
          );
          applyHover(connectedLinks);
          this.#showTooltip(
            event,
            d.value,
            d.percentage,
            this.#tooltipContext(this.#esc(d.name)),
          );
        })
        .on("mousemove", (event) => this.#updateTooltipPosition(event))
        .on("click", (event, d) => {
          event.stopPropagation();
          this.#activateBar(d);
        })
        .on("mouseleave", () => {
          resetHover();
          this.#hideTooltip();
        });
    }

    nodeGroups
      .selectAll("text")
      .style("cursor", (d) =>
        isNavigableCategoryNode(d.id) ||
        sankeyNodeHasChildren(this.#drillableData(), d.id)
          ? "pointer"
          : "default",
      )
      .on("mouseenter", (event, d) => {
        const connectedLinks = sankeyData.links.filter(
          (l) => l.source === d || l.target === d,
        );
        applyHover(connectedLinks);
        this.#showTooltip(
          event,
          d.value,
          d.percentage,
          this.#tooltipContext(this.#esc(d.name)),
        );
      })
      .on("mousemove", (event) => this.#updateTooltipPosition(event))
      .on("click", (event, d) => {
        event.stopPropagation();
        this.#navigateToTransactions(d);
      })
      .on("mouseleave", () => {
        resetHover();
        this.#hideTooltip();
      });
  }

  // Tooltip methods

  #createTooltip() {
    const dialog = this.element.closest("dialog");
    this.tooltip = d3
      .select(dialog || document.body)
      .append("div")
      // Shared visual contract + this chart's positioning class; opacity is
      // toggled via inline style below.
      .attr("class", `${CHART_TOOLTIP_CLASSES} top-0`)
      .style("opacity", 0)
      .style("pointer-events", "none");
  }

  // Node names are user-named categories; escape anything interpolated into
  // .html() (the previous code injected them raw).
  #esc(s) {
    return String(s).replace(
      /[&<>"']/g,
      (c) =>
        ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c],
    );
  }

  // Context line shared by node and link tooltips: the (escaped) name(s) of
  // what's hovered. No color swatch — the hover highlight on the diagram
  // itself already says which ribbon the card belongs to.
  #tooltipContext(label) {
    // max-w-64 gives truncate a constraint to fire against — an absolute
    // tooltip otherwise grows to fit and never ellipsizes deep flows.
    return `<div class="max-w-64 text-xs text-secondary mb-1 truncate">${label}</div>`;
  }

  #showTooltip(event, value, percentage, contextHtml = null) {
    if (!this.tooltip) this.#createTooltip();

    const valueLine = `<span class="font-medium tabular-nums">${this.#formatCurrency(value)}</span> <span class="text-secondary">(${percentage || 0}%)</span>`;
    const content = contextHtml
      ? `${contextHtml}<div>${valueLine}</div>`
      : valueLine;

    const isInDialog = !!this.element.closest("dialog");
    const x = isInDialog ? event.clientX : event.pageX;
    const y = isInDialog ? event.clientY : event.pageY;

    this.tooltip
      .html(content)
      .style("position", isInDialog ? "fixed" : "absolute")
      .style("left", `${x + 10}px`)
      .style("top", `${y - 10}px`)
      .transition()
      .duration(100)
      .style("opacity", 1);
  }

  #updateTooltipPosition(event) {
    if (this.tooltip) {
      const isInDialog = !!this.element.closest("dialog");
      const x = isInDialog ? event.clientX : event.pageX;
      const y = isInDialog ? event.clientY : event.pageY;

      this.tooltip?.style("left", `${x + 10}px`).style("top", `${y - 10}px`);
    }
  }

  #hideTooltip() {
    if (this.tooltip) {
      this.tooltip
        ?.transition()
        .duration(100)
        .style("opacity", 0)
        .style("pointer-events", "none");
    }
  }

  #formatCurrency(value) {
    const formatted = Number.parseFloat(value).toLocaleString(undefined, {
      minimumFractionDigits: 2,
      maximumFractionDigits: 2,
    });
    // Symbols written with letters (Lei, kr, CHF, Bs.) need a space before the
    // number; "$" and "€" stay attached.
    const space = /[\p{L}.]$/u.test(this.currencySymbolValue) ? "\u00a0" : "";
    return this.currencySymbolValue + space + formatted;
  }
}
