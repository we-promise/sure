import { Controller } from "@hotwired/stimulus";
import L from "leaflet";
import "leaflet.markercluster";

// Connects to data-controller="map"
export default class extends Controller {
  static targets = ["container", "item"];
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

    const cluster = L.markerClusterGroup({
      iconCreateFunction: (group) => this.#clusterIcon(group),
    });

    this.pointsValue.forEach((point) => {
      const marker = L.marker([point.lat, point.lng], { point });
      marker.bindPopup(this.#popupHtml(point));
      cluster.addLayer(marker);
    });

    this.map.addLayer(cluster);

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
    if (!point) return;

    this.unhighlight();
    const color = getComputedStyle(this.element)
      .getPropertyValue("--color-link")
      .trim();
    this.highlightCircle = L.circleMarker([point.lat, point.lng], {
      radius: 12,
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
  // rather than the full (possibly date/account-filtered) result set. Rows
  // are rendered once in ERB; this just shows/hides them by bounds.
  #updateVisibleList() {
    const bounds = this.map.getBounds();
    this.itemTargets.forEach((item) => {
      const inView = bounds.contains([
        Number(item.dataset.lat),
        Number(item.dataset.lng),
      ]);
      item.classList.toggle("hidden", !inView);
    });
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
