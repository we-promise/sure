import { isGroupedWholeNumberText, parseGroupedWholeNumber } from "utils/evaluate_amount_expression"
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

const SPACE = /[\u0020\u00a0\u202f]/

// Reads a number whose shape already says which separator groups and which
// is the decimal point, with the same grouping rule as typing
// (isGroupedWholeNumberText): one separator repeated is grouping in any
// currency ("1.500.000", "1,00,000"); with both, the last is the decimal
// point and comes once ("1.234,56", "12,34,567.89"); spaces only group
// ("1 234,56", "1 234 567"). Returns null when such a shape does not group
// properly ("1.50.000", "1,5.25", "1 2 3"), and undefined for a shape this
// does not settle: no separator, or one separator once ("12,50", "1,234").
function readGroupedNumber(number) {
  const separators = number.match(/[.,]/g) ?? []
  const kinds = new Set(separators)
  const spaced = SPACE.test(number)
  if (!spaced && separators.length <= 1) return undefined

  if (kinds.size === 1 && separators.length > 1) {
    const whole = parseGroupedWholeNumber(number)
    return whole === null ? null : whole
  }

  // The decimal point is the last separator, if any; what precedes it is the
  // whole part, grouped by the other separator or by spaces.
  const decimalAt = Math.max(number.lastIndexOf("."), number.lastIndexOf(","))
  const whole = decimalAt === -1 ? number : number.slice(0, decimalAt)
  const fraction = decimalAt === -1 ? "" : number.slice(decimalAt + 1)
  if (decimalAt !== -1) {
    if (!/^\d+$/.test(fraction) || whole.includes(number[decimalAt])) return null
  }
  if (!isGroupedWholeNumberText(whole)) return null

  return Number(`${whole.replace(/[^\d]/g, "")}${fraction ? `.${fraction}` : ""}`)
}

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

  const grouped = readGroupedNumber(match[2])
  if (grouped === null) return null
  if (grouped !== undefined) return negative ? -grouped : grouped

  const parsed = parseLocaleFloat(
    match[2],
    AMBIGUOUS_SEPARATOR.test(match[2]) ? { separator } : {},
  )
  if (!Number.isFinite(parsed)) return null

  return negative ? -Math.abs(parsed) : parsed
}
