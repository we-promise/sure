import assert from "node:assert/strict";
import test from "node:test";

import {
  isNavigableCategoryNode,
  buildCategoryTransactionsUrl,
} from "../../../app/javascript/utils/transactions_filter_url.mjs";

test("category nodes are navigable, structural nodes are not", () => {
  assert.equal(isNavigableCategoryNode("expense_15"), true);
  assert.equal(isNavigableCategoryNode("income_3"), true);
  assert.equal(isNavigableCategoryNode("expense_sub_19"), true);
  assert.equal(isNavigableCategoryNode("income_sub_7"), true);
  assert.equal(isNavigableCategoryNode("cash_flow_node"), false);
  assert.equal(isNavigableCategoryNode("surplus_node"), false);
  // Bare aggregate ids are not category nodes.
  assert.equal(isNavigableCategoryNode("income"), false);
  assert.equal(isNavigableCategoryNode("expense"), false);
});

test("builds a transactions deep link with category and date range", () => {
  const url = buildCategoryTransactionsUrl({
    filterValue: "Groceries",
    startDate: "2026-05-01",
    endDate: "2026-05-31",
  });
  assert.equal(
    url,
    "/transactions?q%5Bcategories%5D%5B%5D=Groceries&q%5Bstart_date%5D=2026-05-01&q%5Bend_date%5D=2026-05-31",
  );
});

test("filters by every category in an array", () => {
  const url = buildCategoryTransactionsUrl({
    filterValue: ["Groceries", "Dining"],
  });
  assert.equal(
    url,
    "/transactions?q%5Bcategories%5D%5B%5D=Groceries&q%5Bcategories%5D%5B%5D=Dining",
  );
});

test("encodes category names with special characters", () => {
  const url = buildCategoryTransactionsUrl({
    filterValue: "Food & Drink",
    startDate: "2026-05-01",
    endDate: "2026-05-31",
  });
  assert.match(url, /q%5Bcategories%5D%5B%5D=Food\+%26\+Drink/);
});

test("passes the Uncategorized sentinel through unchanged, not a display name", () => {
  const url = buildCategoryTransactionsUrl({
    filterValue: "__uncategorized__",
    startDate: "2026-05-01",
    endDate: "2026-05-31",
  });
  assert.match(url, /q%5Bcategories%5D%5B%5D=__uncategorized__/);
});

test("appends account ids and statuses as array params", () => {
  const url = buildCategoryTransactionsUrl({
    filterValue: "Groceries",
    startDate: "2026-05-01",
    endDate: "2026-05-31",
    accountIds: ["1", "2"],
    statuses: ["confirmed"],
  });
  assert.equal(
    url,
    "/transactions?q%5Bcategories%5D%5B%5D=Groceries&q%5Bstart_date%5D=2026-05-01&q%5Bend_date%5D=2026-05-31&q%5Baccount_ids%5D%5B%5D=1&q%5Baccount_ids%5D%5B%5D=2&q%5Bstatus%5D%5B%5D=confirmed",
  );
});

test("omits date params when dates are blank", () => {
  const url = buildCategoryTransactionsUrl({
    filterValue: "Groceries",
    startDate: "",
    endDate: "",
  });
  assert.equal(url, "/transactions?q%5Bcategories%5D%5B%5D=Groceries");
});
