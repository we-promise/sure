// A bar is drawn as tall as its share of the flow, so a small category can
// be thinner than a pixel and impossible to point at. Each bar instead gets
// an invisible band that reaches halfway to its neighbours in the same
// column (and `edge` px past the first and last bar), so every point of a
// column belongs to the nearest bar and none takes another bar's space.
//
// Returns a Map from node to { y0, y1 }.
export function sankeyHitBands(nodes, { edge = 0 } = {}) {
  const columns = new Map();
  nodes.forEach((node) => {
    const column = Math.round(node.x0);
    if (!columns.has(column)) columns.set(column, []);
    columns.get(column).push(node);
  });

  const bands = new Map();
  columns.forEach((column) => {
    column.sort((a, b) => a.y0 - b.y0);
    column.forEach((node, i) => {
      const above = column[i - 1];
      const below = column[i + 1];
      bands.set(node, {
        y0: above ? Math.min(node.y0, (above.y1 + node.y0) / 2) : node.y0 - edge,
        y1: below ? Math.max(node.y1, (node.y1 + below.y0) / 2) : node.y1 + edge,
      });
    });
  });

  return bands;
}
