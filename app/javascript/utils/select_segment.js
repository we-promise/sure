// Moves the active state to one segment of its DS::SegmentedControl, mirroring
// the component's class + aria-pressed contract.
export default function selectSegment(segment) {
  const group = segment.closest(".segmented-control");
  if (!group) return;
  group.querySelectorAll(".segmented-control__segment").forEach((el) => {
    const on = el === segment;
    el.classList.toggle("segmented-control__segment--active", on);
    el.setAttribute("aria-pressed", on ? "true" : "false");
  });
}
