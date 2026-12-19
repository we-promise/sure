import { Controller } from "@hotwired/stimulus";
import * as d3 from "d3";
import { sankey, sankeyCenter } from "d3-sankey";
import { CHART_TOOLTIP_CLASSES } from "utils/chart_tooltip";
import { sankeyLabelOnRight } from "utils/sankey_align";
import { sankeyHitBands } from "utils/sankey_hit_areas";
import { hiddenSankeyLabels } from "utils/sankey_labels";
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
    // Crossing the subcategory threshold changes the columns, which a
    // stretched drawing can't show: redraw then, not only at the end.
    const minWidth = this.constructor.SUBCATEGORY_MIN_WIDTH;
    this.settledResize = new SettledResize(
      this.#chartElement(),
      () => this.#draw(),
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

  #draw({ animate = false } = {}) {
    const width = this.#chartWidth();
    const { nodes = [], links = [] } = this.#visibleData(width);
    if (!nodes.length || !links.length) return;

    // Hide tooltip and reset any hover states before redrawing
    this.#hideTooltip();

    const chartElement = this.#chartElement();
    const chart = d3.select(chartElement);

    clearTimeout(this.drawTimeout);
    chart.selectAll("svg").interrupt();

    if (animate) {
      chart
        .selectAll("svg")
        .transition()
        .duration(this.constructor.ZOOM_TRANSITION_MS / 2)
        .style("opacity", 0)
        .remove();

      this.drawTimeout = setTimeout(() => {
        this.#render(nodes, links, width, true);
      }, this.constructor.ZOOM_TRANSITION_MS / 2);
    } else {
      chart.selectAll("svg").remove();
      this.#render(nodes, links, width, false);
    }
    this.settledResize?.drew();
  }

  #render(nodes, links, width, animate) {
    const chartElement = this.#chartElement();
    const chart = d3.select(chartElement);

    const height = chartElement.clientHeight || 400;

    const svg = chart
      .append("svg")
      .attr("width", width)
      .attr("height", height)
      .style("opacity", animate ? 0 : 1);

    const effectivePadding = this.#calculateNodePadding(nodes.length, height);
    const sankeyData = this.#generateSankeyData(
      nodes,
      links,
      width,
      height,
      effectivePadding,
    );

    this.#createGradients(svg, sankeyData.links);

    // Behind the flows, so a flow crossing a bar's column keeps its own hover.
    const hitAreas = this.#drawHitAreas(
      svg,
      sankeyData.nodes,
      effectivePadding,
    );
    const linkPaths = this.#drawLinks(svg, sankeyData.links);
    const { nodeGroups, hiddenLabels } = this.#drawNodes(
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
      }),
    );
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

    return sankeyGenerator({
      nodes: nodes.map((d) => ({ ...d })),
      links: links.map((d) => ({ ...d })),
    });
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
      .attr("d", (d) =>
        d3.linkHorizontal()({
          source: [d.source.x1, d.y0],
          target: [d.target.x0, d.y1],
        }),
      )
      .attr("stroke", (d, i) => `url(#${this.#gradientId(d, i)})`)
      .attr("stroke-width", (d) => Math.max(1, d.width))
      .style("transition", "opacity 0.3s ease");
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

    const hiddenLabels = this.#addNodeLabels(
      svg,
      nodeGroups,
      sankeyLabelOnRight(nodes, width),
      nodes,
    );

    return { nodeGroups, hiddenLabels };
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
    const hiddenLabels = this.#calculateHiddenLabels(
      nodes,
      this.#measureLabels(svg, nodes, labelOnRight),
    );

    // Hidden labels stay in the DOM so hover can reveal them, but must not
    // take another node's bar's hovers and clicks while invisible.
    const hideable = (selection) =>
      selection
        .style("cursor", "default")
        .style("opacity", (d) => (hiddenLabels.has(d.index) ? 0 : 1))
        .style("pointer-events", (d) =>
          hiddenLabels.has(d.index) ? "none" : null,
        )
        .style("transition", "opacity 0.2s ease");

    // Name and amount are separate elements, so Privacy Mode can blur the
    // amount on its own: a CSS filter applies to a <text>, not to a <tspan>.
    hideable(
      nodeGroups
        .append("text")
        .attr(
          "class",
          "text-xs font-medium text-primary fill-current select-none",
        ),
    ).each(function (d) {
      controller
        .#placeLabel(d3.select(this), d, labelOnRight, "-0.2em")
        .text(d.name);
    });

    hideable(
      nodeGroups
        .append("text")
        // font-medium matches the weight the amount inherited as a tspan of
        // the name. Interactive: blurred in Privacy Mode but still part of
        // the node's hover and click target, like the name above it.
        .attr(
          "class",
          "font-mono font-medium text-secondary fill-current select-none privacy-sensitive privacy-sensitive-interactive",
        )
        .style("font-size", "0.65rem"),
    ).each(function (d) {
      controller
        .#placeLabel(d3.select(this), d, labelOnRight, "1em")
        .text(controller.#formatCurrency(d.value));
    });

    return hiddenLabels;
  }

  // Beside the bar, on the side the label rule picks.
  #placeLabel(textEl, d, labelOnRight, dy) {
    const right = labelOnRight(d);
    return textEl
      .attr("x", right ? d.x1 + 6 : d.x0 - 6)
      .attr("y", (d.y1 + d.y0) / 2)
      .attr("dy", dy)
      .attr("text-anchor", right ? "start" : "end");
  }

  // Both lines in one element: the measuring probe for the label rule.
  #writeLabel(textEl, d, labelOnRight) {
    const x = labelOnRight(d) ? d.x1 + 6 : d.x0 - 6;

    this.#placeLabel(textEl, d, labelOnRight, "-0.2em");

    textEl.selectAll("tspan").remove();
    textEl.append("tspan").text(d.name);
    textEl
      .append("tspan")
      .attr("x", x)
      .attr("dy", "1.2em")
      .attr("class", "font-mono text-secondary")
      .style("font-size", "0.65rem")
      .text(this.#formatCurrency(d.value));
  }

  // Where each label lands at this width, measured with an invisible probe
  // before the real labels are drawn, so the overlap rule can see a label
  // that reaches into the next column.
  #measureLabels(svg, nodes, labelOnRight) {
    const probe = svg
      .append("text")
      .attr("class", "text-xs font-medium select-none")
      .style("visibility", "hidden");

    const boxes = new Map();
    nodes.forEach((d) => {
      this.#writeLabel(probe, d, labelOnRight);
      const { x, y, width: boxWidth, height } = probe.node().getBBox();
      boxes.set(d.index, { x, y, width: boxWidth, height });
    });

    probe.remove();
    return boxes;
  }

  // Calculate which labels should be hidden to prevent overlap
  #calculateHiddenLabels(nodes, labelBoxes) {
    const height = this.#chartElement().clientHeight || 400;
    return hiddenSankeyLabels(nodes, {
      height,
      minSpacing: this.constructor.MIN_LABEL_SPACING,
      labelBoxes,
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
