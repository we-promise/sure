import { parseGroupedWholeNumber } from "utils/evaluate_amount_expression"
import parseLocaleFloat from "utils/parse_locale_float"

// The currency symbols carried by config/currencies.yml, restricted to the
// ones that contain no letters. A letter-bearing marker ("kr", "R$", "USD")
// cannot be told apart from prose such as "fee 500" or "TAX 500" without
// consulting the currency list itself, and a paste event has nothing to await,
// so those pastes fall through to the browser untouched.
// test/architecture/currency_paste_symbols_test.rb keeps this list in sync.
const CURRENCY_SYMBOL = "[$£¥֏؋৳฿៛₡₦₨₩₪₫€₭₮₱₲₴₵₸₹₺₼₽₾₿﷼]"

// Only the spaces that locales actually use to group digits ("1 234,56") are
// allowed inside the number. Any other whitespace is a token boundary, not a
// separator, so a multi-cell spreadsheet paste ("100\t200") is rejected rather
// than concatenated into one amount.
const GROUPED_NUMBER = /^([+-]?)(\d[\d.,\u0020\u00a0\u202f]*)$/

// A single separator followed by exactly three digits ("1,234", "1.234") is
// the one shape that reads both ways: a thousands group or three decimals. Any
// other shape already says which separator is the decimal one, so a separator
// hint is only applied here; forcing it onto "$1,234.56" pasted into a euro
// field would read 1.23456. The unhinted heuristic in parse_locale_float.js is
// narrower on purpose: it picks one reading (only a comma before three digits
// is grouping), while this marks every shape a hint should settle.
const AMBIGUOUS_SEPARATOR = /^[^.,]*[.,]\d{3}$/

const stripCurrency = (value) =>
  value
    .replace(new RegExp(`^${CURRENCY_SYMBOL}\\s*`), "")
    .replace(new RegExp(`\\s*${CURRENCY_SYMBOL}$`), "")
    .trim()

// Parses text pasted into a money field, or returns null when the text is not
// an amount at all.
//
// parseLocaleFloat coerces anything it cannot read to 0, which is unsafe for a
// paste: "$1,234.56", "USD 500" and "abc" would all silently overwrite the
// field with 0. So the text is matched against a strict grammar first — an
// optional sign, an optional currency symbol on either side, and a number —
// and anything else returns null so the browser handles the paste.
//
// The sign is read before the currency is stripped, because it can sit on
// either side of the symbol ("-$500", "$-500"), and because a negative that is
// only recognised after stripping would post a debit as a credit. Amounts
// wrapped in parentheses are negative, the convention used by most statement
// exports, and the symbol may sit outside them ("$(1,200.00)").
export default function parseAmountPaste(text, options = {}) {
  // A typographic minus (U+2212, as spreadsheets and PDFs write negatives)
  // or an en dash is the same sign as "-".
  const trimmed = typeof text === "string" ? text.replace(/[\u2212\u2013]/g, "-").trim() : ""
  if (trimmed === "") return null

  let rest = trimmed
  let negative = false

  const outerSign = rest.match(/^([+-])\s*/)
  if (outerSign) {
    negative = outerSign[1] === "-"
    rest = rest.slice(outerSign[0].length)
  }

  rest = stripCurrency(rest)

  const parenthesised = rest.match(/^\((.+)\)$/)
  if (parenthesised) {
    negative = true
    rest = stripCurrency(parenthesised[1].trim())
  }

  const match = rest.match(GROUPED_NUMBER)
  if (!match) return null
  // One minus only: "--12", "-(12)" or "(-12)" is not an amount a statement
  // writes (parentheses are a minus). A plus changes nothing, so "+12.50"
  // and "+(12)" read as 12.50 and -12.
  const minuses = [outerSign?.[1] === "-", parenthesised, match[1] === "-"].filter(Boolean).length
  if (minuses > 1 || (match[1] && outerSign)) return null
  if (match[1] === "-") negative = true

  // A whole-number field (precision 0) reads a dot or comma as grouping, the
  // same rule as typing there: "150.000.000" is 150000000, and any other shape
  // is left to the browser instead of being rounded.
  const { separator, precision } = options
  if (precision === 0 && /[.,]/.test(match[2])) {
    const whole = parseGroupedWholeNumber(match[2])
    if (whole === null) return null
    return negative ? -whole : whole
  }

  // One separator repeated ("1.500.000", "1,500,000") is grouping whatever the
  // currency, as no number has two decimal points. It must group whole
  // thousands, or the paste is not an amount ("1.50.000", "1.5.0").
  const compact = match[2].replace(/[\u0020\u00a0\u202f]/g, "")
  const repeated = compact.match(/^\d+([.,])\d+\1/)
  if (repeated && !compact.includes(repeated[1] === "." ? "," : ".")) {
    const groups = compact.split(repeated[1])
    const valid = /^[1-9]\d{0,2}$/.test(groups[0]) && groups.slice(1).every((group) => /^\d{3}$/.test(group))
    if (!valid) return null
    const whole = Number(groups.join(""))
    return negative ? -whole : whole
  }

  const parsed = parseLocaleFloat(
    match[2],
    AMBIGUOUS_SEPARATOR.test(match[2]) ? { separator } : {},
  )
  if (!Number.isFinite(parsed)) return null

  return negative ? -Math.abs(parsed) : parsed
}
