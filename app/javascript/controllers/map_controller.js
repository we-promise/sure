import { Controller } from "@hotwired/stimulus";
import L from "leaflet";
import "leaflet.markercluster";

// Connects to data-controller="map"
export default class extends Controller {
  static targets = ["container", "item", "list"];
  static values = { points: Array, tileUrl: String, tileAttribution: String };

  connect() {
    this.#build();

    // A morph refresh (e.g. after a background sync) empties the container
    // Leaflet drew into while keeping this controller connected.
    this.onMorph = () => {
      this.map?.remove();
      this.#build();
    };
    document.addEventListener("turbo:morph", this.onMorph);

    // Sidebar toggles and resizes change the container width without a
    // window resize event, which is all Leaflet listens for.
    this.resizeObserver = new ResizeObserver(() => {
      this.map.invalidateSize();
      this.#updateVisibleList();
    });
    this.resizeObserver.observe(this.containerTarget);
  }

  disconnect() {
    document.removeEventListener("turbo:morph", this.onMorph);
    this.resizeObserver?.disconnect();
    this.map?.remove();
  }

  #build() {
    this.map = L.map(this.containerTarget).setView([20, 0], 2);
    this.pointsById = new Map(
      this.pointsValue.map((point) => [String(point.id), point]),
    );

    L.tileLayer(this.tileUrlValue, {
      attribution: this.tileAttributionValue,
      maxZoom: 19,
    }).addTo(this.map);

    this.markersById = new Map();
    const cluster = L.markerClusterGroup({
      iconCreateFunction: (group) => this.#clusterIcon(group),
    });

    this.pointsValue.forEach((point) => {
      const marker = L.marker([point.lat, point.lng], { point });
      marker.bindPopup(this.#popupHtml(point));
      this.markersById.set(String(point.id), marker);
      cluster.addLayer(marker);
    });

    this.map.addLayer(cluster);
    this.cluster = cluster;
    cluster.on("animationend", () => this.#updateVisibleList());

    if (this.pointsValue.length > 0) {
      this.map.fitBounds(cluster.getBounds(), { padding: [32, 32] });
    }

    this.#updateVisibleList();
    this.map.on("moveend", () => this.#updateVisibleList());
  }

  // A standalone circle rather than reaching into the cluster group: the
  // actual marker may be collapsed into a cluster at the current zoom, but
  // this draws at the exact coordinates regardless of clustering state.
  highlight(event) {
    const point = this.pointsById.get(String(event.params.id));
    if (point) this.#highlightAt([point.lat, point.lng], 12);
  }

  #highlightAt(latLng, radius) {
    this.unhighlight();
    const color = getComputedStyle(this.element)
      .getPropertyValue("--color-link")
      .trim();
    this.highlightCircle = L.circleMarker(latLng, {
      radius,
      color,
      weight: 3,
      fillOpacity: 0.2,
    }).addTo(this.map);
  }

  unhighlight() {
    this.highlightCircle?.remove();
    this.highlightCircle = null;
  }

  // Keeps the list in sync with whatever the user is actually looking at,
  // rather than the full (possibly date/account-filtered) result set, and
  // groups it the way the map does: rows under the same cluster sit together
  // under a header with their places and total. Rows are rendered once in
  // ERB; this shows/hides and reorders them.
  #updateVisibleList() {
    if (!this.hasListTarget) return;

    const bounds = this.map.getBounds();
    const groups = new Map();
    const hidden = [];

    this.listTarget
      .querySelectorAll("[data-map-group]")
      .forEach((header) => header.remove());

    this.itemTargets.forEach((item) => {
      const inView = bounds.contains([
        Number(item.dataset.lat),
        Number(item.dataset.lng),
      ]);
      item.classList.toggle("hidden", !inView);
      if (!inView) {
        hidden.push(item);
        return;
      }

      const marker = this.markersById.get(item.dataset.mapIdParam);
      const parent = this.cluster.getVisibleParent(marker) || marker;
      if (!groups.has(parent)) groups.set(parent, []);
      groups.get(parent).push(item);
    });

    groups.forEach((items, parent) => {
      if (items.length > 1)
        this.listTarget.append(this.#groupHeader(items, parent));
      this.listTarget.append(...items);
    });
    this.listTarget.append(...hidden);
  }

  #groupHeader(items, cluster) {
    const points = items.map((item) =>
      this.pointsById.get(item.dataset.mapIdParam),
    );

    const header = document.createElement("li");
    header.dataset.mapGroup = "";
    header.className =
      "flex items-center justify-between gap-2 mt-2 px-2 py-1.5 rounded-lg bg-surface-inset text-xs font-medium text-primary";
    // Rings the cluster bubble these rows sit under.
    header.addEventListener("mouseenter", () =>
      this.#highlightAt(cluster.getLatLng(), 26),
    );
    header.addEventListener("mouseleave", () => this.unhighlight());

    const places = document.createElement("p");
    places.className = "truncate";
    places.textContent = this.#placeLabel(points);

    const total = document.createElement("p");
    total.className = "whitespace-nowrap privacy-sensitive";
    total.textContent = this.#formatTotals(points);

    header.append(places, total);
    return header;
  }

  // The default count bubble plus a label with what its transactions add up
  // to. Totals stay per currency, since summing across currencies is wrong.
  #clusterIcon(group) {
    const markers = group.getAllChildMarkers();
    const count = markers.length;
    const size = count < 10 ? "small" : count < 100 ? "medium" : "large";

    // Leaflet's cluster CSS styles every div inside the icon as the bubble,
    // so the bubble is the root and the label sits outside it via absolute.
    const bubble = document.createElement("div");
    const countLabel = document.createElement("span");
    countLabel.textContent = count;
    bubble.appendChild(countLabel);

    const total = document.createElement("p");
    total.className =
      "absolute top-full left-1/2 -translate-x-1/2 mt-1 px-1.5 py-0.5 rounded-md bg-container shadow-border-xs text-xs font-medium text-primary whitespace-nowrap privacy-sensitive";
    total.textContent = this.#formatTotals(markers.map((m) => m.options.point));
    bubble.appendChild(total);

    return L.divIcon({
      html: bubble,
      className: `marker-cluster marker-cluster-${size}`,
      iconSize: L.point(40, 40),
    });
  }

  // Names a group at the most specific level all its points share (a city,
  // then county, state, country), so zooming out moves from cities to
  // countries. Points without a looked-up address fall back to their names.
  #placeLabel(points) {
    for (const level of ["city", "county", "state", "country"]) {
      const values = new Set(points.map((p) => p.address?.[level]));
      const [value] = values;
      if (values.size === 1 && value) {
        const country = points[0].address.country;
        return level === "country" || !country ? value : `${value}, ${country}`;
      }
    }

    const names = points.map((p) => p.address?.country || p.name);
    return [...new Set(names)].join(", ");
  }

  #formatTotals(points) {
    const totals = new Map();
    points.forEach(({ currency, value }) => {
      totals.set(currency, (totals.get(currency) || 0) + value);
    });

    return [...totals]
      .map(([currency, value]) =>
        new Intl.NumberFormat(undefined, {
          style: "currency",
          currency,
          maximumFractionDigits: 0,
        }).format(value),
      )
      .join(" + ");
  }

  #popupHtml(point) {
    const link = document.createElement("a");
    link.href = point.transaction_path;
    link.textContent = point.transaction_name;

    const wrapper = document.createElement("div");
    wrapper.appendChild(link);

    const meta = document.createElement("div");
    const amount = document.createElement("span");
    amount.className = "privacy-sensitive";
    amount.textContent = point.amount;
    meta.appendChild(amount);
    meta.append(` · ${point.date}`);
    wrapper.appendChild(meta);

    return wrapper;
  }
}
